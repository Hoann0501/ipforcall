#!/bin/bash
set -euo pipefail

APP_DIR="/var/www/ipforcall"
ENV_FILE="$APP_DIR/.env"
CADDYFILE="/etc/caddy/Caddyfile"
DOMAIN="${1:?Usage: setup_caddy_coturn.sh <DOMAIN> <TURN_DOMAIN> [VPS_IP] [HOST_DEVICE_KEY]}"
TURN_DOMAIN="${2:?Usage: setup_caddy_coturn.sh <DOMAIN> <TURN_DOMAIN> [VPS_IP] [HOST_DEVICE_KEY]}"
VPS_IP="${3:-$(curl -4 -fsS https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')}"
HOST_DEVICE_KEY_ARG="${4:-}"

mkdir -p "$APP_DIR"

# 1. Generate .env with strong random TURN_SECRET if missing (preserve existing secret)
if [ ! -f "$ENV_FILE" ]; then
  SECRET=$(openssl rand -hex 32)
  cat > "$ENV_FILE" <<EOF
PORT=8788
BIND_HOST=127.0.0.1
PUBLIC_DOMAIN=${DOMAIN}
TURN_HOST=${TURN_DOMAIN}
TURN_PORT=3478
TURN_SECRET=${SECRET}
TURN_TTL_SECONDS=43200
MAX_VIEWERS=8
SFU_PUBLIC_IP=${VPS_IP}
SFU_PORT=40000
SFU_HTTP_ADDR=127.0.0.1:8789
SFU_URL=http://127.0.0.1:8789
DEFAULT_PIN=
HOST_DEVICE_KEY=${HOST_DEVICE_KEY_ARG:-CHANGE_ME_DEVICE_KEY}
EOF
  chmod 600 "$ENV_FILE"
  echo "[SETUP] Created $ENV_FILE with fresh TURN_SECRET."
else
  echo "[SETUP] Preserved existing $ENV_FILE."
fi

upsert_env() {
  local k="$1"
  local v="$2"
  if [ -z "$v" ]; then return 0; fi
  if grep -qE "^${k}=" "$ENV_FILE"; then
    sed -i "s|^${k}=.*|${k}=${v}|" "$ENV_FILE"
  else
    echo "${k}=${v}" >> "$ENV_FILE"
  fi
}

upsert_env "SFU_PUBLIC_IP" "${VPS_IP}"
upsert_env "SFU_PORT" "40000"
upsert_env "SFU_HTTP_ADDR" "127.0.0.1:8789"
upsert_env "SFU_URL" "http://127.0.0.1:8789"
upsert_env "MAX_VIEWERS" "8"

if [ -f "$APP_DIR/ipforcall-sfu" ]; then
  chmod +x "$APP_DIR/ipforcall-sfu"
fi

if [ -n "$HOST_DEVICE_KEY_ARG" ]; then
  if grep -qE '^HOST_DEVICE_KEY=' "$ENV_FILE"; then
    CUR_KEY=$(grep -E '^HOST_DEVICE_KEY=' "$ENV_FILE" | head -n1 | cut -d'=' -f2-)
    if [ -z "$CUR_KEY" ] || [ "$CUR_KEY" = "CHANGE_ME_DEVICE_KEY" ]; then
      sed -i "s|^HOST_DEVICE_KEY=.*|HOST_DEVICE_KEY=${HOST_DEVICE_KEY_ARG}|" "$ENV_FILE"
    fi
  else
    echo "HOST_DEVICE_KEY=${HOST_DEVICE_KEY_ARG}" >> "$ENV_FILE"
  fi
fi

TURN_SECRET_VAL=$(grep -E '^TURN_SECRET=' "$ENV_FILE" | head -n1 | cut -d'=' -f2-)
if [ -z "$TURN_SECRET_VAL" ] || [ "$TURN_SECRET_VAL" = "CHANGE_ME_STRONG_SECRET" ]; then
  TURN_SECRET_VAL=$(openssl rand -hex 32)
  sed -i "s|^TURN_SECRET=.*|TURN_SECRET=${TURN_SECRET_VAL}|" "$ENV_FILE"
fi

# 2. Install & configure coturn (UDP/TCP 3478 + narrow media relay range)
if ! command -v turnserver >/dev/null 2>&1; then
  echo "[SETUP] Installing coturn..."
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends coturn
fi

if [ -f /etc/default/coturn ]; then
  sed -i 's/^#\?TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn
fi

cat > /etc/turnserver.conf <<EOF
listening-port=3478
listening-ip=0.0.0.0
external-ip=${VPS_IP}
realm=${TURN_DOMAIN}
use-auth-secret
static-auth-secret=${TURN_SECRET_VAL}
fingerprint
min-port=49152
max-port=49352
no-multicast-peers
no-loopback-peers
denied-peer-ip=10.0.0.0-10.255.255.255
denied-peer-ip=172.16.0.0-172.31.255.255
denied-peer-ip=192.168.0.0-192.168.255.255
denied-peer-ip=127.0.0.0-127.255.255.255
total-quota=100
bps-capacity=0
stale-nonce=600
simple-log
EOF

systemctl enable coturn >/dev/null 2>&1 || true
systemctl restart coturn
echo "[SETUP] coturn configured and running on port 3478."

# 3. Open TURN and SFU ports in UFW if UFW is active
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 3478/tcp >/dev/null 2>&1 || true
  ufw allow 3478/udp >/dev/null 2>&1 || true
  ufw allow 40000/tcp >/dev/null 2>&1 || true
  ufw allow 40000/udp >/dev/null 2>&1 || true
  ufw allow 49152:49352/udp >/dev/null 2>&1 || true
  echo "[SETUP] UFW rules added for coturn & SFU."
fi

# 4. Safely append Caddy site block for DOMAIN without disturbing other sites
if [ -f "$CADDYFILE" ]; then
  if ! grep -qE "(^|[[:space:]])${DOMAIN}([[:space:]]|\{|$)" "$CADDYFILE"; then
    BACKUP_CADDY="${CADDYFILE}.bak_$(date +%s)"
    cp "$CADDYFILE" "$BACKUP_CADDY"
    cat >> "$CADDYFILE" <<EOF

${DOMAIN} {
    encode zstd gzip
    reverse_proxy 127.0.0.1:8788
}
EOF
    if caddy validate --config "$CADDYFILE" >/dev/null 2>&1; then
      systemctl reload caddy
      echo "[SETUP] Added ${DOMAIN} to Caddyfile and reloaded Caddy."
    else
      echo "[ERROR] Caddyfile validation failed, restoring backup so WebSP stays safe!"
      cp "$BACKUP_CADDY" "$CADDYFILE"
      exit 1
    fi
  else
    echo "[SETUP] ${DOMAIN} already present in Caddyfile."
  fi
else
  echo "[WARN] $CADDYFILE not found; configure reverse proxy for 127.0.0.1:8788 manually."
fi
