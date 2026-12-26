# Security review: meeting-assistant on the shared VPS

Reviewed: `github.com/GKhotyan/meeting-assistant`, commit `a842ba1`, plus the 720p patch (now committed locally as `5751059`). Date: 2026-12-25.

Method: six code reviews, each checked by a second pass. The app was not built or run, and the live VPS was not inspected. The compose, firewall and patch values below are therefore untested until the acceptance tests in step 12 pass.

## 1. Verdict

**Safe to host on the shared VPS, but only with the hardening below. Do not deploy the upstream `compose.yaml` as it is.**

No critical finding, no backdoor, no telemetry and no way past the login was found. Three risks matter:

1. **The browser is the way in.** The bot runs an old Chromium (141) as root with its sandbox off. A browser exploit delivered through Zoom would give an attacker the container, including the saved Zoom password. Steps 1, 3, 4 and 5 make that less likely and keep it away from Postgres, n8n and the other apps.
2. **It can starve the other apps.** Upstream sets no CPU, memory or process limits, and lets recordings fill the disk to about 272 MiB free. Steps 4 and 7 fix this.
3. **720p does not work yet.** The current patch never reaches the recording process. Setting `CAPTURE_SIZE` without step 2 should make every recording fail just after the bot is admitted.

**The draft deployment in `deploy/tim/` is not ready to start.** It appeared in the repo while this report was being written, after the six reviews. I compared it with the checklist:

| Draft `deploy/tim/docker-compose.yml` | Problem | Change |
|---|---|---|
| `networks: [n8n_default]` | Puts the browser on the same network as n8n and the apps that share it (CB-4, high if deployed this way) | Step 3; also change `traefik.docker.network` |
| `CAPTURE_SIZE: "1280x720"` without the worker patch | Recordings should fail right after admission (RES-1) | Step 2a |
| `tmpfs: /tmp:size=512m` | Likely too small, and a full `/tmp` can crash the browser mid-meeting | `size=1536m`, with `mem_limit: 3g` |
| No `RECORDING_MIN_FREE_MIB` or reserve | The floor stays at about 272 MiB unless `.env` sets it | Step 4 values |
| No rate limit, `read_only`, `memswap_limit`, `cpu_shares` or `oom_score_adj` | Weaker isolation and weaker protection for the other apps | Step 4 values |
| Extra capabilities `DAC_OVERRIDE`, `FOWNER`, `SYS_CHROOT` | Probably not needed when root owns the data directory | Drop them, and re-add only if a test fails |

Its loopback port `127.0.0.1:8088` is safe to keep for SSH-tunnel access. `deploy/tim/handoff.py` is installed on the host as a root-owned script. It was not part of this review and needs its own check before it runs.

**Required before the first real meeting:** steps 1 to 9 and 12. Steps 10 and 11 are operating rules and optional extras.

## 2. Hardening checklist

### Step 1. Update the browser before building

Change all three together, because the npm package and the image browser must match:

- `Dockerfile:1`: `ARG PLAYWRIGHT_VERSION=1.66.1`
- `package.json:15`: `"playwright": "1.66.1"`
- `package-lock.json`: `npm install --package-lock-only --save-exact playwright@1.66.1`

The `v1.66.1-noble` image exists on MCR. Its compatibility with `playwright-extra` 4.3.6 is untested. If sign-in or join breaks, use the newest version that works. Pin the chosen image by digest in the `FROM` line. Repeat the update about monthly, since nothing updates the browser automatically.

### Step 2. Patch the code

**a. Make 720p reach the recorder (required).** `src/infrastructure/recording-environment.ts:19`:

```diff
-        'BOT_UI_LOCALE', 'PLAYWRIGHT_BROWSERS_PATH', 'FFMPEG']);
+        'BOT_UI_LOCALE', 'CAPTURE_SIZE', 'PLAYWRIGHT_BROWSERS_PATH', 'FFMPEG']);
```

Keep the edits already committed to `deploy/entrypoint.sh`, `src/core/recording/writer.ts` and `src/worker/window.ts`. `CAPTURE_SIZE` must also be in the compose `environment` block (step 4); `.env` alone does not forward it.

**b. Add a 3-hour recording limit (required).** `src/worker/main.ts`, after line 281:

```diff
     send({ type: "status", status: "recording" });
+    // Bound a stuck or forgotten meeting; normal meetings end well before this.
+    setTimeout(() => void stop(), 3 * 60 * 60 * 1000).unref();
```

