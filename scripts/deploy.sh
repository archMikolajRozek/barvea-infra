#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════
# BARVEA — update workflow on barvea-app VM
# ═══════════════════════════════════════════════════════════════
# Run after each release (git tag or main branch update).
#
# Steps:
#   1. Pull latest code
#   2. Rebuild image
#   3. Run new migrations
#   4. Recreate app container with zero downtime via rolling update
#   5. Verify health

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(dirname "$SCRIPT_DIR")"
cd "$INFRA_DIR"

APP_DIR="$INFRA_DIR/app"

if [[ ! -f .env.production ]]; then
  echo "ERROR: .env.production missing"
  exit 1
fi

set -a
# shellcheck disable=SC1091
source .env.production
set +a

# ─── Pre-flight: required env vars ───
# Fail-early before any irreversible step (backup / git pull / migrate).
REQUIRED_ENV=(DATABASE_URL APP_REPO_BRANCH)
MISSING=()
for var in "${REQUIRED_ENV[@]}"; do
  if [[ -z "${!var:-}" ]]; then
    MISSING+=("$var")
  fi
done
# NextAuth v5 reads AUTH_SECRET; v4 used NEXTAUTH_SECRET. Accept either.
if [[ -z "${AUTH_SECRET:-}" && -z "${NEXTAUTH_SECRET:-}" ]]; then
  MISSING+=("AUTH_SECRET (or NEXTAUTH_SECRET legacy)")
fi
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "ERROR: missing required env vars in .env.production: ${MISSING[*]}"
  exit 1
fi

# ─── Pre-deploy backup ───
# ─── 0. Repo infry aktualne? (2026-12-03: deploy z nieściągniętym repo infry pominął
#        BUILD_COMMIT z compose — deploy.sh ściąga tylko repo APP). Nie robimy tu `git pull`
#        — ten skrypt jest w tym repo i bash czyta go w trakcie wykonywania. ALLOW_STALE_INFRA=1 = pomiń.
if git -C "$INFRA_DIR" fetch -q origin 2>/dev/null; then
  INFRA_BEHIND=$(git -C "$INFRA_DIR" rev-list --count HEAD..@{u} 2>/dev/null || echo 0)
  if [[ "${INFRA_BEHIND:-0}" -gt 0 && "${ALLOW_STALE_INFRA:-0}" != 1 ]]; then
    echo "ERROR: repo infry ($INFRA_DIR) jest $INFRA_BEHIND commit(ów) za origin."
    echo "       Najpierw: cd $INFRA_DIR && git pull --ff-only   — potem uruchom deploy jeszcze raz."
    echo "       (świadomie bez tego: ALLOW_STALE_INFRA=1 $0)"
    exit 1
  fi
else
  echo "WARN: nie mogę sprawdzić repo infry (git fetch origin nieudany) — kontynuuję."
fi

echo ">>> Creating pre-deploy backup..."
BACKUP_DIR="$INFRA_DIR/backups/$(date +%Y%m%d_%H%M%S)_pre_deploy"
mkdir -p "$BACKUP_DIR"

# pg_dump rejects Prisma-style query params (?schema=public&connection_limit=...).
# Strip everything from the first `?` onwards before passing to pg_dump.
PGURL="$(printf '%s' "$DATABASE_URL" | cut -d'?' -f1)"

BACKUP_FILE="$BACKUP_DIR/pre_deploy.pgcustom"
if ! docker run --rm --network host postgres:18-alpine \
    pg_dump "$PGURL" --format=custom --no-owner > "$BACKUP_FILE"; then
  echo "ERROR: pg_dump failed. Aborting before code/migration changes."
  rm -f "$BACKUP_FILE"
  exit 1
fi
if [[ ! -s "$BACKUP_FILE" ]]; then
  echo "ERROR: backup file is empty ($BACKUP_FILE). Aborting."
  rm -f "$BACKUP_FILE"
  exit 1
