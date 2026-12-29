#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue — Installationsskript (nativ, Default)
#
# Idempotent: ein zweiter Lauf zerstört nichts und erzeugt keinen neuen
# Master-Token. Getestet mit tests/selftest.sh (ohne Root).
#
# Aufruf:
#   sudo ./install.sh --config /etc/mtg-catalogue/config.env
#   sudo ./install.sh --config ... --skip-web-build
#   sudo ./install.sh --config ... --force-units
#
# Optionen:
#   --config <datei>   Config-Datei (Default: config.env im Repo, sonst /etc/mtg-catalogue/config.env)
#   --method <m>       native (Default) | docker  — docker startet docker/compose.sh
#   --skip-packages    Systempakete nicht installieren
#   --skip-web-build   Web-UI nicht bauen
#   --skip-import      Katalog-Import nicht ausführen
#   --skip-health      Health-Check nicht ausführen
#   --force-units      Units/Env-Dateien neu schreiben (Secrets bleiben!)
#   --owner-slug <s>   Owner/Tenant des ersten Owners (Default: default,
#                      bzw. MTG_OWNER_SLUG; ^[a-z0-9][a-z0-9_-]{1,31}$)
#   --owner-display-name <n>  Anzeigename des Owners (Default: Default,
#                      bzw. MTG_OWNER_DISPLAY_NAME)
#   --sandbox <dir>    Testmodus: alle Pfade unter <dir>, keine Root-Rechte,
#                      keine Pakete/Postgres/systemd. Für den Selbsttest.
#
# Owner (Tenant): ohne Flag/Env und ohne Terminal wird 'default'/'Default'
# benutzt; mit Terminal fragt das Skript interaktiv. Beide Werte landen vor
# der Migration in app.env — die Migration legt den ersten Owner daraus an.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

CONFIG_FILE=""
METHOD="native"
SKIP_PACKAGES=0
SKIP_WEB=0
SKIP_IMPORT=0
SKIP_HEALTH=0
FORCE_UNITS=0
SANDBOX=""
OWNER_SLUG_FLAG=""
OWNER_DISPLAY_FLAG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="${2:-}"; shift 2 ;;
    --method) METHOD="${2:-}"; shift 2 ;;
    --skip-packages) SKIP_PACKAGES=1; shift ;;
    --skip-web-build) SKIP_WEB=1; shift ;;
    --skip-import) SKIP_IMPORT=1; shift ;;
    --skip-health) SKIP_HEALTH=1; shift ;;
    --force-units) FORCE_UNITS=1; shift ;;
    --owner-slug) OWNER_SLUG_FLAG="${2:-}"; shift 2 ;;
    --owner-display-name) OWNER_DISPLAY_FLAG="${2:-}"; shift 2 ;;
    --sandbox) SANDBOX="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) die "Unbekannte Option: $1" ;;
  esac
done

# Owner aus der Umgebung merken: load_config() würde die (leeren) Werte aus
# config.env darüber schreiben. Reihenfolge: Flag > Env > Config > app.env.
OWNER_SLUG_ENV="${MTG_OWNER_SLUG:-}"
OWNER_DISPLAY_ENV="${MTG_OWNER_DISPLAY_NAME:-}"

# ------------------------------------------------------------------ Sandbox
if [ -n "$SANDBOX" ]; then
  export MTG_SANDBOX=1
  export MTG_SANDBOX_ROOT="$SANDBOX"
  MTG_INSTALL_ROOT="$SANDBOX/opt/mtg-catalogue"
  MTG_ETC_DIR="$SANDBOX/etc/mtg-catalogue"
  MTG_LOG_DIR="$SANDBOX/var/log/mtg-catalogue"
  MTG_BACKUP_DIR="$SANDBOX/var/backups/mtg-catalogue"
  MTG_STATE_DIR="$SANDBOX/var/lib/mtg-catalogue"
  MTG_SRC_DIR="$MTG_INSTALL_ROOT/app/src"
  MTG_CLIENT_DIR="$MTG_INSTALL_ROOT/app/client"
  MTG_VENV_DIR="$MTG_INSTALL_ROOT/venv"
  MTG_REPO_DIR="$MTG_INSTALL_ROOT/repo"
  MTG_MASTER_TOKEN_FILE="$MTG_ETC_DIR/master.token"
  SKIP_PACKAGES=1
  SKIP_HEALTH=1
  export DRY_RUN=1
  SKIP_IMPORT=1
  SKIP_WEB="${SKIP_WEB:-0}"
  export MTG_INSTALL_ROOT MTG_ETC_DIR MTG_LOG_DIR MTG_BACKUP_DIR MTG_STATE_DIR \
         MTG_SRC_DIR MTG_CLIENT_DIR MTG_VENV_DIR MTG_REPO_DIR MTG_MASTER_TOKEN_FILE \
         MTG_SANDBOX_ROOT
  log "SANDBOX-Modus: alle Pfade unter $SANDBOX (keine Systemänderungen)"