Raise the limit for all-day events.

**c. Allow for a throttled CPU (recommended).** `src/worker/window.ts:28`: change `timeout: 5000` to `timeout: 20000`. A timeout here ends the job with no retry.

### Step 3. Create a separate network

Do not copy the vidwell/bookwell network block. Those apps join `supabase_default` and `n8n_default`, which would put this browser next to Postgres and n8n.

```bash
docker network ls                                   # confirm 172.30.88.0/24 is unused
docker network create --subnet 172.30.88.0/24 traefik_meeting
docker network connect traefik_meeting <traefik-container>
```

- Only Traefik and this app may join `traefik_meeting`.
- Add the network to Traefik's own compose file too, or the link is lost when Traefik is recreated.
- First check Traefik's mode: `docker inspect -f '{{.HostConfig.NetworkMode}}' <traefik-container>`. If it prints `host`, skip the `connect` command and the Traefik compose change.
- **Change from the original plan:** route Traefik through this network, not through the loopback port. A bridged Traefik cannot reach a host-loopback port, and Traefik does not need one. Publish no port, or only `127.0.0.1:8088:8088` for SSH-tunnel access. Never publish 8088 on `0.0.0.0`.

### Step 4. Use this compose file

`/docker/meeting-assistant/docker-compose.yml`:

```yaml
name: meeting-assistant
services:
  app:
    container_name: meeting-assistant
    image: meeting-assistant:a842ba1-p1     # built separately, see step 8
    restart: unless-stopped
    stop_grace_period: 60s
    # no "ports:" section; optionally 127.0.0.1:8088:8088 for SSH-tunnel access
    networks:
      traefik_meeting:
        ipv4_address: 172.30.88.10          # the firewall rules match this address
    dns: [1.1.1.1, 9.9.9.9]

    cpus: 1.5
    cpu_shares: 256
    mem_limit: 3g
    memswap_limit: 3g
    pids_limit: 1024
    oom_score_adj: 500
    shm_size: 512m

    cap_drop: [ALL]
    cap_add: [SETUID, SETGID, CHOWN]        # expected need: PulseAudio dropping root
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /tmp:size=1536m,mode=1777
      - /run:size=16m,mode=0755
      - /var/lib/pulse:size=16m,mode=0755
      - /root:size=64m,mode=0700

    environment:
      ACCESS_MODE: server
      APP_PASSWORD: "${APP_PASSWORD:?required}"
      PUBLIC_ORIGIN: "https://${APP_HOST:?required}"
      CAPTURE_SIZE: "1280x720"
      RECORDING_MIN_FREE_MIB: "10240"
      RECORDING_FINALIZATION_RESERVE_MIB: "512"

    volumes:
      - /docker/meeting-assistant/data:/data
      - /docker/meeting-assistant/data/recordings:/data/recordings

    logging:
      driver: json-file
      options: { max-size: 10m, max-file: "3" }

    labels:
      - traefik.enable=true
      - traefik.docker.network=traefik_meeting
      - traefik.http.routers.meeting.rule=Host(`${APP_HOST}`) && !Path(`/health`)
      - traefik.http.routers.meeting.entrypoints=websecure
      - traefik.http.routers.meeting.tls=true
      - traefik.http.routers.meeting.tls.certresolver=mytlschallenge
      - traefik.http.routers.meeting.middlewares=meeting-rate,meeting-hsts
      - traefik.http.middlewares.meeting-rate.ratelimit.average=20
      - traefik.http.middlewares.meeting-rate.ratelimit.burst=60
      - traefik.http.middlewares.meeting-hsts.headers.stsSeconds=31536000
      - traefik.http.services.meeting.loadbalancer.server.port=8088

networks:
  traefik_meeting: { external: true }
```

Notes:

- `mytlschallenge` and `websecure` come from the vidwell and bookwell files. Confirm they match the live Traefik.
- `/tmp` is large because Playwright makes Chromium keep its shared memory there. It counts toward `mem_limit`. It also clears leftover Zoom cookies and a stale Xvfb lock that could otherwise cause a restart loop.
- Before starting, `free -h` should show at least 3.5 GB available.
- If startup fails, relax one setting at a time. Never use `privileged`, `seccomp=unconfined`, `network_mode: host`, the Docker socket or another app's directory as a mount.
- Do not add a Traefik `basicAuth` middleware. It conflicts with the app's own login.

