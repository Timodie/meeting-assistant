#!/usr/bin/env python3
"""Vidwell hand-off for Meeting Assistant recordings.

Runs on the VPS host from a systemd timer (every 2 min). For every completed session under RECORDINGS_DIR that has a
screen.mp4 (or audio-only webm) and no `.vidwell.json` marker: mux audio + video with the ffmpeg inside the
meeting-assistant container, then upload the result to Vidwell through its chunked upload API using the credentials in
/docker/meeting-assistant/handoff.env (VIDWELL_BASE_URL, VIDWELL_EMAIL, VIDWELL_PASSWORD, optional VIDWELL_TITLE_PREFIX).
Vidwell then transcribes, summarises and sends Tim the usual "ready" Telegram ping.
"""
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

RECORDINGS = Path(os.environ.get("RECORDINGS_DIR", "/docker/meeting-assistant/data/recordings"))
ENV_FILE = Path(os.environ.get("HANDOFF_ENV", "/docker/meeting-assistant/handoff.env"))
CONTAINER = os.environ.get("MA_CONTAINER", "meeting-assistant")
CHUNK = 20 * 1024 * 1024
LOG = Path("/docker/meeting-assistant/handoff.log")


def log(msg: str) -> None:
    line = f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} {msg}"
    print(line, flush=True)
    with LOG.open("a") as f:
        f.write(line + "\n")


def load_env() -> dict:
    env = {}
    for raw in ENV_FILE.read_text().splitlines():
        raw = raw.strip()
        if raw and not raw.startswith("#") and "=" in raw:
            k, v = raw.split("=", 1)
            env[k.strip()] = v.strip()
    for k in ("VIDWELL_BASE_URL", "VIDWELL_EMAIL", "VIDWELL_PASSWORD"):
        if not env.get(k):
            sys.exit(f"{ENV_FILE}: missing {k}")
    return env


def api(base: str, path: str, token: str | None = None, data=None, method=None, raw: bytes | None = None):
    url = base.rstrip("/") + "/api" + path
    headers = {"User-Agent": "meeting-assistant-handoff/1"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if raw is not None:
        body = raw
        headers["Content-Type"] = "application/octet-stream"
    elif data is not None:
        body = json.dumps(data).encode()
        headers["Content-Type"] = "application/json"
    else:
        body = None
    req = urllib.request.Request(url, data=body, headers=headers, method=method or ("POST" if body is not None else "GET"))
    with urllib.request.urlopen(req, timeout=120) as resp:
        text = resp.read()
        return json.loads(text) if text else {}


def mux(session_dir: Path) -> Path | None:
    """Combine screen.mp4 (silent) + audio.webm into talk.mp4 inside the container's view of the same directory."""
    out = session_dir / "talk.mp4"
    if out.exists() and out.stat().st_size > 0:
        return out
    screen = session_dir / "screen.mp4"
    audio = session_dir / "audio.webm"
    rel = session_dir.relative_to(RECORDINGS)
    cdir = f"/data/recordings/{rel}"
    if screen.exists() and audio.exists():
        cmd = ["ffmpeg", "-hide_banner", "-v", "error", "-y", "-i", f"{cdir}/screen.mp4", "-i", f"{cdir}/audio.webm",
               "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy", "-c:a", "aac", "-b:a", "128k", "-shortest",
               "-movflags", "+faststart", f"{cdir}/talk.partial.mp4"]
    elif audio.exists():
        # audio-only recording: Vidwell accepts webm, ship it as-is
        return audio
    else:
        return None
    r = subprocess.run(["docker", "exec", CONTAINER] + cmd, capture_output=True, text=True, timeout=1800)
    if r.returncode != 0:
        log(f"mux failed for {session_dir.name}: {r.stderr[-400:]}")
        return None
    (session_dir / "talk.partial.mp4").rename(out)
    return out


def upload(env: dict, token: str, path: Path, title: str) -> str:
    base = env["VIDWELL_BASE_URL"]
    mime = "video/webm" if path.suffix == ".webm" else "video/mp4"
    created = api(base, "/uploads", token, {"kind": "file", "mime": mime, "filename": f"{title}{path.suffix}", "source": "upload"})
    upload_id, video_id = created["upload_id"], created["video_id"]
    size = path.stat().st_size
    n = 0
    with path.open("rb") as f:
        while True:
            buf = f.read(CHUNK)
            if not buf:
                break
            for attempt in range(4):
                try:
                    api(base, f"/uploads/{upload_id}/chunks/{n}", token, raw=buf, method="PUT")
                    break
                except (urllib.error.URLError, TimeoutError) as e:
                    if attempt == 3:
                        raise
                    log(f"chunk {n} retry after {e}")
                    time.sleep(5 * (attempt + 1))
            n += 1
    done = api(base, f"/uploads/{upload_id}/complete", token, {"chunk_count": n})
    log(f"uploaded {path.name} ({size / 1e6:.0f} MB, {n} chunks) -> video {video_id} status {done.get('status')}")
    return video_id


def main() -> None:
    env = load_env()
    token = None
    for sdir in sorted(p for p in RECORDINGS.iterdir() if p.is_dir()):
        manifest = sdir / "session.json"
        marker = sdir / ".vidwell.json"
        if marker.exists() or not manifest.exists():
            continue
        try:
            session = json.loads(manifest.read_text())
        except json.JSONDecodeError:
            continue
        if session.get("status") != "completed" or session.get("error"):
            continue
        media = mux(sdir)
        if not media:
            continue
        if token is None:
            token = api(env["VIDWELL_BASE_URL"], "/auth/login", data={"email": env["VIDWELL_EMAIL"], "password": env["VIDWELL_PASSWORD"]})["token"]
        title = (env.get("VIDWELL_TITLE_PREFIX", "") + (session.get("meetingName") or "Meeting")).strip()[:100]
        try:
            video_id = upload(env, token, media, title)
        except urllib.error.HTTPError as e:
            log(f"upload failed for {sdir.name}: HTTP {e.code} {e.read()[:300]!r}")
            continue
        marker.write_text(json.dumps({"video_id": video_id, "uploaded_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "file": media.name}))
        os.chmod(marker, 0o600)


if __name__ == "__main__":
    main()