fi

# ------------------------------------------------------------------ Config
if [ -z "$CONFIG_FILE" ]; then
  if [ -f "$SCRIPT_DIR/config.env" ]; then
    CONFIG_FILE="$SCRIPT_DIR/config.env"
  elif [ -f "$MTG_ETC_DIR/config.env" ]; then
    CONFIG_FILE="$MTG_ETC_DIR/config.env"
  else
    CONFIG_FILE="$SCRIPT_DIR/config.env.example"
  fi
fi
[ -f "$CONFIG_FILE" ] || die "Config-Datei nicht gefunden: $CONFIG_FILE"
load_config "$CONFIG_FILE"

# Der Sandbox-Modus überschreibt die Pfade aus der Config wieder (Config
# nennt absolute Pfade, im Sandbox-Lauf sollen sie unter dem Sandbox-Root liegen).
if [ -n "$SANDBOX" ]; then
  MTG_INSTALL_ROOT="$SANDBOX/opt/mtg-catalogue"
  MTG_ETC_DIR="$SANDBOX/etc/mtg-catalogue"
  MTG_LOG_DIR="$SANDBOX/var/log/mtg-catalogue"
  MTG_BACKUP_DIR="$SANDBOX/var/backups/mtg-catalogue"
  MTG_STATE_DIR="$SANDBOX/var/lib/mtg-catalogue"
  MTG_SRC_DIR="$MTG_INSTALL_ROOT/app/src"
  MTG_CLIENT_DIR="$MTG_INSTALL_ROOT/app/client"
  MTG_VENV_DIR="$MTG_INSTALL_ROOT/venv"
  MTG_REPO_DIR="$MTG_INSTALL_ROOT/repo"
  MTG_MASTER_TOKEN_FILE="$MTG_ETC_DIR/master.token"
fi

# ------------------------------------------------------------------ Defaults
: "${MTG_ENVIRONMENT:=prod}"
: "${MTG_CATALOGUE_PORT:=3002}"
: "${MTG_SYNC_PORT:=3003}"
: "${MTG_BIND_ADDRESS:=127.0.0.1}"
: "${MTG_TRUSTED_PROXY_IPS:=127.0.0.1}"
: "${MTG_DB_HOST:=127.0.0.1}"
: "${MTG_DB_PORT:=5432}"
: "${MTG_DB_NAME:=mtg_catalogue}"
: "${MTG_DB_USER:=mtg}"
: "${MTG_DB_PASSWORD:=}"
: "${MTG_SYNC_USERNAME:=admin}"
: "${MTG_SYNC_PASSWORD:=}"
: "${MTG_SYNC_TOKEN_TTL_SECONDS:=3600}"
: "${MTG_REPO_URL:=https://github.com/p4nd4b33r/mtg-shelf.git}"
: "${MTG_REPO_REF:=main}"
: "${MTG_REPO_LOCAL_PATH:=}"
: "${MTG_SERVICE_USER:=root}"
: "${MTG_SERVICE_GROUP:=root}"
: "${MTG_CATALOGUE_WORKERS:=2}"
: "${MTG_LOG_LEVEL:=INFO}"
: "${MTG_HEALTH_PATH_CATALOGUE:=/api/health}"
: "${MTG_HEALTH_PATH_SYNC:=/api/sync/health}"
: "${MTG_HEALTH_TRIES:=30}"
: "${MTG_HEALTH_DELAY:=2}"
: "${MTG_RUN_CATALOG_IMPORT:=1}"
: "${MTG_SCRYFALL_BULK_SOURCE:=}"
: "${MTG_BUILD_WEB:=1}"
: "${MTG_COMPOSE_PROJECT:=mtg-catalogue}"
: "${MTG_COMPOSE_BIND:=127.0.0.1}"
: "${MTG_MASTER_TOKEN_FILE:=${MTG_ETC_DIR}/master.token}"

