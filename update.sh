#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue — Update (FD-Muster)
#
# Muster: Family Dashboard (LXC 105, /opt/family-dashboard/update.sh)
#   Backup -> Migration -> Neustart -> Health-Check (BEIDE Ports) -> Rollback
#
# Reihenfolge ist identisch zum FD-Muster:
#   1. DB-Backup (pg_dump)
#   2. neuen Code holen (Tag/Release)
#   3. Migration (alembic upgrade head) — HARTER FEHLER, kein || true
#   4. Neustart beider Dienste
#   5. Health-Check auf 3002 UND 3003
#   6. bei Fehlschlag: Rollback (Code + Neustart + Health-Check)
#
# In prod läuft ein Update NUR bei einem Release-Tag (MTG_REPO_REF beginnt
# mit "v"); in test auch bei Branches.
#
# Aufruf:  sudo /opt/mtg-catalogue/update.sh [--config <datei>]
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

CONFIG_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) die "Unbekannte Option: $1" ;;
  esac
done

: "${MTG_ETC_DIR:=/etc/mtg-catalogue}"
: "${MTG_INSTALL_ROOT:=/opt/mtg-catalogue}"
: "${MTG_SRC_DIR:=${MTG_INSTALL_ROOT}/app/src}"
: "${MTG_CLIENT_DIR:=${MTG_INSTALL_ROOT}/app/client}"
: "${MTG_VENV_DIR:=${MTG_INSTALL_ROOT}/venv}"
: "${MTG_REPO_DIR:=${MTG_INSTALL_ROOT}/repo}"
: "${MTG_BACKUP_DIR:=/var/backups/mtg-catalogue}"
: "${MTG_LOG_DIR:=/var/log/mtg-catalogue}"

if [ -z "$CONFIG_FILE" ]; then
  if [ -f "$MTG_ETC_DIR/config.env" ]; then
    CONFIG_FILE="$MTG_ETC_DIR/config.env"
  elif [ -f "$SCRIPT_DIR/config.env" ]; then
    CONFIG_FILE="$SCRIPT_DIR/config.env"
  else
    CONFIG_FILE="$SCRIPT_DIR/config.env.example"
  fi
fi
load_config "$CONFIG_FILE"

: "${MTG_ENVIRONMENT:=prod}"
: "${MTG_CATALOGUE_PORT:=3002}"
: "${MTG_SYNC_PORT:=3003}"
: "${MTG_BIND_ADDRESS:=127.0.0.1}"
: "${MTG_TRUSTED_PROXY_IPS:=127.0.0.1}"
: "${MTG_HEALTH_PATH_CATALOGUE:=/api/health}"
: "${MTG_HEALTH_PATH_SYNC:=/api/sync/health}"
: "${MTG_HEALTH_TRIES:=30}"
: "${MTG_HEALTH_DELAY:=2}"
: "${MTG_REPO_URL:=https://github.com/p4nd4b33r/mtg-shelf.git}"
: "${MTG_REPO_REF:=main}"
: "${MTG_REPO_LOCAL_PATH:=}"
: "${MTG_DB_NAME:=mtg_catalogue}"
: "${MTG_DB_USER:=mtg}"
: "${MTG_DB_PASSWORD:=}"
: "${MTG_DB_HOST:=127.0.0.1}"
: "${MTG_DB_PORT:=5432}"

LOG_FILE="$MTG_LOG_DIR/update.log"
mkdir -p "$MTG_LOG_DIR" "$MTG_BACKUP_DIR"
exec >>"$LOG_FILE" 2>&1
log "=== Update-Start $(date -Is) ==="
log "Config: $CONFIG_FILE | Ref: $MTG_REPO_REF | Env: $MTG_ENVIRONMENT"

# Root ist Pflicht (systemd, pg_dump auf /var/backups). Der Check lässt
# sich für Testläufe ausschalten — dann MUSS ein eigenes Passwort-Setup
# und ein Stub-Pfad gesetzt sein.
if [ "$(id -u)" != "0" ] && [ "${MTG_SKIP_ROOT_CHECK:-0}" != "1" ]; then
  die "Update braucht Root (sudo)"
fi

# Lock: kein zweites Update parallel.
LOCK_FILE="/var/lock/mtg-catalogue-update.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  warn "Ein Update läuft bereits — Abbruch"
  exit 0
fi

# --------------------------------------------------- Prod-Gate: Release-Tag
if [ "$MTG_ENVIRONMENT" = "prod" ]; then
  case "$MTG_REPO_REF" in
    v*|V*) log "Release-Tag erkannt: $MTG_REPO_REF" ;;
    *) die "In prod läuft ein Update nur bei einem Release-Tag (MTG_REPO_REF=${MTG_REPO_REF} ist kein Tag)" ;;
  esac
fi

# --------------------------------------------------- Rollback-Punkt
ROLLBACK_SHA=""
if [ -d "$MTG_REPO_DIR/.git" ]; then
  ROLLBACK_SHA="$(git -C "$MTG_REPO_DIR" rev-parse HEAD 2>/dev/null || true)"
fi
log "Rollback-Punkt: ${ROLLBACK_SHA:-keiner}"

# --------------------------------------------------- 1) DB-Backup
DB_PASSWORD_FILE="$MTG_ETC_DIR/db.password"
if [ -z "$MTG_DB_PASSWORD" ] && [ -s "$DB_PASSWORD_FILE" ]; then
  MTG_DB_PASSWORD="$(cat "$DB_PASSWORD_FILE")"
