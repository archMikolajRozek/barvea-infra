#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
# BARVEA — LXC 202 barvea-rtc (10.10.0.60): serwer mediów LiveKit dla komunikatora A/V.
# Plan: KOMUNIKATOR-AV-LIVEKIT-2026-12.md. Uruchamiać jako root W LXC 202. Idempotentny.
#
#   bash setup-livekit.sh                 # etap A: instalacja, klucze, start bez mediów publicznych
#   MEDIA_IP=1.2.3.4 bash setup-livekit.sh   # etap B: node_ip = MEDIA_IP + TURN (UDP 3478, TLS 443 gdy jest cert)
#
# Wymaga obok (pct push z hosta): /root/root-ca.crt — root CA instancji (webhook https://app.barvea.internal).
# Klucze API: generowane TU, raz; nigdy nie wypisywane. Dla appki: /root/livekit-app-env (600).
# ═══════════════════════════════════════════════════════════════════
set -euo pipefail
LK_VERSION="${LK_VERSION:-1.13.11}"
LK_SHA256="${LK_SHA256:-1e9ee90ca301e1842b2887fc77cb122759756a9c8aeb4334ee91de3325ec43fb}"   # livekit_1.13.11_linux_amd64.tar.gz (checksums.txt z GitHub)
MEDIA_IP="${MEDIA_IP:-}"
APP_IP="10.10.0.30"
LAN_IP="10.10.0.60"
TURN_DOMAIN="turn.barvea.com"
CONF=/etc/livekit/livekit.yaml
TLS_DIR=/etc/livekit/tls
log() { printf '\n\033[1;36m── %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mFATAL: %s\033[0m\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "uruchom jako root"

log "pakiety"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates openssl caddy >/dev/null
grep -q 'turn-cert.sh' /etc/caddy/Caddyfile 2>/dev/null || systemctl disable --now caddy >/dev/null 2>&1 || true   # domyślny Caddy wyłączony do etapu B; po turn-cert.sh zostaje (odnawia cert)

log "livekit-server $LK_VERSION"
if ! /usr/local/bin/livekit-server --version 2>/dev/null | grep -q "$LK_VERSION"; then
  T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
  curl -fsSL -o "$T/lk.tgz" "https://github.com/livekit/livekit/releases/download/v${LK_VERSION}/livekit_${LK_VERSION}_linux_amd64.tar.gz"
  echo "$LK_SHA256  $T/lk.tgz" | sha256sum -c - >/dev/null || die "sha256 paczki LiveKit się nie zgadza — STOP"
  tar -xzf "$T/lk.tgz" -C "$T" livekit-server
  install -m 755 "$T/livekit-server" /usr/local/bin/livekit-server
fi
/usr/local/bin/livekit-server --version

log "użytkownik, katalogi, root CA, hosts"
id livekit >/dev/null 2>&1 || useradd --system --home /var/lib/livekit --shell /usr/sbin/nologin livekit
install -d -o root -g livekit -m 750 /etc/livekit "$TLS_DIR"
if [ -f /root/root-ca.crt ]; then
  install -m 644 /root/root-ca.crt /usr/local/share/ca-certificates/barvea-root-ca.crt && update-ca-certificates >/dev/null
else
  echo "⚠️  brak /root/root-ca.crt — webhook do https://app.barvea.internal nie przejdzie weryfikacji TLS"
fi
grep -q 'app.barvea.internal' /etc/hosts || echo "$APP_IP app.barvea.internal" >> /etc/hosts

log "klucze API (raz; nie wypisuję)"
KEYS=/etc/livekit/keys.env
if [ ! -f "$KEYS" ]; then
  K="API$(openssl rand -hex 6 | tr 'a-f' 'A-F')"
  S="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 48)"
  ( umask 077; printf 'LK_KEY=%s\nLK_SECRET=%s\n' "$K" "$S" > "$KEYS" )
fi
. "$KEYS"

log "konfiguracja $CONF"
TURN_BLOCK="turn:
  enabled: false"
NODE_LINE=""
if [ -n "$MEDIA_IP" ]; then
  NODE_LINE="  node_ip: $MEDIA_IP"
  if [ -s "$TLS_DIR/turn.crt" ] && [ -s "$TLS_DIR/turn.key" ]; then
    TURN_BLOCK="turn:
  enabled: true
  domain: $TURN_DOMAIN
  udp_port: 3478
  tls_port: 443
  cert_file: $TLS_DIR/turn.crt
  key_file: $TLS_DIR/turn.key"
  else
    TURN_BLOCK="turn:
  enabled: true
  domain: $TURN_DOMAIN
  udp_port: 3478"
    echo "ℹ️  brak certu TURN — TURN tylko UDP 3478; TLS 443 po uzyskaniu certu (rtc/turn-cert.sh)"
  fi
fi
TMP=$(mktemp)
cat > "$TMP" <<YAML
# BARVEA LiveKit — wygenerowane przez rtc/setup-livekit.sh $(date -I). Nie edytować ręcznie.
port: 7880
bind_addresses:
  - $LAN_IP
rtc:
  tcp_port: 7881
  udp_port: 7882
  use_external_ip: false
$NODE_LINE
$TURN_BLOCK
keys:
  $LK_KEY: $LK_SECRET
webhook:
  api_key: $LK_KEY
  urls:
    - https://app.barvea.internal/api/v1/comm/livekit/webhook
room:
  empty_timeout: 300
  max_participants: 50
logging:
  level: info
YAML
install -o root -g livekit -m 640 "$TMP" "$CONF"; rm -f "$TMP"

log "dla appki: /root/livekit-app-env (600) — przenosimy na VM 102 dopiero na końcu (LIVEKIT_URL włącza przyciski rozmów)"
( umask 077; printf 'LIVEKIT_URL=wss://rtc.barvea.com\nLIVEKIT_API_URL=http://%s:7880\nLIVEKIT_API_KEY=%s\nLIVEKIT_API_SECRET=%s\nLIVEKIT_WEBHOOK_KEY=%s\n' "$LAN_IP" "$LK_KEY" "$LK_SECRET" "$LK_KEY" > /root/livekit-app-env )

log "systemd"
cat > /etc/systemd/system/livekit.service <<'UNIT'
[Unit]
Description=LiveKit media server (BARVEA komunikator A/V)
After=network-online.target
Wants=network-online.target

[Service]
User=livekit
Group=livekit
ExecStart=/usr/local/bin/livekit-server --config /etc/livekit/livekit.yaml
Restart=on-failure
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable livekit >/dev/null
systemctl restart livekit
sleep 3
systemctl is-active livekit >/dev/null && echo "✓ livekit active" || { journalctl -u livekit -n 30 --no-pager; die "livekit nie wstał"; }
curl -fsS "http://$LAN_IP:7880/" && echo "  ← sygnalizacja odpowiada na $LAN_IP:7880"
echo "Klucz API: $LK_KEY (sekret tylko w $KEYS i /root/livekit-app-env)"
[ -n "$MEDIA_IP" ] && echo "node_ip = $MEDIA_IP" || echo "Etap A (bez MEDIA_IP): media publiczne jeszcze NIE działają — sygnalizacja/API/webhook tak."