### Step 5. Block the container from the host and private networks

A separate network does not block access to services listening on the host itself.

```bash
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16; do
  iptables -I DOCKER-USER -s 172.30.88.10 -d $net -m conntrack --ctstate NEW -j DROP
done
iptables -I INPUT -s 172.30.88.10 -m conntrack --ctstate NEW -j DROP
```

- Replies to Traefik still work, because only new connections are dropped.
- Public internet stays open. Zoom needs it, including UDP media.
- Save the rules in a systemd oneshot unit with `After=docker.service`, so they return after a reboot.
- Run `ss -ltnp` and confirm Postgres and similar ports are not on `0.0.0.0`.
- Do not rely on proxy variables to filter traffic. The app strips them.

### Step 6. Set file permissions and the password

```bash
install -d -m 700 -o root -g root /docker/meeting-assistant \
  /docker/meeting-assistant/data /docker/meeting-assistant/data/recordings
umask 077
printf 'APP_HOST=%s\nAPP_PASSWORD=%s\n' '<exact-hostname>' "$(openssl rand -hex 32)" \
  > /docker/meeting-assistant/.env
chmod 600 /docker/meeting-assistant/.env
```

- The random password is mandatory. The app has no login throttling, and the hostname will be publicly discoverable. The login user is `assistant`.
- Exclude `data/secrets/` from backups, or encrypt it separately. It holds the key that decrypts the saved Zoom password.

### Step 7. Turn on storage cleanup

In Settings > Storage:

- Enable automatic cleanup, for example after 14 days, for all media types.
- Turn off audio protection if transcription is not used. Otherwise audio is never deleted.
- Delete the whole meeting after downloading it. This is the only simple way to reclaim the duplicate audio chunks.

Add a host alert at 15 GB free. For a hard cap, put `data` on its own fixed-size volume mounted `nosuid,nodev,noexec`. In that case lower `RECORDING_MIN_FREE_MIB` to about 2048, because the floor then applies to that volume.

### Step 8. Build deliberately

- Run `docker build --pull --target standard -t meeting-assistant:a842ba1-p1 .` at a quiet hour. Compose limits do not apply to builds.
- Check `df -h` first. The image and cache may take several GB.
- Keep the source at `a842ba1` plus our patches. Review the diff before taking any upstream update.
- Keep the previous image tag for rollback. Do not use `compose.ocr.yaml`.

### Step 9. Use a dedicated Zoom account

Create a new Zoom account only for the bot: unique password, no payment method, no admin role. The app saves the password automatically, and anyone who breaks into the container can decrypt it. Leave Zoom 2FA off only if automatic re-login is needed. If the meetings admit guests, connect no account at all.

### Step 10. Operating rules

- Set each schedule to `America/New_York`. The default is `Europe/Moscow`.
- Schedule the bot about 5 minutes early and check that it started. A run seen 60 seconds late is skipped.
- Do not deploy, reboot, or connect or check the Zoom account near or during a recording.
- Leave Deepgram, OpenAI, z.ai, Whisper, GigaAM, Jira and webhooks unconfigured. Recording needs none of them.
- Use plain `/j/<id>?pwd=` meeting links, not personal registration links.
- If a recording is marked failed, copy `screen.partial.mp4` and `audio-parts/` before deleting it.
- When retiring the bot or after a suspected leak, change the Zoom password and sign out all devices. Disconnecting in the app does not end the Zoom session.

### Step 11. Optional extras

- Add a Traefik `ipAllowList` if the operator's address is stable or a VPN is available.
- Enable the Traefik access log so failed logins are visible.
- Later, run the container as a non-root user and restore the Chromium sandbox. Both need code changes and separate testing.

### Step 12. Acceptance tests

| Test | Pass condition |
|---|---|
| `curl -s -o /dev/null -w '%{http_code}' https://<host>/api/sessions` | `401` |
| Connect to port 8088 on the VPS public IP from outside | Refused or times out |
| `docker inspect meeting-assistant` | Only network is `traefik_meeting`; no published port except optional `127.0.0.1:8088` |
| From inside the container, connect to a Postgres or n8n container IP and to the host gateway | All fail |
| `docker restart`, then `docker kill` followed by `docker start` | Healthy both times |
| Zoom sign-in, then a 10-minute recorded meeting | Completes, and audio is audible |
| `ffprobe` on `screen.mp4` | `1280x720` |
| `docker stats`, `df /tmp` in the container, and `nr_throttled` in `cpu.stat`, all during the recording | Memory below 3 GB, `/tmp` not near full, no heavy throttling |
| Load vidwell, bookwell, n8n and DocuSeal during the recording | All respond normally |

