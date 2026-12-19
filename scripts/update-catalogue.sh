#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue — Katalog + Legalities aktualisieren (D8)
#
# D8: "Die Apps müssen AUTARK nutzbar sein — das Backend ist nur ein Zusatz."
# Dieses Skript aktualisiert den kompletten Katalog (Scryfall oracle_cards)
# UND die Format-Legalities, damit die Geräte ohne Backend funktionieren.
#
# Aufruf:
#   sudo /opt/mtg-catalogue/scripts/update-catalogue.sh
#   sudo /opt/mtg-catalogue/scripts/update-catalogue.sh --dry-run
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

: "${MTG_ETC_DIR:=/etc/mtg-catalogue}"
: "${MTG_INSTALL_ROOT:=/opt/mtg-catalogue}"
: "${MTG_SRC_DIR:=${MTG_INSTALL_ROOT}/app/src}"
: "${MTG_VENV_DIR:=${MTG_INSTALL_ROOT}/venv}"
: "${MTG_DB_NAME:=mtg_catalogue}"
: "${MTG_DB_USER:=mtg}"
: "${MTG_DB_PASSWORD:=}"
: "${MTG_DB_HOST:=127.0.0.1}"
: "${MTG_DB_PORT:=5432}"
: "${MTG_SCRYFALL_BULK_SOURCE:=}"

DRY_RUN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN="--dry-run"; shift ;;
    --source) MTG_SCRYFALL_BULK_SOURCE="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) die "Unbekannte Option: $1" ;;
  esac
done

CONFIG_FILE="$MTG_ETC_DIR/config.env"
[ -f "$CONFIG_FILE" ] && load_config "$CONFIG_FILE"

DB_PASSWORD_FILE="$MTG_ETC_DIR/db.password"
if [ -z "$MTG_DB_PASSWORD" ] && [ -s "$DB_PASSWORD_FILE" ]; then
  MTG_DB_PASSWORD="$(cat "$DB_PASSWORD_FILE")"
fi
[ -n "$MTG_DB_PASSWORD" ] || die "DB-Passwort unbekannt ($DB_PASSWORD_FILE fehlt)"

DB_URL="postgresql+asyncpg://${MTG_DB_USER}:$(urlencode "$MTG_DB_PASSWORD")@${MTG_DB_HOST}:${MTG_DB_PORT}/${MTG_DB_NAME}"

run_job() {
  local module="$1"; shift
  log "Job: python -m ${module} $*"
  ( cd "$MTG_SRC_DIR" \
    && DATABASE_URL="$DB_URL" MTG_DATABASE_URL="$DB_URL" PYTHONPATH="$MTG_SRC_DIR" \
       "$MTG_VENV_DIR/bin/python" -m "$module" "$@" )
}

SRC_ARG=""
[ -n "$MTG_SCRYFALL_BULK_SOURCE" ] && SRC_ARG="--source $MTG_SCRYFALL_BULK_SOURCE"

# 1) Katalog (Scryfall oracle_cards) — idempotentes Upsert.
run_job app.jobs.import_cards $SRC_ARG $DRY_RUN
ok "Katalog aktualisiert"

# 2) Format-Legalities (Wochentabelle des Katalogs).
run_job app.jobs.refresh_format_legalities $SRC_ARG $DRY_RUN
ok "Legalities aktualisiert"

# 3) Preise (optional, idempotent).
if [ -f "${MTG_SRC_DIR}/app/jobs/daily_price_update.py" ]; then
  run_job app.jobs.daily_price_update
  ok "Preise aktualisiert"
fi
