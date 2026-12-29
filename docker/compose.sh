#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue — Docker-Compose-Steuerung (Alternative zu nativ)
#
# Nutzt DIESELBE Config-Datei und DIESELBE Kern-Logik wie der native Weg:
#   * Config:      $MTG_ETC_DIR/config.env (identisch zu nativ)
#   * Migration:  alembic upgrade head (docker/compose.yml Service "migrate")
#   * Health-Check: beide Ports (3002 + 3003)
#
# Aufruf:
#   ./docker/compose.sh up
#   ./docker/compose.sh down
#   ./docker/compose.sh update
#   ./docker/compose.sh status
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$REPO_ROOT/lib/common.sh"

ACTION="${1:-up}"
: "${MTG_ETC_DIR:=/etc/mtg-catalogue}"
: "${MTG_COMPOSE_PROJECT:=mtg-catalogue}"
: "${MTG_COMPOSE_BIND:=127.0.0.1}"
: "${MTG_CATALOGUE_PORT:=3002}"
: "${MTG_SYNC_PORT:=3003}"
: "${MTG_TRUSTED_PROXY_IPS:=127.0.0.1}"
: "${MTG_DB_NAME:=mtg_catalogue}"
: "${MTG_DB_USER:=mtg}"
: "${MTG_DB_PASSWORD:=}"
: "${MTG_SYNC_USERNAME:=admin}"
: "${MTG_OWNER_SLUG:=default}"
: "${MTG_OWNER_DISPLAY_NAME:=Default}"
: "${MTG_SYNC_PASSWORD:=}"
: "${MTG_SYNC_JWT_SECRET:=}"
: "${MTG_SYNC_TOKEN_TTL_SECONDS:=3600}"
: "${MTG_LOG_LEVEL:=INFO}"
: "${MTG_REPO_URL:=https://github.com/p4nd4b33r/mtg-shelf.git}"
: "${MTG_REPO_REF:=main}"
: "${MTG_REPO_LOCAL_PATH:=}"
: "${MTG_REPO_DIR:=${MTG_INSTALL_ROOT:-/opt/mtg-catalogue}/repo}"

CONFIG_FILE="${MTG_CONFIG_FILE:-$MTG_ETC_DIR/config.env}"
if [ -f "$CONFIG_FILE" ]; then
  load_config "$CONFIG_FILE"
fi

DC=(docker compose -p "$MTG_COMPOSE_PROJECT" -f "$SCRIPT_DIR/docker-compose.yml")

# --------------------------------------------------------------- .env-Datei
# Compose liest Variablen aus .env im Projektverzeichnis. Wir erzeugen sie
# aus der Config-Datei, damit BEIDE Wege dieselbe Wahrheit benutzen.
write_compose_env() {
  local env_file="$1"
  [ -n "$MTG_DB_PASSWORD" ] || die "MTG_DB_PASSWORD leer — erst config.env ausfüllen"
  [ -n "$MTG_SYNC_PASSWORD" ] || die "MTG_SYNC_PASSWORD leer — erst config.env ausfüllen"
  [ -n "$MTG_SYNC_JWT_SECRET" ] || die "MTG_SYNC_JWT_SECRET leer — erst config.env ausfüllen"
  write_file "$env_file" 0600 "$(cat <<EOF
MTG_DB_NAME=${MTG_DB_NAME}
MTG_DB_USER=${MTG_DB_USER}
MTG_DB_PASSWORD=${MTG_DB_PASSWORD}
MTG_CATALOGUE_PORT=${MTG_CATALOGUE_PORT}
MTG_SYNC_PORT=${MTG_SYNC_PORT}
MTG_COMPOSE_BIND=${MTG_COMPOSE_BIND}
MTG_TRUSTED_PROXY_IPS=${MTG_TRUSTED_PROXY_IPS}
MTG_SYNC_USERNAME=${MTG_SYNC_USERNAME}
MTG_SYNC_PASSWORD=${MTG_SYNC_PASSWORD}
MTG_OWNER_SLUG=${MTG_OWNER_SLUG}
MTG_OWNER_DISPLAY_NAME=${MTG_OWNER_DISPLAY_NAME}
MTG_SYNC_JWT_SECRET=${MTG_SYNC_JWT_SECRET}
MTG_SYNC_TOKEN_TTL_SECONDS=${MTG_SYNC_TOKEN_TTL_SECONDS}
MTG_LOG_LEVEL=${MTG_LOG_LEVEL}
EOF
)"
  ok "Compose-Env geschrieben: $env_file (0600)"
}

# --------------------------------------------------------------- Build-Kontext
# Der Dockerfile erwartet server/pyproject.toml + server/app im Kontext.
prepare_build_context() {
  local ctx="$REPO_ROOT/server"
  if [ -n "$MTG_REPO_LOCAL_PATH" ]; then
    [ -d "$MTG_REPO_LOCAL_PATH/server/app" ] || die "MTG_REPO_LOCAL_PATH/server/app fehlt"
    mkdir -p "$ctx"
    cp -a "$MTG_REPO_LOCAL_PATH/server/pyproject.toml" "$ctx/" 2>/dev/null || true
    rm -rf "${ctx:?}/app"
    cp -a "$MTG_REPO_LOCAL_PATH/server/app" "$ctx/app"
  else
    if [ ! -d "$MTG_REPO_DIR/.git" ]; then
      git clone --quiet "$MTG_REPO_URL" "$MTG_REPO_DIR"
    fi
    git -C "$MTG_REPO_DIR" fetch --quiet --all --tags
    git -C "$MTG_REPO_DIR" checkout --quiet "$MTG_REPO_REF" 2>/dev/null || true
    mkdir -p "$ctx"
    cp -f "$MTG_REPO_DIR/server/pyproject.toml" "$ctx/" 2>/dev/null || true
    rm -rf "${ctx:?}/app"
    cp -a "$MTG_REPO_DIR/server/app" "$ctx/app"
  fi
  ok "Build-Kontext vorbereitet: $ctx"
}

case "$ACTION" in
  up)
    prepare_build_context
    write_compose_env "$REPO_ROOT/.env"
    "${DC[@]}" --profile tools build
    # Migration zuerst (einmal-Container), dann die Dienste.
    "${DC[@]}" --profile tools run --rm migrate
    "${DC[@]}" up -d db
    "${DC[@]}" up -d catalogue sync
    ok "Compose gestartet (Projekt: $MTG_COMPOSE_PROJECT)"
    # Health-Check auf BEIDE Ports — identische Logik wie nativ.
    health_check_both "${MTG_HEALTH_TRIES:-30}" "${MTG_HEALTH_DELAY:-2}"
    ;;
  down)
    "${DC[@]}" down
    ok "Compose gestoppt"
    ;;
  update)
    prepare_build_context
    write_compose_env "$REPO_ROOT/.env"
    "${DC[@]}" --profile tools build
    "${DC[@]}" --profile tools run --rm migrate
    "${DC[@]}" up -d catalogue sync
    health_check_both "${MTG_HEALTH_TRIES:-30}" "${MTG_HEALTH_DELAY:-2}"
    ;;
  status)
    "${DC[@]}" ps
    ;;
  *)
    die "Unbekannte Aktion: $ACTION (up|down|update|status)"
    ;;
esac
