#!/usr/bin/env bash
# rsync this checkout to the VPS and (re)build the container. Usage: deploy/tim/deploy-vps.sh [--no-up]
# Scope: only /docker/meeting-assistant on the VPS (Tim approved this stack on 2026-12-25).
set -euo pipefail
cd "$(dirname "$0")/../.."
rsync -az --delete --exclude node_modules --exclude dist --exclude .git --exclude data --rsync-path="sudo rsync" ./ vps:/docker/meeting-assistant/src/
scp -q deploy/tim/docker-compose.yml vps:/tmp/ma-compose.yml
scp -q deploy/tim/handoff.py vps:/tmp/ma-handoff.py
ssh vps 'sudo mv /tmp/ma-compose.yml /docker/meeting-assistant/docker-compose.yml && sudo mv /tmp/ma-handoff.py /docker/meeting-assistant/handoff.py && sudo chown root:root /docker/meeting-assistant/docker-compose.yml /docker/meeting-assistant/handoff.py && sudo chmod 700 /docker/meeting-assistant/handoff.py'
if [ "${1:-}" != "--no-up" ]; then
  ssh vps 'sudo docker compose --project-directory /docker/meeting-assistant build --quiet && sudo docker compose --project-directory /docker/meeting-assistant up -d && sleep 8 && sudo docker compose --project-directory /docker/meeting-assistant ps && curl -s -o /dev/null -w "health %{http_code}\n" http://127.0.0.1:8088/health'
else
  ssh vps 'sudo docker compose --project-directory /docker/meeting-assistant build --quiet && echo built'
fi