If throttling is heavy, try `cpus: 1.7`, or use the `screenshots` or `audio` recording mode.

## 3. Findings

57 findings: 6 high, 13 medium, 25 low, 13 info. None was refuted, so none was dropped. Severity is the value after the second check.

Some issues were found by more than one reviewer and keep separate rows. Where reviewers rated the same issue differently, both ratings are shown; plan by the higher one. Confidence: C = confirmed by reading, P = plausible, C/P = code confirmed but impact plausible.

### High

| ID | Conf. | Verdict | Finding | Location | Mitigation |
|---|---|---|---|---|---|
| CB-1 | C | confirmed | Chromium runs as root with no sandbox or site isolation | `third-party/vexa/remote-browser/args.ts:32` | Steps 1, 3, 4, 5 |
| CB-2 | C/P | confirmed | Pinned Playwright 1.56.0 ships Chromium 141, over a year old | `Dockerfile:1` | Step 1 |
| CB-6 | C | confirmed | No CPU, memory or process limits | `compose.yaml:3` | Step 4 |
| RES-2 | C/P | confirmed | One recording can take most of a 2-vCPU host | `compose.yaml:3` | Step 4 |
| RES-1 | C | confirmed | `CAPTURE_SIZE` never reaches the recorder, so 720p breaks recording (functional) | `src/infrastructure/recording-environment.ts:18` | Steps 2a, 4 |
| OUT-OF-ANGLE-1 | C/P | confirmed | Same defect as RES-1; affects audio-only mode too | `src/infrastructure/recording-environment.ts:18` | Steps 2a, 4 |

### Medium

| ID | Conf. | Verdict | Finding | Location | Mitigation |
|---|---|---|---|---|---|
| SEC-1 | C/P | downgraded | Unsandboxed root browser can read every secret (see CB-1) | `third-party/vexa/remote-browser/args.ts:32` | Steps 1, 3, 4, 9 |
| SC-1 | C/P | downgraded | Outdated Chromium, unsandboxed and root (see CB-2) | `Dockerfile:1` | Step 1 |
| CB-3 | C | downgraded | Encryption at rest does not protect the Zoom password from a compromised container | `src/infrastructure/security/credential-store.ts:38` | Steps 6, 9; accept |
| HTTP-3 | P | confirmed | App password holder can start and operate a Zoom sign-in with the stored password | `src/providers/meeting/zoom/connection.ts:63` | Steps 6, 9 |
| CB-4 | P | downgraded | Copying the sibling network pattern would expose Postgres and n8n | `compose.yaml:2` | Step 3 |
| CB-10 | C | confirmed | No capability, read-only or no-new-privileges hardening | `compose.yaml:3` | Step 4 |
| CB-5 | C | downgraded | Recordings can fill the host disk to about 272 MiB free | `compose.yaml:17` | Steps 2b, 4, 7 |
| RES-3 | C | downgraded | Default free-space floor is too low for a disk shared with Postgres | `src/core/recording/space.ts:13` | Step 4 |
| RES-4 | C/P | confirmed | Cleanup is off by default, and audio chunks are never removed automatically | `src/server/storage-settings.ts:17` | Step 7 |
| RES-5 | C/P | confirmed | No maximum recording duration | `src/worker/main.ts:273` | Step 2b |
| RES-6 | P | plausible | Stale Xvfb lock may cause a restart loop | `deploy/entrypoint.sh:8` | Step 4 (`/tmp` tmpfs) |
| RES-9 | C/P | confirmed | Schedule is skipped if first seen 60 s late; default time zone is Moscow | `src/core/scheduling/schedules.ts:251` | Steps 2c, 10 |
| CB-7 | C | confirmed | 1080p was hard-coded; the current patch is incomplete (see RES-1) | `src/core/recording/writer.ts:133` | Steps 2a, 4 |

### Low

