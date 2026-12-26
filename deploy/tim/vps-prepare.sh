#!/usr/bin/env bash
# One-time VPS preparation for the meeting-assistant stack. Run as root on the VPS.
# Creates the isolated proxy network, the egress firewall unit, the env files and the hand-off timer.
# Idempotent: safe to re-run. Scope: /docker/meeting-assistant plus one network attachment on the reverse proxy.
set -euo pipefail
APP_HOST="${APP_HOST:-notetaker.srv1165258.hstgr.cloud}"
BOT_IP=172.30.88.10
PROXY_CONTAINER="$(docker ps --filter ancestor=traefik --format '{{.Names}}' | head -1)"
D=/docker/meeting-assistant

install -d -m 700 -o root -g root "$D" "$D/data" "$D/data/recordings"
umask 077

# 1. isolated network for proxy <-> bot only
if ! docker network inspect traefik_meeting >/dev/null 2>&1; then
  docker network create --subnet 172.30.88.0/24 traefik_meeting >/dev/null
fi
if [ -n "$PROXY_CONTAINER" ] && ! docker inspect "$PROXY_CONTAINER" -f '{{json .NetworkSettings.Networks}}' | grep -q traefik_meeting; then
  docker network connect traefik_meeting "$PROXY_CONTAINER"
fi

# 2. egress fence: the bot may reach the public internet (Zoom) but not the host or any private range
cat > /usr/local/sbin/meeting-assistant-fence.sh <<EOF
#!/usr/bin/env bash
# Drop NEW connections from the meeting-assistant container to the host and to private networks.
set -u
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16; do
  iptables -C DOCKER-USER -s $BOT_IP -d \$net -m conntrack --ctstate NEW -j DROP 2>/dev/null || \
  iptables -I DOCKER-USER -s $BOT_IP -d \$net -m conntrack --ctstate NEW -j DROP
done
iptables -C INPUT -s $BOT_IP -m conntrack --ctstate NEW -j DROP 2>/dev/null || \
iptables -I INPUT -s $BOT_IP -m conntrack --ctstate NEW -j DROP
EOF
chmod 700 /usr/local/sbin/meeting-assistant-fence.sh
cat > /etc/systemd/system/meeting-assistant-fence.service <<'EOF'
[Unit]
Description=Egress fence for the meeting-assistant container
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/meeting-assistant-fence.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# 3. env files (created once; never overwritten)
if [ ! -s "$D/.env" ]; then
  printf 'APP_HOST=%s\nAPP_PASSWORD=%s\n' "$APP_HOST" "$(openssl rand -hex 32)" > "$D/.env"
fi
chmod 600 "$D/.env"
if [ ! -s "$D/handoff.env" ]; then
  VW_EMAIL="$(grep -E '^ADMIN_EMAIL=' /docker/vidwell/api.env | cut -d= -f2-)"
  VW_PASS="$(grep -E '^ADMIN_PASSWORD=' /docker/vidwell/api.env | cut -d= -f2-)"
  printf 'VIDWELL_BASE_URL=https://vidwell.srv1165258.hstgr.cloud\nVIDWELL_EMAIL=%s\nVIDWELL_PASSWORD=%s\nVIDWELL_TITLE_PREFIX=\n' "$VW_EMAIL" "$VW_PASS" > "$D/handoff.env"
fi
chmod 600 "$D/handoff.env"

# 4. hand-off timer units (installed; enabled by deploy once the first recording is verified)
cp "$D/src/deploy/tim/handoff.service" /etc/systemd/system/meeting-assistant-handoff.service
cp "$D/src/deploy/tim/handoff.timer" /etc/systemd/system/meeting-assistant-handoff.timer
systemctl daemon-reload
systemctl enable --now meeting-assistant-fence.service >/dev/null
echo "network: $(docker network inspect traefik_meeting -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}')  proxy attached: $(docker inspect "$PROXY_CONTAINER" -f '{{json .NetworkSettings.Networks}}' | grep -c traefik_meeting)"
echo "fence rules: $(iptables -S DOCKER-USER | grep -c "$BOT_IP") in DOCKER-USER, $(iptables -S INPUT | grep -c "$BOT_IP") in INPUT"
echo "env: $(wc -l < "$D/.env") lines; handoff.env: $(wc -l < "$D/handoff.env") lines"