fi
echo "Backup: $BACKUP_FILE ($(stat -c%s "$BACKUP_FILE" 2>/dev/null || stat -f%z "$BACKUP_FILE") bytes)"
# Retencja dumpow pre-deploy: zostaw 30 najnowszych (2026-11-19: 378 szt. po
# pol roku — male, ale rosna bez konca). Nocne backup.sh ma wlasna retencje.
ls -1dt "$INFRA_DIR"/backups/*_pre_deploy 2>/dev/null | tail -n +31 | xargs -r rm -rf

# ─── 1. Pull latest ───
echo ">>> Pulling latest from $APP_REPO_BRANCH..."
git -C "$APP_DIR" fetch origin
PREVIOUS_SHA=$(git -C "$APP_DIR" rev-parse HEAD)
git -C "$APP_DIR" checkout "$APP_REPO_BRANCH"
git -C "$APP_DIR" pull --ff-only origin "$APP_REPO_BRANCH"
NEW_SHA=$(git -C "$APP_DIR" rev-parse HEAD)

# Skip-check przeciw PLIKOWI STANU, nie przeciw HEAD sprzed pulla.
# Stan zapisujemy dopiero PO udanym smoke tescie, wiec przerwany deploy
# (np. build padl na sieci do Docker Huba) NIE zostawia "No new commits" —
# ponowne odpalenie deploy.sh po prostu dokancza robote. Wczesniejsza wersja
# porownywala HEAD pre/post-pull: po wywalce pull byl juz zrobiony i skrypt
# przy retry klamal, ze nie ma nic do zrobienia (2026-09-02).
STATE_FILE="$INFRA_DIR/.last-deployed-sha"
LAST_DEPLOYED=$(cat "$STATE_FILE" 2>/dev/null || echo "none")
echo "Last deployed: $LAST_DEPLOYED"
echo "New:           $NEW_SHA"

if [[ "$LAST_DEPLOYED" == "$NEW_SHA" ]]; then
  echo "No changes since last successful deploy. Nothing to do."
  exit 0
fi

# ─── 2. Build new images ───
echo ">>> Building app image..."
BARVEA_BUILD_COMMIT="$NEW_SHA" docker compose --env-file .env.production build app   # commit → build-info.json (ARG BUILD_COMMIT w Dockerfile APP)

# Konwertery: build NIE-fatalny. To uslugi poboczne — chwilowo niedostepny
# Docker Hub (TLS timeout na metadanych ubuntu:24.04, 2026-09-02) nie moze
# blokowac deployu aplikacji. Przy faili: stare kontenery jada dalej,
# wypisujemy ostrzezenie i pomijamy recreate tej uslugi.
# Recreate tylko przy ZMIANIE obrazu — bez zmian nie ma po co ubijac
# kontenera (zimny start dwg-converter generowal falszywe alerty health).
img_id() { docker image inspect "$1" --format '{{.Id}}' 2>/dev/null || echo "none"; }

CONVERTER_RECREATE=()
CONVERTER_FAILED=()
for svc in dwg-converter office-converter point-cloud-preview ifc-clash ifc-extractor; do
  # point-cloud-preview: scratch NA DUZYM DYSKU musi istniec i nie moze byc
  # root-owned ZANIM kontener wstanie. Docker sam tworzy brakujacy katalog
  # bind-mountu jako root:755, a wtedy CPython PO CICHU pomija niezapisywalny
  # TMPDIR i wraca do /tmp w overlayu na dysku root — czyli dokladnie awaria,
  # przed ktora TMPDIR mial chronic, tylko bezobjawowo. Lepiej glosno pominac.
  # ifc-clash (kolizje, K1 2026-11): ten sam wzorzec — stan zadan + kopie IFC na scratch.
  SCRATCH=""
  case "$svc" in
    point-cloud-preview) SCRATCH=/srv/upload-tmp/pcp-scratch ;;
    ifc-clash)           SCRATCH=/srv/upload-tmp/clash-scratch ;;
    ifc-extractor)       SCRATCH=/srv/upload-tmp/ifc-extractor-scratch ;;
  esac
  if [[ -n "$SCRATCH" ]]; then
    if [[ ! -d "$SCRATCH" || "$(stat -c %u "$SCRATCH")" == "0" ]]; then
      echo "WARN: $SCRATCH brak lub root-owned — pomijam $svc."
      echo "      Napraw (uid sprawdz: docker compose run --rm --no-deps $svc id -u):"
      echo "        sudo mkdir -p $SCRATCH && sudo chown <uid> $SCRATCH"
      CONVERTER_FAILED+=("$svc")
      continue
    fi
  fi
  BEFORE_ID=$(img_id "barvea-$svc:latest")
  echo ">>> Building $svc image..."
  if docker compose --env-file .env.production build "$svc"; then
    AFTER_ID=$(img_id "barvea-$svc:latest")
    if [[ "$AFTER_ID" != "$BEFORE_ID" ]]; then
      CONVERTER_RECREATE+=("$svc")
      echo "$svc: image changed"
    else
      echo "$svc: image unchanged (recreate only if compose config changed)"
    fi
  else
    CONVERTER_FAILED+=("$svc")
    echo "WARN: $svc build FAILED — old container keeps running; retry deploy later"
  fi
done

# collab (wspoledycja): build nie-fatalny jak konwertery. Kontekst = caly ./app
# (obraz kompiluje lib/collab/contracts.ts), filtrowany biala lista z
# collab-server/Dockerfile.dockerignore.
COLLAB_FAILED=0
echo ">>> Building collab image..."
if ! docker compose --env-file .env.production build collab; then
  COLLAB_FAILED=1
  echo "WARN: collab build FAILED — old container keeps running; retry deploy later"
fi

# ─── 3. Run migrations ───
# Prisma CLI is installed at /opt/prisma-cli inside the runtime image (see
# the app Dockerfile) and symlinked to /usr/local/bin/prisma. Calling the
# binary directly avoids npx's "fall through to npm registry" path that
# could otherwise pull Prisma 7 and crash on the v6 schema.
echo ">>> Running prisma migrate deploy..."
# --no-deps OBOWIAZKOWE: bez niego compose run startuje depends_on appki,
# a gdy obraz ktoregos sidecara nie istnieje (np. build padl wyzej,
# nie-fatalnie), compose probuje go zbudowac i set -e ubija caly deploy
# na kroku migracji. Migracja potrzebuje tylko DATABASE_URL.
docker compose --env-file .env.production run --rm --no-deps app prisma migrate deploy

# ─── 4. Recreate containers ───
# Konwertery: zwykle `up -d` (BEZ --force-recreate). Compose sam porównuje
# obraz I konfigurację z działającym kontenerem: zmiana obrazu albo sekcji
# w docker-compose.yml (user/read_only/mem_limit/sieci...) = recreate,
# brak zmian = kontener nietknięty (bez zimnego startu). Wcześniejsze
# porównanie ID obrazu gubiło zmiany samej konfiguracji (hardening 09.2026).
# Pomijamy tylko te, których build padł (stary kontener jedzie dalej).
for svc in dwg-converter office-converter point-cloud-preview ifc-clash ifc-extractor; do
  if printf '%s
' "${CONVERTER_FAILED[@]}" | grep -qx "$svc"; then
    echo ">>> $svc: build failed earlier — leaving running container as is"
    continue
  fi
  echo ">>> up $svc (compose recreates only if image/config changed)..."
  docker compose --env-file .env.production up -d --no-deps "$svc"
done
# Silnik kolizji v2 (APP 2026-12-03): rdzeń Rust jako wheel w obrazie ifc-clash; gdy build Rusta padnie,
# obraz i tak wstaje BEZ rdzenia (przebiegi v1) — tu to wychodzi na jaw zamiast w logu builda.
if ! printf '%s
' "${CONVERTER_FAILED[@]}" | grep -qx ifc-clash; then
  CLASH_HEALTH=""
  for i in $(seq 1 12); do
    CLASH_HEALTH=$(docker compose --env-file .env.production exec -T ifc-clash /usr/bin/curl -fsS http://127.0.0.1:8080/health 2>/dev/null || true)
    [[ -n "$CLASH_HEALTH" ]] && break; sleep 5
  done
  if [[ -z "$CLASH_HEALTH" ]]; then
    echo "WARN: ifc-clash /health nie odpowiada po 60 s — sprawdź: docker compose logs --tail 50 ifc-clash"
  elif printf '%s' "$CLASH_HEALTH" | grep -q '"native": *"[0-9]'; then
    echo "ifc-clash: rdzeń v2 OK ($(printf '%s' "$CLASH_HEALTH" | grep -o '"native": *"[^"]*"'))"
  else
    echo "WARN: ifc-clash BEZ rdzenia v2 (native=null) — build Rusta padł, przebiegi v1. Log: docker compose build ifc-clash 2>&1 | grep -i -A5 'rdzeń silnika v2'"
  fi
fi
# collab PRZED app i NIGDY razem: SIGTERM collab zapisuje dokumenty (<=20 s)
# przez jeszcze dzialajaca, stara appke; czego nie zdazy, zrzuca do spoolu.
# Bez --force-recreate: compose odtwarza tylko przy zmianie obrazu/konfiguracji
# (kazde odtworzenie = krotkie zerwanie sesji wspoledycji; klienci wznawiaja sami).
if [[ $COLLAB_FAILED -eq 0 ]]; then
  echo ">>> up collab (recreate only if image/config changed; SIGTERM flush <=20 s)..."
  docker compose --env-file .env.production up -d --no-deps collab
  for i in {1..18}; do
    if docker compose ps collab | grep -q "(healthy)"; then echo "collab: healthy"; break; fi
    sleep 5
    if [[ $i -eq 18 ]]; then
      echo "WARN: collab not healthy after 90 s — app recreate continues (app works without collab)"
      docker compose logs --tail 30 collab
    fi
  done
fi
echo ">>> Recreating app container..."
docker compose --env-file .env.production up -d --no-deps --force-recreate app

# ─── 5. Wait for health ───
echo ">>> Waiting for healthcheck (up to 2 min)..."
for i in {1..24}; do
  if docker compose ps app | grep -q "healthy"; then
    echo "App: healthy"
    break
  fi
  sleep 5
  if [[ $i -eq 24 ]]; then
    echo "FAIL: app did not become healthy. Recent logs:"
    docker compose logs --tail 50 app
    echo ""
    echo "ROLLBACK suggested:"
    echo "  git -C $APP_DIR reset --hard $PREVIOUS_SHA"
    echo "  docker compose --env-file .env.production build app"
    echo "  docker compose --env-file .env.production up -d --no-deps app"
    echo "  # If migration broke DB:"
    echo "  docker run --rm --network host postgres:18-alpine pg_restore -d \"\$DATABASE_URL\" --clean --if-exists $BACKUP_DIR/pre_deploy.pgcustom"
    exit 1
  fi
done

# ─── 6. Smoke test ───
# ─── Caddyfile w kontenerze = Caddyfile w repo? (2026-12-16) ───
# ./Caddyfile jest bind-mountem POJEDYNCZEGO pliku: `git pull` podmienia plik (nowy inode), a kontener
# dalej widzi stary — `caddy reload` wczytuje wtedy starą wersję i mówi „Valid configuration”.
# Przy różnicy: odtworzenie kontenera caddy (kilka sekund przerwy; WebSockety wznawiają się same).
CADDY_IN=$(docker exec barvea-caddy sha256sum /etc/caddy/Caddyfile 2>/dev/null | cut -d' ' -f1 || true)
CADDY_REPO=$(sha256sum "$INFRA_DIR/Caddyfile" | cut -d' ' -f1)
if [[ -n "$CADDY_IN" && "$CADDY_IN" != "$CADDY_REPO" ]]; then
  echo ">>> Caddyfile w kontenerze ≠ repo — walidacja nowego i odtworzenie caddy..."
  # walidacja W działającym kontenerze (te same certy /etc/ssl/barvea, ta sama wersja caddy)
  if docker cp "$INFRA_DIR/Caddyfile" barvea-caddy:/tmp/Caddyfile.new >/dev/null 2>&1 && docker exec barvea-caddy caddy validate --config /tmp/Caddyfile.new >/dev/null 2>&1; then
    docker compose --env-file .env.production up -d --force-recreate --no-deps caddy
    sleep 5
    echo "caddy: odtworzony z aktualnym Caddyfile"
  else
    echo "WARN: nowy Caddyfile NIE przechodzi walidacji — caddy zostaje na starej wersji. Sprawdź: docker cp Caddyfile barvea-caddy:/tmp/Caddyfile.new && docker exec barvea-caddy caddy validate --config /tmp/Caddyfile.new"
  fi
else
  echo "caddy: Caddyfile aktualny"
fi

echo ">>> Smoke test..."
sleep 3
# app.barvea.com od cutover 2026-07-28 (barvea.com = CMS biura, zwraca 301)
HTTP_CODE=$(curl -sk -o /dev/null -w "%{http_code}" https://app.barvea.com/api/health)
if [[ "$HTTP_CODE" != "200" ]]; then
  echo "FAIL: /api/health returned $HTTP_CODE"
  exit 1
fi
echo "OK: /api/health returned 200"

# Stan zapisywany DOPIERO tutaj — po healthchecku i smoke tescie, i TYLKO
# gdy komplet buildow przeszedl. Kazde wczesniejsze wyjscie oraz fail
# konwertera zostawia stary SHA w pliku, wiec ponowny deploy.sh widzi
# roznice i dokancza (build appki wtedy leci z cache w sekundy).
if [[ ${#CONVERTER_FAILED[@]} -eq 0 && $COLLAB_FAILED -eq 0 ]]; then
  echo "$NEW_SHA" > "$STATE_FILE"
fi

echo ""
echo "═══════════════════════════════════════════════════════════════"
echo "Deploy complete: $PREVIOUS_SHA → $NEW_SHA"
echo "Backup retained: $BACKUP_DIR"
if [[ $COLLAB_FAILED -eq 1 ]]; then CONVERTER_FAILED+=("collab"); fi
if [[ ${#CONVERTER_FAILED[@]} -gt 0 ]]; then
  echo "⚠️  UWAGA: build padl dla: ${CONVERTER_FAILED[*]} — stare kontenery"
  echo "   dzialaja dalej. Odpal deploy.sh ponownie, gdy Docker Hub wroci"
  echo "   (stan NIE zostal oznaczony jako pelny — retry przebuduje)."
fi
echo "═══════════════════════════════════════════════════════════════"
