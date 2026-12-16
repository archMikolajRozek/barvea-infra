# Komunikator A/V — serwer mediów LiveKit (plan infry 2026-12-16)

Prośba APP: `app/docs/PLAN_KOMUNIKATOR_AV_2026-12-16.md` §9. Ten plik = decyzje infry + kroki wdrożenia.
Status: **WDROŻONE 16.12** (etap A+B). MEDIA_IP = **178.63.205.245** (dodatkowy IPv4, usługa `barvea-media-ip` na hoście), DNS `rtc` → 178.63.205.222 proxied, `turn` → 178.63.205.245 DNS-only. Testy z zewnątrz: rtc.barvea.com 200 przez CF; TURN/TLS 443 cert LE `turn.barvea.com` (do 2027-03-16, odnawianie: Caddy w LXC + `livekit-turn-cert.path`); TURN/UDP 3478 odpowiada STUN; ICE/TCP 7881 otwarty; UDP 7882 milczy na anonimowy STUN (normalne — tylko z poświadczeniami ICE). SSH/WG na MEDIA_IP zablokowane (input drop). Env appki: `/root/livekit-app-env` z LXC → `.env.production` (bez wyświetlania). GOTCHA: unit systemd przez `printf '%s\n' 'linia' …` — długi printf z \n łamał się przy wklejaniu w PuTTY.

## 1. Decyzje (rekomendacje infry; ostatnie słowo Miko)

| # | Temat | Rekomendacja | Dlaczego |
|---|---|---|---|
| D1 | Adres mediów | **Dodatkowy IPv4 Hetznera** (MEDIA_IP), ~1,70 €/mies. netto + 4,90 € jednorazowo | Media WebRTC nie przejdą przez Cloudflare. Główny adres serwera zostaje za CF. Atak DDoS na media = Hetzner wycina tylko MEDIA_IP, appka i Drive działają dalej. |
| D2 | Sygnalizacja (WSS) | **Przez Cloudflare**: `rtc.barvea.com` (pomarańczowa chmurka) → istniejący Caddy → LiveKit :7880 | Ukryty origin, WAF i limity CF, certyfikat jak dla app; CF przepuszcza WebSocket (bezczynność 100 s, LiveKit pinguje częściej). Zwalnia port 443 na MEDIA_IP. |
| D3 | TURN/TLS | **Na 443 MEDIA_IP** (`turn.barvea.com`, DNS-only), zamiast 5349 | Firmowe zapory zwykle przepuszczają tylko 443 — to jest cała wartość TURN/TLS. |
| D4 | Gdzie LiveKit | **Nowy LXC 202 `barvea-rtc` (10.10.0.60)**, natywna binarka (systemd), 2 rdzenie / 2 GB | Publiczny serwis UDP odseparowany od VM aplikacji (restart, awaria, podatność nie dotyka appki). LXC zamiast VM: host ma 64 GB i mało zapasu. |

## 2. Architektura

```
Klient ──WSS──> Cloudflare ──> MAIN_IP:443 ──DNAT(CF-only)──> VM102 Caddy  rtc.barvea.com ──> 10.10.0.60:7880 (LiveKit sygnalizacja)
Klient ──UDP 7882 / TCP 7881 / UDP 3478 / TCP 443 (TURN/TLS)──> MEDIA_IP ──DNAT 1:1──> LXC 202 10.10.0.60
App (VM102) ──http://10.10.0.60:7880──> LiveKit RoomService (API)      (LAN, nft w LXC: 7880 tylko z 10.10.0.30)
LiveKit ──https://app.barvea.internal/api/v1/comm/livekit/webhook──> Caddy internal → app:3005  (root CA w LXC)
```

Porty publiczne na MEDIA_IP (i NIC więcej): TCP 80 (tylko ACME HTTP-01 dla certu turn.barvea.com), TCP 443 (TURN/TLS), UDP 3478 (TURN/UDP), TCP 7881 (ICE/TCP), UDP 7882 (RTC, jeden port mux).

## 3. LiveKit — konfiguracja (LXC 202, `/etc/livekit/livekit.yaml`, 600)

```yaml
port: 7880
bind_addresses: ["10.10.0.60"]
rtc:
  tcp_port: 7881
  udp_port: 7882
  use_external_ip: false
  node_ip: <MEDIA_IP>
turn:
  enabled: true
  domain: turn.barvea.com
  tls_port: 443
  udp_port: 3478
  cert_file: /etc/livekit/tls/turn.crt
  key_file: /etc/livekit/tls/turn.key
keys:
  <API_KEY>: <API_SECRET>            # generowane w LXC, nigdy w czacie/repo
webhook:
  api_key: <API_KEY>
  urls: ["https://app.barvea.internal/api/v1/comm/livekit/webhook"]
room:
  empty_timeout: 300
  max_participants: 50
prometheus_port: 6789                # tylko LAN (nft), monitoring później
logging:
  level: info
```

