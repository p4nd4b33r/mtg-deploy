#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue — Admin-Einrichtung mit dem Master-Token (D3)
#
# Der Master-Token ist ein Setup-Code: er wurde beim Installieren EINMALIG
# ausgegeben. Mit ihm wird der erste Admin angelegt (Passwort gesetzt).
# Danach läuft alles über den Admin-Login, und das Token wird ENTBOGEN.
#
# Aufruf:
#   sudo /opt/mtg-catalogue/scripts/mtg-admin-init.sh --master-token <TOKEN>
#   sudo /opt/mtg-catalogue/scripts/mtg-admin-init.sh --master-token <TOKEN> \
#        --password <NEUES-PASSWORT>
#   sudo .../mtg-admin-init.sh --master-token <TOKEN> \
#        --owner-slug beer --owner-display-name Beer
#
# Owner (Tenant): --owner-slug/--owner-display-name (oder MTG_OWNER_SLUG/
# MTG_OWNER_DISPLAY_NAME) setzen den Owner in app.env; ohne Angabe bleibt
# ein bereits gesetzter Wert erhalten, sonst gilt default/Default.
# Hinweis: den ersten Owner legt die Alembic-Migration an — dieser Aufruf
# hält die Env-Werte nur konsistent (inkl. Anzeigename).
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

TOKEN=""
PASSWORD=""
SANDBOX=""
OWNER_SLUG_FLAG=""
OWNER_DISPLAY_FLAG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --master-token) TOKEN="${2:-}"; shift 2 ;;
    --password) PASSWORD="${2:-}"; shift 2 ;;
    --username) MTG_SYNC_USERNAME="${2:-}"; shift 2 ;;
    --owner-slug) OWNER_SLUG_FLAG="${2:-}"; shift 2 ;;
    --owner-display-name) OWNER_DISPLAY_FLAG="${2:-}"; shift 2 ;;
    --sandbox) SANDBOX="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) die "Unbekannte Option: $1" ;;
  esac
done

# Owner aus der Umgebung merken: load_config() würde die (leeren) Werte aus
# config.env darüber schreiben. Reihenfolge: Flag > Env > Config > app.env.
OWNER_SLUG_ENV="${MTG_OWNER_SLUG:-}"
OWNER_DISPLAY_ENV="${MTG_OWNER_DISPLAY_NAME:-}"

# Sandbox-Modus: alle Pfade unter <dir> (fuer den Selbsttest ohne Root).
if [ -n "$SANDBOX" ]; then
  export MTG_SANDBOX=1
  MTG_ETC_DIR="$SANDBOX/etc/mtg-catalogue"
  MTG_MASTER_TOKEN_FILE="$MTG_ETC_DIR/master.token"
  export MTG_ETC_DIR MTG_MASTER_TOKEN_FILE
fi

: "${MTG_ETC_DIR:=/etc/mtg-catalogue}"
CONFIG_FILE="$MTG_ETC_DIR/config.env"
[ -f "$CONFIG_FILE" ] && load_config "$CONFIG_FILE"

# Nach dem Laden der Config den Sandbox-Pfad erneut setzen: die Config
# nennt absolute Pfade (/etc/mtg-catalogue), im Sandbox-Lauf sollen sie
# unter dem Sandbox-Root liegen.
if [ -n "$SANDBOX" ]; then
  MTG_ETC_DIR="$SANDBOX/etc/mtg-catalogue"
  MTG_MASTER_TOKEN_FILE="$MTG_ETC_DIR/master.token"
  export MTG_ETC_DIR MTG_MASTER_TOKEN_FILE
fi

: "${MTG_SYNC_USERNAME:=admin}"
: "${MTG_CATALOGUE_PORT:=3002}"
: "${MTG_BIND_ADDRESS:=127.0.0.1}"
: "${MTG_HEALTH_PATH_CATALOGUE:=/api/health}"

[ -n "$TOKEN" ] || die "--master-token <TOKEN> fehlt"
# Root ist Pflicht (systemctl restart, Dateien unter /etc). Für Testläufe
# kann der Check mit MTG_SKIP_ROOT_CHECK=1 ausgeschaltet werden.
if [ "$(id -u)" != "0" ] && [ "${MTG_SKIP_ROOT_CHECK:-0}" != "1" ]; then
  die "braucht Root (sudo)"
fi
[ -s "$MTG_MASTER_TOKEN_FILE" ] || die "kein Master-Token vorhanden ($MTG_MASTER_TOKEN_FILE) — wurde er schon entzogen?"

STORED_TOKEN="$(cat "$MTG_MASTER_TOKEN_FILE")"
if [ "$TOKEN" != "$STORED_TOKEN" ]; then
  die "Master-Token stimmt nicht"
fi
ok "Master-Token verifiziert"

