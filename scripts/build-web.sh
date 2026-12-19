#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue — Web-UI bauen (Vite) und nach $MTG_CLIENT_DIR/dist deployen
#
# Wird von install.sh und von der systemd-Unit mtg-webui-build.service
# aufgerufen. Idempotent: das dist/ wird atomar ersetzt.
# ---------------------------------------------------------------------------
set -euo pipefail

: "${MTG_REPO_DIR:=/opt/mtg-catalogue/repo}"
: "${MTG_CLIENT_DIR:=/opt/mtg-catalogue/app/client}"
WEB_DIR="${MTG_REPO_DIR}/web"

[ -f "$WEB_DIR/package.json" ] || { echo "web/package.json fehlt in $WEB_DIR" >&2; exit 1; }

cd "$WEB_DIR"
npm ci --include=dev --silent
npm run build

[ -d "$WEB_DIR/dist" ] || { echo "npm run build erzeugte kein dist/" >&2; exit 1; }

STAGE="${MTG_CLIENT_DIR}/.dist-stage"
rm -rf "$STAGE"
mkdir -p "$STAGE" "$MTG_CLIENT_DIR"
cp -a "$WEB_DIR/dist/." "$STAGE/"
if [ -d "${MTG_CLIENT_DIR}/dist" ]; then
  rm -rf "${MTG_CLIENT_DIR}/dist.old"
  mv "$MTG_CLIENT_DIR/dist" "$MTG_CLIENT_DIR/dist.old"
fi
mv "$STAGE" "$MTG_CLIENT_DIR/dist"
rm -rf "${MTG_CLIENT_DIR}/dist.old"
echo "Web-UI deployt: $MTG_CLIENT_DIR/dist"