- Certyfikat `turn.barvea.com`: Caddy natywnie w LXC jako menedżer certów (HTTP-01 na :80, serwuje na nieużywanym :8443), hook kopiuje cert do `/etc/livekit/tls/` i restartuje LiveKit przy odnowieniu (~co 60 dni, kilka sekund przerwy w trwających rozmowach — w nocy).
- Webhook: LiveKit podpisuje żądanie (JWT z API key/secret) — appka weryfikuje podpis. Root CA instancji w magazynie systemowym LXC (update-ca-certificates), `/etc/hosts`: `10.10.0.30 app.barvea.internal`.
- Port aplikacji to **3005** (nie 3000) — i tak idziemy przez Caddy internal.

## 4. Zmiany na hoście (barvea-host, nftables — KEEP-IN-SYNC `network/host-nftables.conf`)

- MEDIA_IP jako dodatkowy adres na `vmbr0` (`/etc/network/interfaces`: `up ip addr add <MEDIA_IP>/32 dev vmbr0`).
- `table ip nat / prerouting` — reguły z `ip daddr <MEDIA_IP>` **PRZED** ogólnymi `tcp dport 80/443 dnat to 10.10.0.30`:
  `ip daddr <MEDIA_IP> tcp dport { 80, 443, 7881 } dnat to 10.10.0.60`, `ip daddr <MEDIA_IP> udp dport { 3478, 7882 } dnat to 10.10.0.60`.
  Ogólne reguły appki zawęzić do `ip daddr <MAIN_IP>` (żeby MEDIA_IP:443 nigdy nie trafiło do Caddy appki).
- `postrouting`: `ip saddr 10.10.0.60 oif vmbr0 snat to <MEDIA_IP>` **przed** `masquerade` (ruch LXC 202 zawsze z MEDIA_IP).
- `forward`: `iif vmbr0 oif vmbr1 ip daddr 10.10.0.60 tcp dport { 80, 443, 7881 } accept` i `udp dport { 3478, 7882 } accept`.

## 5. Caddy prod (VM 102) — nowy vhost

`rtc.barvea.com` (za CF, trusted_proxies jak app): `reverse_proxy 10.10.0.60:7880` bez read/write timeoutów (WebSocket długotrwały, jak `/_collab`), `header_up X-Real-IP {client_ip}`, zdjęte X-Client-Cert-*. Cloudflare: rekord `rtc` A → MAIN_IP **proxied**, `turn` A → MEDIA_IP **DNS-only**. APP: CSP `connect-src` += `wss://rtc.barvea.com` + `https://rtc.barvea.com` (APP 16.12: z LIVEKIT_URL w runtime). Vhost przepuszcza CAŁY ruch do 7880 — także zwykłe HTTPS `GET /rtc/validate` (livekit-client sprawdza je po błędzie), nie tylko upgrade WS. Webhook (`Content-Type: application/webhook+json`) idzie catch-allem app.barvea.internal — Caddy nie filtruje typu ani nie limituje body; podpis weryfikuje appka (WebhookReceiver na surowym body).

## 6. Env aplikacji (VM 102 `.env.production`)

`LIVEKIT_URL=wss://rtc.barvea.com`, `LIVEKIT_API_URL=http://10.10.0.60:7880`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, `LIVEKIT_WEBHOOK_KEY` (= API key). Bez nich appka chowa przyciski rozmów — deploy kodu przed serwerem bezpieczny.

## 7. Kroki Miko (kolejność)

1. Hetzner Robot → serwer → IPs → zamów dodatkowy pojedynczy IPv4 (uzasadnienie: serwer mediów WebRTC/VoIP). Podaj MEDIA_IP w czacie infry (to adres publiczny, nie sekret).
2. Cloudflare DNS: `turn` A → MEDIA_IP (szara chmurka); `rtc` A → MAIN_IP (pomarańczowa).
3. Komendy infry (jedna linia każda, dostarczone po kroku 1): LXC 202 → LiveKit + Caddy-cert → nft hosta → vhost Caddy prod → env appki + recreate.
4. Test: strona testu połączenia w komunikatorze (WSS, UDP, TURN) + rozmowa z dwóch sieci (biuro + LTE).

## 8. Później
- Backup: `/etc/livekit` (klucze) do restic hosta/LXC. Monitoring: Prometheus LiveKit (6789, LAN).
- Dedyk: ten sam układ w instalatorze (LXC rtc; MEDIA_IP = publiczny adres klienta albo LAN-only bez TURN).
- Rozmiar: SFU nie transkoduje — 50 uczestników ≈ 1–2 vCPU / 1 GB; łącze serwera 1 Gbit/s bez limitu transferu.

## 9. Bezpieczeństwo tokenów (uzgodnione z APP 16.12)
- Token dołączenia w URL (`/rtc?access_token=`) — log Caddy rtc go usuwa (`format filter … delete access_token`, infra bb069e9).
- APP: TTL tokenu 10 min, grant `roomJoin` + jeden `room` (canPublish/canSubscribe/canPublishData, ekran wg uprawnień), BEZ roomAdmin/roomCreate/roomList; moderacja tylko przez serwer appki (RoomServiceClient na 10.10.0.60:7880).
- Etap A (bez MEDIA_IP): `rtc/setup-livekit.sh` — LXC 202, livekit-server 1.13.11 (sha256 z checksums.txt), klucze generowane w LXC (`/etc/livekit/keys.env`, `/root/livekit-app-env` 600), TURN wyłączony do etapu B.