| ID | Conf. | Verdict | Finding | Location | Mitigation |
|---|---|---|---|---|---|
| HTTP-1 | C | downgraded | One static password, no throttling or failure log | `src/server/app.ts:56` | Steps 4, 6, 11 |
| SEC-4 | C | downgraded | Same issue as HTTP-1 | `src/server/app.ts:56` | Steps 4, 6, 11 |
| CB-11 | C | downgraded | Zoom sign-in view sits behind the same password | `src/server/routes/settings.ts:45` | Steps 4, 6 |
| HTTP-2 | C | downgraded | Logged-in user can make the server call internal addresses | `src/server/routes/provider-settings.ts:17` | Steps 3, 5 |
| EGRESS-1 | C/P | downgraded | Same issue as HTTP-2 | `src/infrastructure/settings/compatible-models.ts:32` | Steps 3, 5 |
| CB-8 | P | downgraded | Outbound traffic to host and private networks is unrestricted | `compose.yaml:4` | Step 5 |
| HTTP-5 | P | plausible | Loopback publishing fails if Traefik is bridged | `compose.yaml:10` | Step 3 |
| SEC-11 | C/P | confirmed | Traffic between Traefik and the app is plaintext | `public/zoom-settings.js:121` | Step 3 |
| CB-9 | C | downgraded | Bind-mount source is not validated and is written as root | `compose.yaml:21` | Steps 4, 6 |
| SEC-2 | C | downgraded | Encryption key is stored beside the encrypted data | `src/infrastructure/security/credential-store.ts:44` | Step 6 |
| SEC-3 | C | downgraded | Zoom password is saved automatically with no opt-out | `src/providers/meeting/zoom/connection.ts:152` | Step 9 |
| CB-13 | C | confirmed | Zoom cookies in `/tmp` can survive a crash | `src/providers/meeting/zoom/login-browser.ts:34` | Step 4 |
| SEC-5 | C/P | downgraded | Same issue as CB-13 | `src/worker/profiles.ts:5` | Step 4 |
| RES-7 | C | downgraded | `/tmp` profiles and logs use host disk without a cap | `src/worker/profiles.ts:5` | Step 4 |
| SEC-6 | C | confirmed | Scheduled links are stored with plaintext passcodes | `src/core/scheduling/schedules.ts:173` | Step 6; accept |
| SEC-7 | C/P | confirmed | Log redaction misses `tk=` and URL-encoded passcodes | `src/infrastructure/security/redact.ts:3` | Step 10; accept |
| SEC-8 | C/P | confirmed | Diagnostic screenshots are unmasked and outlive cleanup | `src/worker/main.ts:65` | Delete the meeting; accept |
| SEC-9 | C | confirmed | `APP_PASSWORD` is a plain environment variable | `compose.yaml:13` | Step 6 |
| EGRESS-4 | C/P | confirmed | Deepgram upload sends no model-training opt-out | `src/providers/stt/deepgram/index.ts:39` | Step 10 (no key) |
| SC-2 | C | confirmed | Base image is pinned by tag, not digest | `Dockerfile:2` | Step 1 |
| SC-4 | C/P | confirmed | Image is built on the production host | `compose.yaml:4` | Step 8 |
| RES-12 | P | plausible | Build is outside the limits and uses several GB | `Dockerfile:36` | Step 8 |
| RES-8 | C | confirmed | No log rotation | `compose.yaml:3` | Step 4 |
| RES-10 | C/P | confirmed | Slow stop can mark a recoverable video as failed | `src/core/recording/writer.ts:185` | Step 10; accept |
| RES-11 | C/P | confirmed | Zoom sign-in can run a second browser during a recording | `src/providers/meeting/zoom/connection.ts:60` | Step 10 |

### Info

