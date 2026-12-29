#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue Deployment — GEMEINSAMER KERN (lib/common.sh)
#
# Diese Datei enthält die gesamte Fachlogik, die NATIV und DOCKER-COMPOSE
# gleichermaßen brauchen:
#   * Konfiguration laden (config.env)
#   * Passwörter/Token erzeugen (openssl, NIE fest verdrahtet)
#   * Env-Datei für die Dienste schreiben (0600)
#   * systemd-Units rendern (Platzhalter -> echte Pfade/Ports)
#   * Migration (alembic upgrade head)
#   * Health-Check auf BEIDE Ports (3002 Katalog + 3003 Sync)
#   * Master-Token: einmalig erzeugen, einmalig ausgeben, später entziehen
#
# Der Unterschied zwischen nativ und Docker ist NUR die Start-Mechanik
# (lib/native.sh vs. lib/docker.sh) — die Logik hier ist identisch.
# ---------------------------------------------------------------------------
set -euo pipefail

# ---------------------------------------------------------------- Logging
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RED='\033[0;31m'; C_GRN='\033[0;32m'; C_YEL='\033[1;33m'; C_BLU='\033[0;34m'; C_NC='\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_BLU=''; C_NC=''
fi

log()  { printf "${C_BLU}[mtg-deploy]${C_NC} %s\n" "$*"; }
ok()   { printf "${C_GRN}[  ok  ]${C_NC} %s\n" "$*"; }
warn() { printf "${C_YEL}[ warn ]${C_NC} %s\n" "$*" >&2; }
err()  { printf "${C_RED}[error ]${C_NC} %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------- Pfade
# Alle Pfade sind überschreibbar, damit die Pflege reproduzierbar bleibt
# und der Selbsttest ohne Root in ein temporäres Verzeichnis laufen kann.
: "${MTG_INSTALL_ROOT:=/opt/mtg-catalogue}"
: "${MTG_ETC_DIR:=/etc/mtg-catalogue}"
: "${MTG_LOG_DIR:=/var/log/mtg-catalogue}"
: "${MTG_BACKUP_DIR:=/var/backups/mtg-catalogue}"
: "${MTG_STATE_DIR:=/var/lib/mtg-catalogue}"

# Quell-/Zielpfade innerhalb des Install-Roots
: "${MTG_SRC_DIR:=${MTG_INSTALL_ROOT}/app/src}"          # Server-Code (app/, alembic/)
: "${MTG_CLIENT_DIR:=${MTG_INSTALL_ROOT}/app/client}"   # Web-UI dist/
: "${MTG_VENV_DIR:=${MTG_INSTALL_ROOT}/venv}"
: "${MTG_REPO_DIR:=${MTG_INSTALL_ROOT}/repo}"            # git-Checkout

# ---------------------------------------------------------------- Config laden
# Lädt KEY=VALUE-Zeilen. Variablen, die schon in der Umgebung gesetzt sind,
# gewinnen NICHT automatisch — die Config-Datei ist die Wahrheit, außer der
# Aufrufer setzt MTG_CONFIG_STRICT_OVERRIDE=1.
load_config() {
  local file="$1"
  [ -f "$file" ] || die "Config-Datei nicht gefunden: $file"
  # Nur sichere Schlüssel/Werte zulassen (KEY=VALUE, kein Shell-Code).
  local line key value
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'#'*) continue ;;
      export\ *) line="${line#export }" ;;
    esac
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    # Quotes entfernen
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
    case "$key" in
      [A-Za-z_][A-Za-z0-9_]*) ;;
      *) warn "Config-Schlüssel ignoriert (ungültig): $key"; continue ;;
    esac
    case "$value" in
      *'$('*|*'`'*|*';'*|*'&'*|*'|'*|*'<'*|*'>'*)
        warn "Config-Wert für $key ignoriert (unsicheres Zeichen)"; continue ;;
    esac
    printf -v "$key" '%s' "$value"
    export "$key"
  done <"$file"
  ok "Config geladen: $file"
}