# ------------------------------------------------------------------ Root-Check
if [ "${MTG_SANDBOX:-0}" != "1" ] && [ "$(id -u)" != "0" ]; then
  die "Dieses Skript braucht Root (sudo). Für den Selbsttest: --sandbox <dir>"
fi

# ------------------------------------------------------------------ Owner
# Owner/Tenant: Flag gewinnt vor Env, dann Config, dann fragt das Skript
# (nur mit Terminal), dann gilt ein bereits gesetzter Wert aus app.env,
# sonst default/Default. Die Werte stehen damit VOR der Migration (Schritt 6)
# und vor dem ersten Dienststart in app.env.
if [ -n "$OWNER_SLUG_ENV" ]; then MTG_OWNER_SLUG="$OWNER_SLUG_ENV"; fi
if [ -n "$OWNER_DISPLAY_ENV" ]; then MTG_OWNER_DISPLAY_NAME="$OWNER_DISPLAY_ENV"; fi
if [ -n "$OWNER_SLUG_FLAG" ]; then MTG_OWNER_SLUG="$OWNER_SLUG_FLAG"; fi
if [ -n "$OWNER_DISPLAY_FLAG" ]; then MTG_OWNER_DISPLAY_NAME="$OWNER_DISPLAY_FLAG"; fi
prompt_owner "$MTG_ETC_DIR/app.env"
resolve_owner "$MTG_ETC_DIR/app.env"
log "Owner (Tenant): ${MTG_OWNER_SLUG} — Anzeigename: ${MTG_OWNER_DISPLAY_NAME}"

# ------------------------------------------------------------------ Verzeichnisse
log "Schritt 0: Verzeichnisse anlegen"
mkdir -p "$MTG_ETC_DIR" "$MTG_LOG_DIR" "$MTG_BACKUP_DIR" "$MTG_STATE_DIR" \
         "$MTG_SRC_DIR" "$MTG_CLIENT_DIR" "$MTG_REPO_DIR" "$MTG_INSTALL_ROOT/scripts"
chmod 0700 "$MTG_ETC_DIR"
ok "Verzeichnisse bereit"

# ------------------------------------------------------------------ Systempakete
if [ "$SKIP_PACKAGES" = "0" ]; then
  log "Schritt 1: Systempakete"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y --no-install-recommends \
    postgresql postgresql-client \
    python3 python3-venv python3-pip \
    git curl ca-certificates rsync \
    nodejs npm \
    >/dev/null
  ok "Systempakete installiert"
else
  log "Schritt 1: Systempakete übersprungen"
fi

# ------------------------------------------------------------------ Postgres
log "Schritt 2: PostgreSQL — Rolle und Datenbank"
DB_PASSWORD_FILE="$MTG_ETC_DIR/db.password"
if [ -z "$MTG_DB_PASSWORD" ] && [ -s "$DB_PASSWORD_FILE" ]; then
  MTG_DB_PASSWORD="$(cat "$DB_PASSWORD_FILE")"
  ok "DB-Passwort aus $DB_PASSWORD_FILE übernommen (idempotent)"
elif [ -z "$MTG_DB_PASSWORD" ]; then
  MTG_DB_PASSWORD="$(gen_secret 24)"
  write_file "$DB_PASSWORD_FILE" 0600 "$MTG_DB_PASSWORD"
  ok "DB-Passwort erzeugt und gespeichert: $DB_PASSWORD_FILE"
fi
DB_URL="postgresql+asyncpg://${MTG_DB_USER}:$(urlencode "$MTG_DB_PASSWORD")@${MTG_DB_HOST}:${MTG_DB_PORT}/${MTG_DB_NAME}"
ensure_postgres_role "$MTG_DB_USER" "$MTG_DB_NAME" "$MTG_DB_PASSWORD"

