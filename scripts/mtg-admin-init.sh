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
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

TOKEN=""
PASSWORD=""
SANDBOX=""
while [ $# -gt 0 ]; do
  case "$1" in
    --master-token) TOKEN="${2:-}"; shift 2 ;;
    --password) PASSWORD="${2:-}"; shift 2 ;;
    --username) MTG_SYNC_USERNAME="${2:-}"; shift 2 ;;
    --sandbox) SANDBOX="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "Unbekannte Option: $1" ;;
  esac
done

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

# Passwort: entweder vorgegeben oder zufällig erzeugt (und EINMALIG gezeigt).
if [ -z "$PASSWORD" ]; then
  PASSWORD="$(gen_secret 24)"
  GEN_PASS=1
else
  GEN_PASS=0
fi

APP_ENV="$MTG_ETC_DIR/app.env"
[ -f "$APP_ENV" ] || die "app.env fehlt ($APP_ENV) — Installation unvollständig?"

# app.env: MTG_SYNC_USERNAME / MTG_SYNC_PASSWORD ersetzen (idempotent).
tmp_env="$(mktemp)"
awk -v u="$MTG_SYNC_USERNAME" -v p="$PASSWORD" '
  /^MTG_SYNC_USERNAME=/ {print "MTG_SYNC_USERNAME=" u; next}
  /^MTG_SYNC_PASSWORD=/ {print "MTG_SYNC_PASSWORD=" p; next}
  {print}
' "$APP_ENV" >"$tmp_env"
if ! grep -q '^MTG_SYNC_USERNAME=' "$tmp_env"; then
  printf 'MTG_SYNC_USERNAME=%s\nMTG_SYNC_PASSWORD=%s\n' "$MTG_SYNC_USERNAME" "$PASSWORD" >>"$tmp_env"
fi
install -m 0600 "$tmp_env" "$APP_ENV"
rm -f "$tmp_env"
ok "Admin-Credentials gesetzt: Benutzer=$MTG_SYNC_USERNAME"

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

  Der Master-Token ist ENTBOGEN. Ab jetzt läuft alles über den
  Admin-Login.
================================================================

EOF
else
  ok "Admin angelegt, Master-Token entzogen — das gesetzte Passwort bleibt gültig"
fi