# ---------------------------------------------------------------- Secrets
# Erzeugt ein zufälliges Secret. Nutzt openssl, fallback auf /dev/urandom.
# Es gibt KEIN Default-Passwort im Repo — jedes Secret wird zur Laufzeit
# erzeugt und nur einmal ausgegeben.
gen_secret() {
  local len="${1:-32}"
  if have openssl; then
    openssl rand -base64 "$len" | tr -d '\n/+=' | cut -c1-"$len"
  else
    LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$len"
  fi
}

# URL-kodiertes Passwort (für DSN) — Sonderzeichen werden escaped.
urlencode() {
  local s="$1" out="" c i
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      *) out+="$(printf '%%%02X' "'$c")" ;;
    esac
  done
  printf '%s' "$out"
}

# ---------------------------------------------------------------- Dateien
# Schreibt eine Datei atomar (tmp + mv) und setzt die Rechte.
write_file() {
  local path="$1" mode="$2" content="$3"
  mkdir -p "$(dirname "$path")"
  local tmp="${path}.tmp.$$"
  printf '%s\n' "$content" >"$tmp"
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$path"
}

# Ersetzt Platzhalter in einer Template-Datei.
render_template() {
  # render_template <template-datei> <KEY=WERT> [<KEY=WERT> ...]
  local src="$1"
  shift
  local content
  content="$(cat "$src")"
  local pair key value
  for pair in "$@"; do
    key="${pair%%=*}"
    value="${pair#*=}"
    content="${content//@${key}@/${value}}"
  done
  printf '%s\n' "$content"
}

# ---------------------------------------------------------------- Postgres
# Legt Rolle + Datenbank an, wenn sie fehlen (idempotent).
# Das Passwort wird nur erzeugt, wenn die Rolle noch nicht existiert —
# ein zweiter Lauf ändert das Passwort NICHT.
ensure_postgres_role() {
  local db_user="$1" db_name="$2" db_password="$3"
  local psql_su=(sudo -u postgres psql -v ON_ERROR_STOP=1 -tAc)
  if [ "${DRY_RUN:-0}" = "1" ]; then
    ok "[dry-run] Postgres-Rolle/Datenbank geprüft: $db_user / $db_name"
    return 0
  fi
  local exists
  exists="$("${psql_su[@]}" "SELECT 1 FROM pg_roles WHERE rolname='${db_user}'" 2>/dev/null || true)"
  if [ "$exists" != "1" ]; then
    "${psql_su[@]}" "CREATE ROLE ${db_user} LOGIN PASSWORD '${db_password}'" >/dev/null
    ok "Postgres-Rolle angelegt: $db_user"
  else
    ok "Postgres-Rolle existiert bereits: $db_user (Passwort unverändert)"
  fi
  exists="$("${psql_su[@]}" "SELECT 1 FROM pg_database WHERE datname='${db_name}'" 2>/dev/null || true)"
  if [ "$exists" != "1" ]; then
    "${psql_su[@]}" "CREATE DATABASE ${db_name} OWNER ${db_user}" >/dev/null
    ok "Postgres-Datenbank angelegt: $db_name"
  else
    ok "Postgres-Datenbank existiert bereits: $db_name"
  fi
}

# ---------------------------------------------------------------- Owner
# Owner/Tenant-Modell: Der ERSTE Owner wird beim Installieren festgelegt.
# Der Server liest dazu aus app.env:
#   MTG_OWNER_SLUG          technischer Name, ^[a-z0-9][a-z0-9_-]{1,31}$
#   MTG_OWNER_DISPLAY_NAME  Anzeigename (z. B. "Beer")
# Die Alembic-Migration legt den ersten Owner aus GENAU DIESEN Werten an —
# sie müssen deshalb VOR dem ersten Dienststart in app.env stehen.
OWNER_SLUG_PATTERN='^[a-z0-9][a-z0-9_-]{1,31}$'

owner_slug_valid() {
  local slug="${1:-}"
  [ -n "$slug" ] || return 1
  printf '%s' "$slug" | grep -qE "$OWNER_SLUG_PATTERN"
}

validate_owner_slug() {
  local slug="${1:-}"
  if ! owner_slug_valid "$slug"; then
    err "Owner-Slug ungültig: '${slug}'"
    err "Erlaubt: ${OWNER_SLUG_PATTERN} — 2 bis 32 Zeichen, nur Kleinbuchstaben,"
    err "Ziffern, '_' und '-', erstes Zeichen Buchstabe oder Ziffer (z. B. 'beer')."
    die "abgebrochen — Slug mit --owner-slug <slug> oder MTG_OWNER_SLUG setzen"
  fi
  return 0
}