fi
DB_URL="postgresql+asyncpg://${MTG_DB_USER}:$(urlencode "${MTG_DB_PASSWORD:-}")@${MTG_DB_HOST}:${MTG_DB_PORT}/${MTG_DB_NAME}"
export DATABASE_URL="$DB_URL"
BACKUP_FILE="$MTG_BACKUP_DIR/pre-update-$(date +%Y%m%d-%H%M%S).sql.gz"
log "1) DB-Backup -> $BACKUP_FILE"
if db_backup "$BACKUP_FILE"; then
  BACKUP_OK=1
  log "Backup OK"
else
  BACKUP_OK=0
  warn "Backup fehlgeschlagen — Update läuft weiter (Backup ist optional)"
fi

# --------------------------------------------------- Rollback
rollback_code() {
  if [ -z "$ROLLBACK_SHA" ] || [ ! -d "$MTG_REPO_DIR/.git" ]; then
    warn "Rollback nicht möglich (kein Rollback-Punkt)"
    return 1
  fi
  warn "Rollback auf $ROLLBACK_SHA"
  git -C "$MTG_REPO_DIR" checkout --force --quiet "$ROLLBACK_SHA" || true
  if have rsync; then
    rsync -a --delete --exclude='__pycache__' --exclude='*.pyc' \
      "$MTG_REPO_DIR/server/app/" "$MTG_SRC_DIR/" || true
  fi
  # DB-Rollback: nur wenn ein Backup existiert.
  if [ "${BACKUP_OK:-0}" = "1" ] && [ -s "${BACKUP_FILE:-}" ]; then
    log "DB-Restore aus $BACKUP_FILE"
    if command -v psql >/dev/null 2>&1; then
      PG_DSN="postgresql://${MTG_DB_USER}:${MTG_DB_PASSWORD:-}@${MTG_DB_HOST}:${MTG_DB_PORT}/${MTG_DB_NAME}"
      gunzip -c "$BACKUP_FILE" | PGPASSWORD="$MTG_DB_PASSWORD" psql "$PG_DSN" >/dev/null 2>&1 \
        && log "DB restauriert" || warn "DB-Restore fehlgeschlagen"
    fi
  fi
  systemctl restart mtg-catalogue.service mtg-sync.service || true
  health_check_both 10 2 || warn "Rollback: nicht beide Ports gesund"
  return 0
}

# --------------------------------------------------- 2) Code holen
log "2) Code holen ($MTG_REPO_URL @ $MTG_REPO_REF)"
if [ -n "$MTG_REPO_LOCAL_PATH" ]; then
  mkdir -p "$MTG_REPO_DIR"
  # tar statt cp -a: schreibgeschützte .git-Objekte im Quell-Repo dürfen
  # den Deploy nicht abbrechen.
  ( cd "$MTG_REPO_LOCAL_PATH" && tar -cf - --exclude=__pycache__ . ) \
    | ( cd "$MTG_REPO_DIR" && tar -xf - )
  log "lokaler Pfad kopiert: $MTG_REPO_LOCAL_PATH"
else
  [ -d "$MTG_REPO_DIR/.git" ] || git clone --quiet "$MTG_REPO_URL" "$MTG_REPO_DIR"
  git -C "$MTG_REPO_DIR" fetch --quiet --all --tags
  if git -C "$MTG_REPO_DIR" rev-parse -q --verify "refs/tags/$MTG_REPO_REF" >/dev/null 2>&1; then
    git -C "$MTG_REPO_DIR" checkout --quiet --detach "refs/tags/$MTG_REPO_REF"
  else
    git -C "$MTG_REPO_DIR" checkout --quiet "origin/$MTG_REPO_REF" 2>/dev/null \
      || git -C "$MTG_REPO_DIR" checkout --quiet "$MTG_REPO_REF"
  fi
fi
NEW_SHA="$(git -C "$MTG_REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
log "Code ausgecheckt: $NEW_SHA"

# Server-Code deployen (idempotent)
if have rsync; then
  rsync -a --delete --exclude='__pycache__' --exclude='*.pyc' \
    "$MTG_REPO_DIR/server/app/" "$MTG_SRC_DIR/"
else
  rm -rf "${MTG_SRC_DIR:?}/app"
  cp -a "$MTG_REPO_DIR/server/app" "$MTG_SRC_DIR/app"
fi
log "Server-Code synchronisiert: $MTG_SRC_DIR"

# --------------------------------------------------- 3) Migration
log "3) Migration (alembic upgrade head)"
if ! run_migrations "$MTG_VENV_DIR/bin/alembic" "$MTG_SRC_DIR"; then
  err "Migration FEHLGESCHLAGEN — Rollback"
  rollback_code
  exit 1
fi

# --------------------------------------------------- 4) Neustart
log "4) Neustart beider Dienste"
if ! systemctl restart mtg-catalogue.service mtg-sync.service; then
  err "Neustart fehlgeschlagen — Rollback"
  rollback_code
  exit 1
fi

# --------------------------------------------------- 5) Health-Check (BEIDE Ports)
log "5) Health-Check (${MTG_CATALOGUE_PORT} + ${MTG_SYNC_PORT})"
if ! health_check_both "$MTG_HEALTH_TRIES" "$MTG_HEALTH_DELAY"; then
  err "Health-Check FEHLGESCHLAGEN — Rollback"
  rollback_code
  exit 1
fi

log "=== Update erfolgreich ($NEW_SHA) ==="