# Owner (Tenant): Flag vor Env, dann Config, dann interaktiv (nur mit
# Terminal), dann bestehender Wert aus app.env, sonst default/Default.
if [ -n "$OWNER_SLUG_ENV" ]; then MTG_OWNER_SLUG="$OWNER_SLUG_ENV"; fi
if [ -n "$OWNER_DISPLAY_ENV" ]; then MTG_OWNER_DISPLAY_NAME="$OWNER_DISPLAY_ENV"; fi
if [ -n "$OWNER_SLUG_FLAG" ]; then MTG_OWNER_SLUG="$OWNER_SLUG_FLAG"; fi
if [ -n "$OWNER_DISPLAY_FLAG" ]; then MTG_OWNER_DISPLAY_NAME="$OWNER_DISPLAY_FLAG"; fi
prompt_owner "$MTG_ETC_DIR/app.env"
resolve_owner "$MTG_ETC_DIR/app.env"
ok "Owner (Tenant): ${MTG_OWNER_SLUG} (Anzeigename: ${MTG_OWNER_DISPLAY_NAME})"

# Passwort: entweder vorgegeben oder zufällig erzeugt (und EINMALIG gezeigt).
if [ -z "$PASSWORD" ]; then
  PASSWORD="$(gen_secret 24)"
  GEN_PASS=1
else
  GEN_PASS=0
fi

APP_ENV="$MTG_ETC_DIR/app.env"
[ -f "$APP_ENV" ] || die "app.env fehlt ($APP_ENV) — Installation unvollständig?"

# app.env: MTG_SYNC_USERNAME / MTG_SYNC_PASSWORD und die Owner-Werte
# ersetzen (idempotent: jede Zeile existiert danach genau einmal).
tmp_env="$(mktemp)"
awk -v u="$MTG_SYNC_USERNAME" -v p="$PASSWORD" \
    -v os="$MTG_OWNER_SLUG" -v od="$MTG_OWNER_DISPLAY_NAME" '
  /^MTG_SYNC_USERNAME=/ {print "MTG_SYNC_USERNAME=" u; next}
  /^MTG_SYNC_PASSWORD=/ {print "MTG_SYNC_PASSWORD=" p; next}
  /^MTG_OWNER_SLUG=/ {print "MTG_OWNER_SLUG=" os; next}
  /^MTG_OWNER_DISPLAY_NAME=/ {print "MTG_OWNER_DISPLAY_NAME=" od; next}
  {print}
' "$APP_ENV" >"$tmp_env"
if ! grep -q '^MTG_SYNC_USERNAME=' "$tmp_env"; then
  printf 'MTG_SYNC_USERNAME=%s\n' "$MTG_SYNC_USERNAME" >>"$tmp_env"
fi
if ! grep -q '^MTG_SYNC_PASSWORD=' "$tmp_env"; then
  printf 'MTG_SYNC_PASSWORD=%s\n' "$PASSWORD" >>"$tmp_env"
fi
if ! grep -q '^MTG_OWNER_SLUG=' "$tmp_env"; then
  printf 'MTG_OWNER_SLUG=%s\n' "$MTG_OWNER_SLUG" >>"$tmp_env"
fi
if ! grep -q '^MTG_OWNER_DISPLAY_NAME=' "$tmp_env"; then
  printf 'MTG_OWNER_DISPLAY_NAME=%s\n' "$MTG_OWNER_DISPLAY_NAME" >>"$tmp_env"
fi
install -m 0600 "$tmp_env" "$APP_ENV"
rm -f "$tmp_env"
ok "Admin-Credentials gesetzt: Benutzer=$MTG_SYNC_USERNAME, Owner=$MTG_OWNER_SLUG"

# Passwort zusätzlich in der Passwort-Datei ablegen (0600), damit ein
# späterer Service-Restart sie nicht verliert.
write_file "$MTG_ETC_DIR/sync.password" 0600 "$PASSWORD"

# Dienst neu starten, damit die neuen Credentials greifen.
if [ "${MTG_SANDBOX:-0}" = "1" ]; then
  ok "[sandbox] kein systemctl-Neustart"
else
  systemctl restart mtg-catalogue.service mtg-sync.service || warn "Neustart fehlgeschlagen"
fi

# Health-Check als Bestätigung.
if [ "${MTG_SANDBOX:-0}" = "1" ]; then
  ok "[sandbox] Health-Check übersprungen"
elif ! health_check "http://${MTG_BIND_ADDRESS}:${MTG_CATALOGUE_PORT}${MTG_HEALTH_PATH_CATALOGUE}" 15 2 "Katalog"; then
  die "Backend antwortet nicht — Admin-Einrichtung abgebrochen (Token bleibt gültig)"
fi

# ------------------------------------------------- Token entziehen
revoke_master_token "$MTG_MASTER_TOKEN_FILE"

if [ "$GEN_PASS" = "1" ]; then
  cat <<EOF

================================================================
  Admin angelegt. Passwort (einmalig — bitte jetzt sichern):

    Benutzer: $MTG_SYNC_USERNAME
    Passwort: $PASSWORD
    Owner:    $MTG_OWNER_SLUG (Anzeigename: $MTG_OWNER_DISPLAY_NAME)

  Der Master-Token ist ENTBOGEN. Ab jetzt läuft alles über den
  Admin-Login.
================================================================

EOF
else
  ok "Admin angelegt, Master-Token entzogen — das gesetzte Passwort bleibt gültig"
  ok "Owner (Tenant): ${MTG_OWNER_SLUG} (Anzeigename: ${MTG_OWNER_DISPLAY_NAME})"
fi
