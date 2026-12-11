# Cloudflare — rzeczy, które NIE żyją na naszym Proxmoxie

Strefa `barvea.com` jest na Cloudflare (NS `kaiser`/`sloan.ns.cloudflare.com`);
`app.barvea.com`, `barvea.com`, `www` — wszystkie przez proxy (pomarańczowa chmurka).
`barvea.com`/`www` → zewnętrzny CMS biura (cutover 2026-07-28); `app.barvea.com` → nasz Caddy.

## plugin-proxy-worker.js — majowe instalacje pluginu Revit (2026-10-23)

Problem i kontrakt: `app/docs/INFRA_REQUEST_PLUGIN_PROXY_2026-10.md`. Stan przed:
`barvea.com/api/v1/plugin/me` → **308** na app.barvea.com (reguła redirect w CF),
`barvea.com/api/health` → 404 z CMS. Redirect nie wystarcza (.NET gubi Authorization,
multipart nie do powtórzenia) → Worker przepuszcza żądania 1:1 na origin appki.

### Wdrożenie (dashboard Cloudflare, ~10 min)
1. **Rules → Redirect Rules** (strefa barvea.com): regułę, która robi 308 z `/api/*`,
   ograniczyć tak, żeby NIE łapała `/api/v1/plugin/*` ani `/api/health`
   (np. warunek `not starts_with(http.request.uri.path, "/api/v1/plugin/")`),
   albo skasować, jeśli dotyczyła tylko tych ścieżek. Redirecty wykonują się
   PRZED Workerami.
2. **Workers & Pages → Create → Worker** „barvea-plugin-proxy" → wklej
   `plugin-proxy-worker.js` → Deploy.
3. Worker → **Settings → Domains & Routes → Add route**, zone `barvea.com`:
   - `barvea.com/api/v1/plugin/*`
   - `barvea.com/api/health`
4. Caddy/appka: **bez zmian**. Origin widzi `Host: app.barvea.com` + nagłówek
   `X-Barvea-Legacy-Host: barvea.com` (diagnostyka).

### Akceptacja (z PC)
```powershell
curl.exe -s -D - -o NUL https://barvea.com/api/health            # 200, JSON healthy, BEZ Location
curl.exe -s -D - -o NUL https://barvea.com/api/v1/plugin/me       # 401 (bez tokenu) — nie 308
# z ważnym tokenem pluginu: identyczny JSON jak z app.barvea.com; parowanie
# initiate → zatwierdzenie → status; multipart POST cde/upload → 201.
```
Kontrola IP (żeby rate-limit nie zlał legacy w jeden adres): w logu Caddy/appki
dla żądania przez barvea.com `X-Real-IP` ma być IP klienta, nie IP Cloudflare.
Worker celowo NIE dokłada własnego nagłówka z IP — byłby spoofowalny wprost na
app.barvea.com. Jeśli `X-Real-IP` wyjdzie błędny, naprawa jest w Caddy
(trusted_proxies = zakresy Cloudflare), nie w Workerze.
Worker zdejmuje `Cookie` (w górę) oraz `Set-Cookie` i `Strict-Transport-Security`
(w dół) — plugin to Bearer, a polityki domeny appki nie mają dotyczyć CMS-u.

### Stan wdrożenia
**2026-10-24 WDROŻONE** (Worker `barvea-plugin-proxy`, konto mikolajrozek, plan Free):
obie trasy aktywne, `workers.dev` WYŁĄCZONY (byłoby drugie publiczne wejście do appki).
Test: `barvea.com/api/health` → 200 bez Location; `plugin/me` → 401 (nie 308).
W CF nie było żadnej Redirect Rule — 308 pochodził z hostingu CMS (.htaccess),
Worker na edge'u go omija. Kontrola IP klienta: Caddy nie ma access-logu →
sprawdzić w appce (Ustawienia → Urządzenia: IP przy parowaniu przez barvea.com
ma być IP użytkownika, nie Cloudflare).
DNS na marginesie (NIE ruszane): `barvea.com` A → 109.95.157.167 (CMS), ale
**AAAA → 2a01:4f8:2240:13d5::2 (nasz Hetzner)** — dwa originy dla jednej nazwy;
`www` A → nasz host (Caddy robi 301 na apex). Do uporządkowania z właścicielem CMS.

### Limity i wycofanie
- Body przez proxy CF = limit planu strefy (Free/Pro ~100 MB na żądanie) —
  dotyczy app.barvea.com identycznie; Worker nic nie pogarsza. Free: 100k req/dzień.
- Wycofanie w dwóch krokach (ustalone z APP i pluginem 2026-11-19):
  1. Plugin 1.0.0 (twarda bramka 426 w kliencie) wydany + `PLUGIN_MIN_VERSION=1.0.0`
     w `.env.production` + recreate app → appka zwraca 426 starym buildom.
  2. Kod Workera podmienić na `plugin-proxy-worker-426.js` (te same trasy): 426 JSON
     `PLUGIN_UPDATE_REQUIRED` z `details.{minPluginVersion, currentVersion:null, updateUrl,
     hostApp}` + `Cache-Control: no-store` (ciało = kontrakt bramki APP; plugin czyta
     `details`). Po 2–4 tyg. bez ruchu (metryki Workera) skasować trasy i Workera.
- AAAA `barvea.com` → nasz host usunięty z CF 2026-11-19 (Miko); apex = tylko CMS.

## WAF custom rules (stan 2026-12-11, plan Free 2/5)
1. `mcp-oauth-skip` (Skip: Super Bot Fight Mode, Browser Integrity Check, Security Level; rate limiting NIE) — host app.barvea.com, ścieżki /api/mcp, /api/oauth/*, /.well-known/oauth-*, /.well-known/openid-configuration (asystenci AI / MCP, 26.11). Do tego Cache Rule `mcp-oauth-bypass` (Bypass) na tym samym wyrażeniu. Bot Fight Mode WYŁĄCZONY, Email Address Obfuscation WYŁĄCZONE (wstrzykiwało skrypt łamiący CSP).
2. `scanner-block` (Block) — skanery, nigdy legalny ruch tej appki (Next.js, nie WordPress/PHP). Wyrażenie:
```
(http.host in {"app.barvea.com" "admin.barvea.com"}) and not starts_with(http.request.uri.path, "/api/") and not starts_with(http.request.uri.path, "/dl/") and (ends_with(lower(http.request.uri.path), ".php") or starts_with(lower(http.request.uri.path), "/.env") or starts_with(lower(http.request.uri.path), "/.git") or starts_with(lower(http.request.uri.path), "/.aws") or starts_with(lower(http.request.uri.path), "/.ds_store") or lower(http.request.uri.path) contains "/wp-" or lower(http.request.uri.path) contains "wordpress" or lower(http.request.uri.path) contains "phpmyadmin" or starts_with(lower(http.request.uri.path), "/cgi-bin") or ends_with(lower(http.request.uri.path), ".sql") or ends_with(lower(http.request.uri.path), ".sql.zip") or ends_with(lower(http.request.uri.path), "/backup.zip") or starts_with(lower(http.request.uri.path), "/actuator") or http.request.uri.path eq "/server-status")
```
   /api/ i /dl/ wyłączone (pliki CDE mogą mieć .php/.sql w nazwie); barvea.com (CMS) poza regułą. GOTCHA: `contains` to OPERATOR (`pole contains "x"`), nie funkcja. Decyzja Miko 11.12: tylko wykrywanie + blokada, żadnego „kontrataku” (nielegalne, ryzyko trafienia w AI klientów MCP).