| ID | Conf. | Verdict | Finding | Location | Mitigation |
|---|---|---|---|---|---|
| HTTP-4 | C | downgraded | Local mode has no login; the planned server mode avoids it | `src/server/access.ts:32` | Step 4 |
| HTTP-6 | C | downgraded | `PUBLIC_ORIGIN` must be set; the app sends no HSTS | `src/server/app.ts:78` | Step 4 |
| HTTP-7 | C | confirmed | Only `/health` and URL parsing run before login | `src/server/app.ts:52` | Step 4 |
| CB-12 | C | confirmed | Display and audio have no access control inside the container | `deploy/entrypoint.sh:5` | Accept; no host networking |
| SEC-10 | C | confirmed | A pre-created data directory keeps loose permissions | `src/server/main.ts:35` | Step 6 |
| SEC-12 | C | confirmed | Webhook and model keys may be sent over plain HTTP | `src/plugins/outgoing-webhooks/backend.ts:15` | Step 10 |
| EGRESS-3 | C | downgraded | Same issue as SEC-12; also covers speech-to-text | `src/plugins/outgoing-webhooks/backend.ts:15` | Step 10 |
| SEC-13 | C | confirmed | Disconnect does not end the Zoom session | `src/infrastructure/settings/zoom-settings.ts:110` | Step 10 |
| SC-3 | C | downgraded | apt packages are unversioned | `Dockerfile:12` | Step 8 |
| SC-5 | C/P | downgraded | Stealth plugin has old dependencies; Zoom may object to it | `package-lock.json` | Step 9; accept |
| SC-6 | C | confirmed | OCR build installs Pillow without hashes | `Dockerfile:33` | Step 8 (not used) |
| EGRESS-2 | C/P | downgraded | Browser has no outbound allowlist | `third-party/vexa/remote-browser/browser.ts:63` | Step 5 |
| EGRESS-5 | P | confirmed | Browser flags may override Playwright's defaults | `src/worker/browser.ts:17` | Accept |

## 4. Residual risks we accept

| Risk | Why it is acceptable |
|---|---|
| A new Chromium exploit could take over the container, which still runs as root without the browser sandbox | It needs a working exploit delivered through Zoom. The network, firewall and capability limits contain it, but a kernel or Docker flaw could still allow escape to the host. |
| That attacker could read the Zoom password, session and recordings | Chromium and the server share one user, so encryption does not help. A dedicated, low-value Zoom account limits the loss. Recordings remain exposed until deleted. |
| One password controls everything | There is one trusted operator, and a random 64-character password over HTTPS cannot practically be guessed. |
| The container can reach any public internet address | Zoom's address ranges change and it needs UDP media. |
| Other apps may be slower during a recording | The app is capped at 1.5 of 2 vCPUs and has low priority. Actual load is unmeasured until step 12. |
| Low disk space stops a recording | Losing part of a recording is better than breaking Postgres. |
| Zoom may block or challenge the bot | It hides browser automation. Using a dedicated account protects the main one. |
| Scheduled links, unusual tokens and error screenshots may sit unencrypted on disk | Files are readable only by root, and logs and screenshots are not served over HTTP. |

## 5. Checked and found clean

**Login and web surface**
- Every route except `/health` requires the password, including downloads and the Zoom sign-in view. The comparison is constant-time, and server mode refuses a blank password.
- Path traversal, symlink and hard-link tricks are blocked on downloads and static files.
- Cross-site writes are blocked by content-type and origin checks. Request bodies are size-capped.
- Forwarded headers are ignored, so they cannot be spoofed. A strict content security policy is sent, and no unsafe HTML insertion was found.
- Meeting links must be HTTPS on `zoom.us` or a subdomain, so the bot cannot be pointed at other sites through that field.

**Secrets**
- Encryption is AES-256-GCM with a random key and a fresh IV per write. Secret files are `0600` and written atomically.
- No route returns the Zoom password or any API key, and no log path for them was found. Ordinary `pwd=` values are redacted.
- Saved keys are not reused when a destination changes, and credentials are not sent on through redirects.
- Sign-in runs on a separate display, so it is not captured in recordings.
- No secrets were found by filename in the current tree. Git history was not scanned.

**Container**
- Upstream uses no privileged mode, Docker socket, host network, added capabilities or devices.
- No VNC or remote-debugging port is opened. The port 9222 flags exist but are never used.
- Display and audio services do not listen on TCP.

**Supply chain**
- All 78 npm packages come from the npm registry with matching integrity hashes. OSV listed no known vulnerability for any of them. This does not cover Chromium, apt packages or Pillow.
- The only install script that runs on Linux is esbuild's.
- The vendored Vexa code matches its upstream apart from the documented changes. The ends of two diffs, `admission.ts` and `escalation.ts`, were not read.

**Outbound traffic**
- There is no telemetry, update check or hidden endpoint. With no provider keys saved, only Chromium goes out, to Zoom and whatever Zoom's pages load.
- TLS certificate checks are on everywhere. The web interface loads nothing from third parties.

**Resource handling**
- Only one meeting can record at a time, and join retries are limited to 4.
- A full disk is detected and saved audio is kept. Shutdown has time limits, and orphaned processes are cleaned up.
