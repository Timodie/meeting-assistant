#!/bin/bash
set -eu
umask 077
mkdir -p -m 700 /data
CAPTURE_SIZE="${CAPTURE_SIZE:-1920x1080}"
case "$CAPTURE_SIZE" in [0-9][0-9][0-9]*x[0-9][0-9][0-9]*) ;; *) CAPTURE_SIZE=1920x1080 ;; esac
export CAPTURE_SIZE
Xvfb :99 -screen 0 "${CAPTURE_SIZE}x24" -ac -nolisten tcp >/tmp/xvfb.log 2>&1 &
ready=0
for attempt in $(seq 1 60); do
  if xdpyinfo -display :99 >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.2
done
if [ "$ready" != 1 ]; then echo 'Xvfb failed to start' >&2; exit 1; fi
fluxbox >/tmp/fluxbox.log 2>&1 &
pulseaudio --system --daemonize=no --disallow-exit --exit-idle-time=-1 -nF /app/deploy/pulse.pa >/tmp/pulse.log 2>&1 &
exec node dist/src/server/main.js
