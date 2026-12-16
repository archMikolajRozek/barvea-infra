#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
# BARVEA — LXC 202: certyfikat Let's Encrypt dla turn.barvea.com (TURN/TLS na 443) + odnawianie.
# Caddy w LXC = tylko menedżer certu: HTTP-01 na :80 (MEDIA_IP:80 → DNAT tutaj), strona na :8443
# (nieeksponowanym), bez TLS-ALPN (443 zajmuje LiveKit). Po uzyskaniu/odnowieniu: kopia do
# /etc/livekit/tls/ i restart LiveKit (path unit). Uruchamiać jako root W LXC 202, PO:
#   - DNS turn.barvea.com A → MEDIA_IP (DNS-only, szara chmurka),
#   - regułach nft hosta (MEDIA_IP:80 → 10.10.0.60:80),
#   - MEDIA_IP=… bash setup-livekit.sh (node_ip ustawiony).
#   MEDIA_IP=178.63.205.245 bash turn-cert.sh
# ═══════════════════════════════════════════════════════════════════
set -euo pipefail
MEDIA_IP="${MEDIA_IP:?podaj MEDIA_IP=…}"
DOMAIN="turn.barvea.com"
CERT_DIR="/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$DOMAIN"
TLS_DIR=/etc/livekit/tls
die() { printf '\033[1;31mFATAL: %s\033[0m\n' "$*" >&2; exit 1; }

getent hosts "$DOMAIN" | grep -q "$MEDIA_IP" || echo "⚠️  $DOMAIN nie rozwiązuje się jeszcze na $MEDIA_IP w LXC (cache DNS?) — ACME i tak pyta publiczny DNS"

cat > /etc/caddy/Caddyfile <<CADDY
# BARVEA LXC 202 — Caddy tylko do certu TURN (rtc/turn-cert.sh). Nie serwuje ruchu użytkowników.
{
	admin off
	email admin@barvea.com
	http_port 80
	https_port 8443
}
$DOMAIN:8443 {
	tls {
		issuer acme {
			disable_tlsalpn_challenge
		}
	}
	respond "barvea-rtc" 200
}
CADDY
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 || die "Caddyfile LXC niepoprawny"
systemctl enable caddy >/dev/null
systemctl restart caddy

echo "czekam na certyfikat $DOMAIN (do 3 min)…"
for i in $(seq 1 36); do
  [ -s "$CERT_DIR/$DOMAIN.crt" ] && [ -s "$CERT_DIR/$DOMAIN.key" ] && break
  sleep 5
done
[ -s "$CERT_DIR/$DOMAIN.crt" ] || { journalctl -u caddy -n 30 --no-pager | cut -c1-220; die "brak certu — sprawdź DNS turn i DNAT MEDIA_IP:80"; }
echo "✓ cert: $(openssl x509 -in "$CERT_DIR/$DOMAIN.crt" -noout -subject -enddate | tr '\n' ' ')"

# kopia do LiveKit + odnawianie (path unit na pliku certu Caddy)
cat > /usr/local/sbin/livekit-turn-cert-sync <<SYNC
#!/bin/sh
# kopiuje cert TURN z Caddy do LiveKit i restartuje LiveKit, gdy się zmienił
set -e
SRC="$CERT_DIR"
if ! cmp -s "\$SRC/$DOMAIN.crt" $TLS_DIR/turn.crt 2>/dev/null; then
  install -o root -g livekit -m 640 "\$SRC/$DOMAIN.crt" $TLS_DIR/turn.crt
  install -o root -g livekit -m 640 "\$SRC/$DOMAIN.key" $TLS_DIR/turn.key
  systemctl restart livekit
  echo "turn cert zaktualizowany, livekit zrestartowany"
fi
SYNC
chmod 755 /usr/local/sbin/livekit-turn-cert-sync
printf '[Unit]\nDescription=Sync TURN cert to LiveKit\n\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/livekit-turn-cert-sync\n' > /etc/systemd/system/livekit-turn-cert.service
printf '[Unit]\nDescription=Watch Caddy cert for turn.barvea.com\n\n[Path]\nPathChanged=%s/%s.crt\n\n[Install]\nWantedBy=multi-user.target\n' "$CERT_DIR" "$DOMAIN" > /etc/systemd/system/livekit-turn-cert.path
systemctl daemon-reload
systemctl enable --now livekit-turn-cert.path >/dev/null
/usr/local/sbin/livekit-turn-cert-sync || true

# konfiguracja LiveKit z TURN/TLS (setup włącza TLS, gdy cert jest w $TLS_DIR)
MEDIA_IP="$MEDIA_IP" bash /root/setup-livekit.sh
