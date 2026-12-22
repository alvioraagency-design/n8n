#!/usr/bin/env bash
# Installs n8n next to the website. Safe to run again.
set -euo pipefail
trap 'echo "STOPPED at line $LINENO"' ERR
HOST=n8n.abnoubmarketer.com
IP=62.171.149.190
DIR=/srv/n8n
HERE=$(cd "$(dirname "$0")" && pwd)

[ "$(id -u)" = 0 ] || { echo "STOPPED: run with sudo"; exit 1; }
getent ahostsv4 "$HOST" | grep -q "^$IP " || { echo "STOPPED: $HOST does not point to $IP yet, try again in a few minutes"; exit 1; }
docker compose version >/dev/null

echo "1/4 Files and secrets"
install -d -m 700 "$DIR" "$DIR/backups"
install -m 644 "$HERE/compose.yml" "$DIR/compose.yml"
[ -f "$DIR/.env" ] || (umask 077; printf 'POSTGRES_PASSWORD=%s\nN8N_ENCRYPTION_KEY=%s\n' "$(openssl rand -hex 24)" "$(openssl rand -hex 32)" > "$DIR/.env")

echo "2/4 Starting n8n"
cd "$DIR"
docker compose pull -q
docker compose up -d
for i in $(seq 1 60); do curl -fs http://127.0.0.1:5678/healthz >/dev/null && break; sleep 5; done
curl -fs http://127.0.0.1:5678/healthz >/dev/null || { docker compose logs --tail 30 app; echo "STOPPED: n8n did not start"; exit 1; }

echo "3/4 Web address"
install -d /etc/caddy/apps
printf '%s {\n\treverse_proxy 127.0.0.1:5678\n}\n' "$HOST" > /etc/caddy/apps/n8n.caddy
chmod 644 /etc/caddy/apps/n8n.caddy
cp -a /etc/caddy/Caddyfile /etc/caddy/Caddyfile.before-n8n
grep -qF 'import /etc/caddy/apps/*.caddy' /etc/caddy/Caddyfile || printf '\nimport /etc/caddy/apps/*.caddy\n' >> /etc/caddy/Caddyfile
if ! { caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null 2>&1 && systemctl reload caddy; }; then
  cp -a /etc/caddy/Caddyfile.before-n8n /etc/caddy/Caddyfile; systemctl reload caddy
  echo "STOPPED: web settings rejected, old ones restored"; exit 1
fi

echo "4/4 Daily backup"
cat > /usr/local/bin/n8n-backup <<'B'
#!/bin/sh
set -e
umask 077
cd /srv/n8n
f=backups/n8n-$(date +%F).dump
docker compose exec -T db pg_dump -U n8n -Fc n8n > "$f.tmp"
mv "$f.tmp" "$f"
ls -1t backups/*.dump | tail -n +8 | xargs -r rm -f
B
chmod 755 /usr/local/bin/n8n-backup
printf '[Unit]\nDescription=n8n database backup\nAfter=docker.service\n[Service]\nType=oneshot\nExecStart=/usr/local/bin/n8n-backup\n' > /etc/systemd/system/n8n-backup.service
printf '[Unit]\nDescription=Daily n8n backup\n[Timer]\nOnCalendar=*-*-* 03:40\nPersistent=true\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/n8n-backup.timer
systemctl daemon-reload
systemctl enable -q --now n8n-backup.timer
/usr/local/bin/n8n-backup

sleep 20
echo "n8n:     $(curl -s -o /dev/null -w '%{http_code}' https://$HOST/healthz || true)"
echo "website: $(curl -s -o /dev/null -w '%{http_code}' https://abnoubmarketer.com/ || true)"
free -h | sed -n 2p
echo "ALL DONE"