# ------------------------------------------------------------------ Quelle holen
log "Schritt 3: Quellcode (Repo $MTG_REPO_URL @ $MTG_REPO_REF)"
if [ -n "$MTG_REPO_LOCAL_PATH" ]; then
  [ -d "$MTG_REPO_LOCAL_PATH" ] || die "MTG_REPO_LOCAL_PATH existiert nicht: $MTG_REPO_LOCAL_PATH"
  mkdir -p "$MTG_REPO_DIR"
  ( cd "$MTG_REPO_LOCAL_PATH" && tar -cf - --exclude=.git --exclude=__pycache__ . ) \
    | ( cd "$MTG_REPO_DIR" && tar -xf - )
  ok "Quellcode aus lokalem Pfad kopiert: $MTG_REPO_LOCAL_PATH"
elif [ "${MTG_SANDBOX:-0}" = "1" ]; then
  # Im Sandbox-Modus gibt es evtl. kein Netz. Wenn ein lokaler Quellpfad
  # existiert, wird er benutzt; sonst legen wir eine Minimalstruktur an,
  # damit die nachfolgenden Schritte (Config/Units) trotzdem laufen.
  if [ -n "$MTG_REPO_LOCAL_PATH" ] && [ -d "$MTG_REPO_LOCAL_PATH/server/app" ]; then
    mkdir -p "$MTG_REPO_DIR"
    # Ohne .git: das Quell-Repo kann schreibgeschützt sein (cp -a auf .git
    # schlägt dann fehl) und der Sandbox-Lauf braucht kein Git-Metadaten.
    ( cd "$MTG_REPO_LOCAL_PATH" && tar -cf - --exclude=.git --exclude=__pycache__ . ) \
      | ( cd "$MTG_REPO_DIR" && tar -xf - )
    ok "[sandbox] Quellcode aus lokalem Pfad kopiert"
  else
    mkdir -p "$MTG_REPO_DIR/server/app/alembic/versions"
    printf '[alembic]\nscript_location = alembic\n' >"$MTG_REPO_DIR/server/app/alembic.ini"
    ok "[sandbox] Minimalstruktur angelegt (kein Netzwerk)"
  fi
else
  if [ ! -d "$MTG_REPO_DIR/.git" ]; then
    git clone --quiet "$MTG_REPO_URL" "$MTG_REPO_DIR"
    ok "Repo geklont: $MTG_REPO_URL"
  else
    ok "Repo existiert bereits: $MTG_REPO_DIR (idempotent)"
  fi
  git -C "$MTG_REPO_DIR" fetch --quiet --all --tags
  if git -C "$MTG_REPO_DIR" rev-parse -q --verify "refs/tags/$MTG_REPO_REF" >/dev/null 2>&1; then
    git -C "$MTG_REPO_DIR" checkout --quiet --detach "refs/tags/$MTG_REPO_REF"
  else
    git -C "$MTG_REPO_DIR" checkout --quiet "origin/$MTG_REPO_REF" 2>/dev/null \
      || git -C "$MTG_REPO_DIR" checkout --quiet "$MTG_REPO_REF"
  fi
  ok "Ausgecheckt: $MTG_REPO_REF ($(git -C "$MTG_REPO_DIR" rev-parse --short HEAD))"
fi
[ -d "$MTG_REPO_DIR/server/app" ] || die "server/app fehlt in $MTG_REPO_DIR — falsches Repo/Ref?"

# Server-Code nach MTG_SRC_DIR (idempotent: nur Unterschiede kopieren)
if have rsync; then
  rsync -a --delete --exclude='__pycache__' --exclude='*.pyc' \
    "$MTG_REPO_DIR/server/app/" "$MTG_SRC_DIR/"
else
  rm -rf "${MTG_SRC_DIR:?}/app"
  cp -a "$MTG_REPO_DIR/server/app" "$MTG_SRC_DIR/app"
  [ -d "$MTG_REPO_DIR/server/app/alembic" ] && rm -rf "$MTG_SRC_DIR/alembic" && cp -a "$MTG_REPO_DIR/server/app/alembic" "$MTG_SRC_DIR/alembic"
  [ -f "$MTG_REPO_DIR/server/app/alembic.ini" ] && cp -f "$MTG_REPO_DIR/server/app/alembic.ini" "$MTG_SRC_DIR/alembic.ini"