validate_owner_display_name() {
  local name="${1:-}"
  if [ -z "$name" ]; then
    die "Owner-Anzeigename darf nicht leer sein"
  fi
  if [ "${#name}" -gt 64 ]; then
    die "Owner-Anzeigename zu lang (max. 64 Zeichen): $name"
  fi
  # app.env ist KEY=VALUE ohne Quoting: Zeichen, die das Format brechen oder
  # in der Shell etwas bedeuten würden, sind hier nicht erlaubt.
  if printf '%s' "$name" | grep -q '["'\''`$;&|<>=]'; then
    die "Owner-Anzeigename enthält unerlaubte Zeichen (\" ' \` \$ ; & | < > =): $name"
  fi
  return 0
}

# Liest einen Wert aus einer bestehenden app.env (leer, wenn Datei/Key fehlt).
env_file_value() {
  local file="${1:-}" key="${2:-}"
  [ -n "$file" ] && [ -f "$file" ] || return 0
  sed -n "s/^${key}=//p" "$file" | tail -1
}

# Interaktive Abfrage von Slug und Anzeigename. Fragt nur, was noch nicht
# vorgegeben ist (Flag/Env), und nur wenn ein Terminal da ist — im
# Sandbox-Lauf und in CI wird nicht gefragt. MTG_OWNER_PROMPT=1 erzwingt die
# Abfrage (Test), MTG_OWNER_PROMPT=0 schaltet sie ab.
prompt_owner() {
  local app_env="${1:-}"
  local mode="${MTG_OWNER_PROMPT:-auto}"
  if [ "$mode" = "0" ]; then
    return 0
  fi
  if [ "$mode" != "1" ]; then
    if [ ! -t 0 ] || [ "${MTG_SANDBOX:-0}" = "1" ]; then
      return 0
    fi
  fi

  local answer="" slug_default="" disp_default=""
  if [ -z "${MTG_OWNER_SLUG:-}" ]; then
    slug_default="$(env_file_value "$app_env" MTG_OWNER_SLUG)"
    slug_default="${slug_default:-default}"
    printf '%s\n' "---- Owner (Tenant) ----" >&2
    printf '%s\n' "Technischer Name des ersten Owners. Erlaubt: ${OWNER_SLUG_PATTERN}" >&2
    printf '%s\n' "(2-32 Zeichen: Kleinbuchstaben, Ziffern, '_' und '-', z. B. 'beer')." >&2
    printf 'Owner-Slug [%s]: ' "$slug_default" >&2
    IFS= read -r answer || true
    MTG_OWNER_SLUG="${answer:-$slug_default}"
  fi
  if [ -z "${MTG_OWNER_DISPLAY_NAME:-}" ]; then
    disp_default="$(env_file_value "$app_env" MTG_OWNER_DISPLAY_NAME)"
    if [ -z "$disp_default" ]; then
      if [ "$MTG_OWNER_SLUG" = "default" ]; then
        disp_default="Default"
      else
        disp_default="$MTG_OWNER_SLUG"
      fi
    fi
    printf 'Owner-Anzeigename [%s]: ' "$disp_default" >&2
    IFS= read -r answer || true
    MTG_OWNER_DISPLAY_NAME="${answer:-$disp_default}"
  fi
  return 0
}

# Setzt Defaults und validiert. Vorhandene Werte aus app.env werden
# übernommen, damit ein zweiter Lauf ohne Flags einen bereits gesetzten
# Owner-Namen NICHT auf 'default' zurücksetzt (idempotent).
resolve_owner() {
  local app_env="${1:-}" existing=""
  if [ -z "${MTG_OWNER_SLUG:-}" ]; then
    existing="$(env_file_value "$app_env" MTG_OWNER_SLUG)"
    if [ -n "$existing" ]; then
      MTG_OWNER_SLUG="$existing"
      ok "Owner-Slug aus $app_env übernommen (idempotent): $MTG_OWNER_SLUG"
    fi
  fi
  if [ -z "${MTG_OWNER_DISPLAY_NAME:-}" ]; then
    existing="$(env_file_value "$app_env" MTG_OWNER_DISPLAY_NAME)"
    if [ -n "$existing" ]; then
      MTG_OWNER_DISPLAY_NAME="$existing"
    fi
  fi
  : "${MTG_OWNER_SLUG:=default}"
  validate_owner_slug "$MTG_OWNER_SLUG"
  if [ -z "${MTG_OWNER_DISPLAY_NAME:-}" ]; then
    if [ "$MTG_OWNER_SLUG" = "default" ]; then
      MTG_OWNER_DISPLAY_NAME="Default"
    else
      MTG_OWNER_DISPLAY_NAME="$MTG_OWNER_SLUG"
    fi
  fi
  validate_owner_display_name "$MTG_OWNER_DISPLAY_NAME"
  export MTG_OWNER_SLUG MTG_OWNER_DISPLAY_NAME
  return 0
}

# ---------------------------------------------------------------- Env-Datei
# Schreibt die Dienst-Environment (DB-DSN, Master-Token-Pfad, Proxy-Hebel).
# Rechte 0600 — enthält das DB-Passwort.
write_app_env() {
  local path="$1"
  local db_url="${2:-}"
  local content
  content="$(cat <<EOF
# MTG-Catalogue — Dienst-Environment (0600, wird von systemd gelesen)
# Erzeugt von install.sh. Enthält das DB-Passwort — niemals ins Repo.
DATABASE_URL=${db_url}
MTG_DATABASE_URL=${db_url}
MTG_BIND_ADDRESS=${MTG_BIND_ADDRESS}
MTG_CATALOGUE_PORT=${MTG_CATALOGUE_PORT}
MTG_SYNC_PORT=${MTG_SYNC_PORT}
MTG_TRUSTED_PROXY_IPS=${MTG_TRUSTED_PROXY_IPS}
MTG_SYNC_USERNAME=${MTG_SYNC_USERNAME}
MTG_SYNC_PASSWORD=${MTG_SYNC_PASSWORD}
# Owner/Tenant: die Alembic-Migration legt den ersten Owner daraus an.
MTG_OWNER_SLUG=${MTG_OWNER_SLUG:-default}
MTG_OWNER_DISPLAY_NAME=${MTG_OWNER_DISPLAY_NAME:-Default}
MTG_MASTER_TOKEN_FILE=${MTG_MASTER_TOKEN_FILE}
MTG_LOG_LEVEL=${MTG_LOG_LEVEL:-INFO}
EOF
)"
  write_file "$path" 0600 "$content"
  ok "Dienst-Environment geschrieben: $path (0600)"
}

# ---------------------------------------------------------------- Master-Token
# D3: Beim ERSTEN Lauf wird ein Master-Token erzeugt und EINMALIG ausgegeben
# (wie ein Setup-Code). Ein zweiter Lauf gibt NICHTS erneut aus — der Token
# wird nicht neu erzeugt, solange die Token-Datei existiert.
ensure_master_token() {
  local token_file="$1"
  if [ -s "$token_file" ]; then
    ok "Master-Token existiert bereits — wird NICHT erneut ausgegeben"
    return 0
  fi
  local token
  token="$(gen_secret 40)"
  write_file "$token_file" 0600 "$token"
  ok "Master-Token erzeugt: $token_file"
  if [ "${MTG_SANDBOX:-0}" = "1" ]; then
    # Im Sandbox-Lauf wird der Wert nicht ausgegeben (Wegwerf-Secret),
    # die Datei existiert aber — damit ist die Idempotenz prüfbar.
    ok "[sandbox] Master-Token nicht ausgegeben (Wegwerf-Wert)"
    return 0
  fi
  printf '\n'
  printf '================================================================\n'
  printf '  MASTER-TOKEN (einmalig — bitte jetzt sichern):\n\n'
  printf '    %s\n\n' "$token"
  printf '  Damit wird der erste Admin angelegt (Passwort setzen).\n'
  printf '  Nach der Admin-Einrichtung wird das Token ENTBOGEN\n'
  printf '  (scripts/mtg-admin-init.sh). Danach läuft alles über den\n'
  printf '  Admin-Login.\n'
  printf '================================================================\n\n'
}

# Token entziehen (wird nach erfolgreicher Admin-Einrichtung gerufen).
revoke_master_token() {
  local token_file="$1"
  [ -e "$token_file" ] || return 0
  rm -f "$token_file"
  ok "Master-Token entzogen (Datei entfernt): $token_file"
}

# ---------------------------------------------------------------- Migration
# Führt die Alembic-Migrationen aus. Identisch für nativ und Docker.
run_migrations() {
  local alembic_bin="$1" work_dir="$2"
  if [ ! -x "$alembic_bin" ]; then
    warn "alembic nicht gefunden ($alembic_bin) — Migration übersprungen"
    return 0
  fi
  if [ ! -f "${work_dir}/alembic.ini" ]; then
    warn "alembic.ini fehlt in ${work_dir} — Migration übersprungen"
    return 0
  fi
  log "Migration: alembic upgrade head (in ${work_dir})"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    ok "[dry-run] Migration übersprungen"
    return 0
  fi
  ( cd "$work_dir" && "$alembic_bin" upgrade head )
  ok "Migration erfolgreich"
}

# ---------------------------------------------------------------- Health-Check
# Prüft BEIDE Ports. Erfolg nur, wenn Katalog (3002) UND Sync (3003) antworten.
health_check() {
  local url="$1" tries="${2:-15}" delay="${3:-2}" label="${4:-}"
  local i
  for (( i=1; i<=tries; i++ )); do
    if curl -sf --max-time 5 "$url" >/dev/null 2>&1; then
      ok "Health-Check OK: $url ${label:+[$label]}"
      return 0
    fi
    sleep "$delay"
  done
  err "Health-Check FEHLGESCHLAGEN: $url ${label:+[$label]}"
  return 1
}

# Health-Check über BEIDE Ports — das Gate für "Deploy erfolgreich".
health_check_both() {
  local tries="${1:-15}" delay="${2:-2}"
  local base_catalogue="${3:-http://127.0.0.1:${MTG_CATALOGUE_PORT}}"
  local base_sync="${4:-http://127.0.0.1:${MTG_SYNC_PORT}}"
  local ok_all=0
  health_check "${base_catalogue}${MTG_HEALTH_PATH_CATALOGUE:-/api/health}" "$tries" "$delay" "Katalog" || ok_all=1
  health_check "${base_sync}${MTG_HEALTH_PATH_SYNC:-/api/sync/health}" "$tries" "$delay" "Sync" || ok_all=1
  return "$ok_all"
}

# ---------------------------------------------------------------- DB-Backup
# pg_dump in eine datierte Datei. Wird von update.sh vor der Migration genutzt.
db_backup() {
  local dest="$1"
  mkdir -p "$(dirname "$dest")"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    ok "[dry-run] DB-Backup übersprungen: $dest"
    return 0
  fi
  if ! have pg_dump; then
    warn "pg_dump nicht gefunden — kein DB-Backup"
    return 1
  fi
  local dsn="${DATABASE_URL:-}"
  if [ -z "$dsn" ]; then
    warn "DATABASE_URL leer — kein DB-Backup"
    return 1
  fi
  # DSN ist eine SQLAlchemy-URL (postgresql+asyncpg://) → für pg_dump normalisieren.
  local pg_dsn="${dsn/postgresql+asyncpg:/postgresql:}"
  local tmp_raw="${dest}.raw.$$"
  if ! PGPASSWORD="${MTG_DB_PASSWORD:-}" pg_dump "$pg_dsn" >"$tmp_raw" 2>/tmp/mtg-deploy-pgdump.err; then
    err "pg_dump fehlgeschlagen: $(head -3 /tmp/mtg-deploy-pgdump.err 2>/dev/null)"
    rm -f "$tmp_raw"
    return 1
  fi
  if [ ! -s "$tmp_raw" ]; then
    err "DB-Backup leer — Backup verworfen"
    rm -f "$tmp_raw"
    return 1
  fi
  # Komprimieren, wenn das Ziel auf .gz endet (Restore: gunzip -c).
  case "$dest" in
    *.gz) gzip -c "$tmp_raw" >"$dest" ;;
    *)   cp -f "$tmp_raw" "$dest" ;;
  esac
  rm -f "$tmp_raw"
  ok "DB-Backup: $dest ($(wc -c <"$dest") B)"
  return 0
}