fi
ok "Server-Code synchronisiert: $MTG_SRC_DIR"

# ------------------------------------------------------------------ venv
log "Schritt 4: Python-venv und Abhängigkeiten"
if [ "${MTG_SANDBOX:-0}" = "1" ]; then
  ok "[sandbox] venv/pip übersprungen (kein Netzwerk, kein Root)"
else
  if [ ! -x "$MTG_VENV_DIR/bin/python" ]; then
    python3 -m venv "$MTG_VENV_DIR"
    ok "venv angelegt: $MTG_VENV_DIR"
  else
    ok "venv existiert bereits: $MTG_VENV_DIR (idempotent)"
  fi
  "$MTG_VENV_DIR/bin/pip" install --quiet --upgrade pip wheel
  "$MTG_VENV_DIR/bin/pip" install --quiet -e "$MTG_REPO_DIR/server"
  ok "Python-Abhängigkeiten installiert"
fi

# ------------------------------------------------------------------ Config + Secrets
log "Schritt 5: Konfiguration und Dienst-Environment"
INSTALL_CONFIG="$MTG_ETC_DIR/config.env"
if [ "$FORCE_UNITS" = "1" ] || [ ! -f "$INSTALL_CONFIG" ]; then
  write_file "$INSTALL_CONFIG" 0600 "$(cat "$CONFIG_FILE")"
  ok "Config installiert: $INSTALL_CONFIG (0600)"
else
  ok "Config existiert bereits: $INSTALL_CONFIG (unverändert)"
fi

# Sync-Passwort: nie ein Default. Wenn nicht gesetzt -> zufällig erzeugen.
SYNC_PASSWORD_FILE="$MTG_ETC_DIR/sync.password"
if [ -z "$MTG_SYNC_PASSWORD" ] && [ -s "$SYNC_PASSWORD_FILE" ]; then
  MTG_SYNC_PASSWORD="$(cat "$SYNC_PASSWORD_FILE")"
  ok "Sync-Passwort aus $SYNC_PASSWORD_FILE übernommen (idempotent)"
elif [ -z "$MTG_SYNC_PASSWORD" ]; then
  MTG_SYNC_PASSWORD="$(gen_secret 24)"
  write_file "$SYNC_PASSWORD_FILE" 0600 "$MTG_SYNC_PASSWORD"
  ok "Sync-Passwort erzeugt: $SYNC_PASSWORD_FILE"
fi
# JWT-Secret: ohne dieses fiele der Server auf den Dev-Fallback zurück.
JWT_SECRET_FILE="$MTG_ETC_DIR/jwt.secret"
if [ -s "$JWT_SECRET_FILE" ]; then
  JWT_SECRET="$(cat "$JWT_SECRET_FILE")"
else
  JWT_SECRET="$(gen_secret 48)"
  write_file "$JWT_SECRET_FILE" 0600 "$JWT_SECRET"
fi
ok "JWT-Secret vorhanden: $JWT_SECRET_FILE"

write_app_env "$MTG_ETC_DIR/app.env" "$DB_URL"
# JWT-Secret nachziehen (write_app_env kennt es nicht).
if [ "${MTG_SANDBOX:-0}" = "1" ]; then
  printf 'MTG_SYNC_JWT_SECRET=%s\n' "$JWT_SECRET" >>"$MTG_ETC_DIR/app.env"
else
  printf 'MTG_SYNC_JWT_SECRET=%s\n' "$JWT_SECRET" >>"$MTG_ETC_DIR/app.env"
fi
chmod 0600 "$MTG_ETC_DIR/app.env"

# ------------------------------------------------------------------ Migration
log "Schritt 6: Alembic-Migration"
run_migrations "$MTG_VENV_DIR/bin/alembic" "$MTG_SRC_DIR"

# ------------------------------------------------------------------ systemd
log "Schritt 7: systemd-Units"
install_units() {
  local unit_dir="$1"
  mkdir -p "$unit_dir"
  local tpl unit dest changed=0
  for tpl in "$SCRIPT_DIR"/systemd/*.in; do
    [ -e "$tpl" ] || continue
    unit="$(basename "$tpl" .in)"
    dest="$unit_dir/$unit"
    local content
    content="$(render_template "$tpl" \
      "SERVICE_USER=$MTG_SERVICE_USER" \
      "SERVICE_GROUP=$MTG_SERVICE_GROUP" \
      "SRC_DIR=$MTG_SRC_DIR" \
      "ETC_DIR=$MTG_ETC_DIR" \
      "VENV_DIR=$MTG_VENV_DIR" \
      "INSTALL_ROOT=$MTG_INSTALL_ROOT" \
      "REPO_DIR=$MTG_REPO_DIR" \
      "CLIENT_DIR=$MTG_CLIENT_DIR" \
      "BIND_ADDRESS=$MTG_BIND_ADDRESS" \
      "CATALOGUE_PORT=$MTG_CATALOGUE_PORT" \
      "SYNC_PORT=$MTG_SYNC_PORT" \
      "CATALOGUE_WORKERS=$MTG_CATALOGUE_WORKERS" \
      "TRUSTED_PROXY_IPS=$MTG_TRUSTED_PROXY_IPS")"
    if [ "$FORCE_UNITS" = "1" ] || [ ! -f "$dest" ] || ! cmp -s <(printf '%s\n' "$content") "$dest"; then
      printf '%s\n' "$content" >"$dest"
      chmod 0644 "$dest"
      ok "Unit geschrieben: $dest"
      changed=1
    else
      ok "Unit unverändert: $dest"
    fi
  done
  return "$changed"
}

if [ "${MTG_SANDBOX:-0}" = "1" ]; then
  install_units "$SANDBOX/etc/systemd/system" || true
  # Im Sandbox gibt es kein systemd — die Unit-Dateien sind das Ergebnis.
else
  install_units "/etc/systemd/system" || true
  systemctl daemon-reload
  ok "systemd daemon-reload"
  systemctl enable mtg-catalogue.service mtg-sync.service >/dev/null 2>&1 || true
  systemctl enable mtg-webui-build.timer >/dev/null 2>&1 || true
  ok "Units aktiviert"
fi

# Deploy-Skripte (update.sh, build-web.sh, Katalog-Update) neben dem Repo ablegen
for s in update.sh scripts/build-web.sh scripts/update-catalogue.sh scripts/mtg-admin-init.sh; do
  if [ -f "$SCRIPT_DIR/$s" ]; then
    install -m 0755 "$SCRIPT_DIR/$s" "$MTG_INSTALL_ROOT/$s"
  fi
done
ok "Deploy-Skripte installiert: $MTG_INSTALL_ROOT"

# ------------------------------------------------------------------ Web-UI
if [ "$SKIP_WEB" = "0" ] && [ "${MTG_BUILD_WEB:-1}" = "1" ]; then
  log "Schritt 8: Web-UI bauen"
  if [ "${MTG_SANDBOX:-0}" = "1" ]; then
    ok "[sandbox] Web-UI-Build übersprungen"
  elif [ -f "$MTG_REPO_DIR/web/package.json" ]; then
    ( cd "$MTG_REPO_DIR/web" && npm ci --include=dev --silent && npm run build ) >/dev/null 2>&1 \
      || warn "Web-UI-Build fehlgeschlagen — API läuft, /ui bleibt alt"
    if [ -d "$MTG_REPO_DIR/web/dist" ]; then
      rm -rf "${MTG_CLIENT_DIR:?}/dist"
      mkdir -p "$MTG_CLIENT_DIR"
      cp -a "$MTG_REPO_DIR/web/dist" "$MTG_CLIENT_DIR/dist"
      ok "Web-UI deployt: $MTG_CLIENT_DIR/dist"
    fi
  else
    warn "web/package.json fehlt — Web-UI übersprungen"
  fi
else
  log "Schritt 8: Web-UI-Build übersprungen"
fi

# ------------------------------------------------------------------ Master-Token
log "Schritt 9: Master-Token (einmalig)"
ensure_master_token "$MTG_MASTER_TOKEN_FILE"

# ------------------------------------------------------------------ Start
log "Schritt 10: Dienste starten"
if [ "${MTG_SANDBOX:-0}" = "1" ]; then
  ok "[sandbox] kein systemctl"
else
  systemctl restart mtg-catalogue.service || die "Start mtg-catalogue.service fehlgeschlagen"
  systemctl restart mtg-sync.service || die "Start mtg-sync.service fehlgeschlagen"
  ok "Dienste gestartet (${MTG_CATALOGUE_PORT} + ${MTG_SYNC_PORT})"
fi

# ------------------------------------------------------------------ Health-Check
if [ "$SKIP_HEALTH" = "0" ] && [ "${MTG_SANDBOX:-0}" != "1" ]; then
  log "Schritt 11: Health-Check auf BEIDE Ports"
  if health_check_both "$MTG_HEALTH_TRIES" "$MTG_HEALTH_DELAY"; then
    ok "Health-Check erfolgreich (${MTG_CATALOGUE_PORT} + ${MTG_SYNC_PORT})"
  else
    die "Health-Check fehlgeschlagen — Installation nicht vollständig"
  fi
else
  log "Schritt 11: Health-Check übersprungen"
fi

# ------------------------------------------------------------------ Katalog-Import (D8)
if [ "$SKIP_IMPORT" = "0" ] && [ "${MTG_RUN_CATALOG_IMPORT:-1}" = "1" ]; then
  log "Schritt 12: Katalog-Import (Scryfall oracle_cards)"
  if [ "${MTG_SANDBOX:-0}" = "1" ]; then
    ok "[sandbox] Katalog-Import übersprungen"
  else
    SRC_ARG=""
    [ -n "$MTG_SCRYFALL_BULK_SOURCE" ] && SRC_ARG="--source $MTG_SCRYFALL_BULK_SOURCE"
    if ( cd "$MTG_SRC_DIR" && DATABASE_URL="$DB_URL" PYTHONPATH="$MTG_SRC_DIR" \
           "$MTG_VENV_DIR/bin/python" -m app.jobs.import_cards $SRC_ARG ); then
      ok "Katalog importiert"
    else
      warn "Katalog-Import fehlgeschlagen — später mit update-catalogue.sh nachholen"
    fi
  fi
else
  log "Schritt 12: Katalog-Import übersprungen"
fi

# ------------------------------------------------------------------ Docker-Variante
if [ "$METHOD" = "docker" ]; then
  log "Docker-Methode: compose-Deployment starten"
  MTG_CONFIG_FILE="$INSTALL_CONFIG" "$SCRIPT_DIR/docker/compose.sh" up
fi

# ------------------------------------------------------------------ Abschluss
cat <<EOF

================================================================
  MTG-Catalogue ist installiert.

  Katalog (Port ${MTG_CATALOGUE_PORT}):  http://${MTG_BIND_ADDRESS}:${MTG_CATALOGUE_PORT}/api/health
  Sync    (Port ${MTG_SYNC_PORT}):  http://${MTG_BIND_ADDRESS}:${MTG_SYNC_PORT}${MTG_HEALTH_PATH_SYNC}
  Web-UI:                        http://${MTG_BIND_ADDRESS}:${MTG_CATALOGUE_PORT}/ui/

  Reverse Proxy:  keine TLS-Konfiguration im Backend.
                  Der Proxy muss auf ${MTG_BIND_ADDRESS}:${MTG_CATALOGUE_PORT} weiterleiten.
  Trusted Proxies: ${MTG_TRUSTED_PROXY_IPS}

  Master-Token (einmalig ausgegeben):
    ${MTG_MASTER_TOKEN_FILE}
    -> Admin anlegen:  ${MTG_INSTALL_ROOT}/scripts/mtg-admin-init.sh --master-token <TOKEN>
    -> danach wird das Token entzogen.

  Owner (Tenant):  ${MTG_OWNER_SLUG} (Anzeigename: ${MTG_OWNER_DISPLAY_NAME})
    -> steht in ${MTG_ETC_DIR}/app.env; der erste Owner wurde von der
       Migration daraus angelegt.

  Update:          ${MTG_INSTALL_ROOT}/update.sh
  Katalog-Update:  ${MTG_INSTALL_ROOT}/scripts/update-catalogue.sh
================================================================

EOF
