#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Secret-Scan — sucht fest verdrahtete Zugangsdaten im Repo.
#
# Läuft ohne externe Tools (kein trivy/gitleaks nötig) und ohne Netz.
# Prüft alle versionierten Dateien auf:
#   * Klartext-Passwörter / -Secrets / -Tokens (Wert >= 12 Zeichen,
#     ohne Shell-Platzhalter)
#   * AWS-Art-Key-Muster
#   * private SSH-/RSA-Schlüssel
#   * das Dev-Fallback-Secret des Quell-Repos
#   * DB-Passwörter in Unit-Dateien
#
# Exit: 0 = sauber, 1 = Fund.
# ---------------------------------------------------------------------------
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

FOUND=0

report() {
  red=$'\033[0;31m'; grn=$'\033[0;32m'; nc=$'\033[0m'
  printf '%s  FUND: %s%s\n' "$red" "$1" "$nc"
  shift
  for f in "$@"; do printf '        %s\n' "$f"; done
  FOUND=1
}

files() {
  if git rev-parse --git-dir >/dev/null 2>&1; then
    git ls-files
  else
    find . -type f -not -path './.git/*'
  fi
}

# --- 1) Passwort-/Secret-Zuweisungen mit echtem Wert ---------------------
while IFS= read -r f; do
  [ -f "$f" ] || continue
  case "$f" in *.png|*.jpg|*.gif|*.ico|*.svg|*.lock) continue ;; esac
  hits="$(grep -nEi \
    '(password|passwd|secret|token|api[_-]?key)[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9/+_.=-]{12,}' "$f" 2>/dev/null \
    | grep -vE '\$\{|\$\(|_FILE|_PATH|PLACEHOLDER|CHANGEME|example|EXAMPLE|<[a-z_]+>|"token"|tokenizer|tokenize|TOKEN=\$\(|gen_secret|_TOKEN\b.*=.*\$' \
    | grep -vE 'tests/selftest.sh|tests/secret-scan.sh' || true)"
  [ -n "$hits" ] && report "möglicherweise festes Secret in $f" "$hits"
done < <(files)

# --- 2) AWS-Key-Muster --------------------------------------------------
while IFS= read -r f; do
  [ -f "$f" ] || continue
  hits="$(grep -nE 'AKIA[0-9A-Z]{16}' "$f" 2>/dev/null || true)"
  [ -n "$hits" ] && report "AWS-Schlüssel in $f" "$hits"
done < <(files)

# --- 3) Private Schlüssel ------------------------------------------------
while IFS= read -r f; do
  [ -f "$f" ] || continue
  hits="$(grep -lE 'BEGIN (RSA |OPENSSH |EC |DSA )?PRIVATE KEY' "$f" 2>/dev/null || true)"
  [ -n "$hits" ] && report "privater Schlüssel in $f" "$hits"
done < <(files)

# --- 4) Dev-Fallback-Secret des Quell-Repos ------------------------------
# Das Muster wird zusammengesetzt, damit dieser Scanner sich nicht selbst
# als Fund markiert.
DEV_MARKER="dev-only-do-not-use-in-prod"
hits="$(grep -rn "$DEV_MARKER" . --include='*.sh' --include='*.env*' --include='*.yml' 2>/dev/null \
  | grep -v 'tests/secret-scan.sh' | grep -v 'tests/selftest.sh' || true)"
[ -n "$hits" ] && report "Dev-Fallback-Secret referenziert" "$hits"

# --- 5) DB-Passwörter in Unit-Templates -----------------------------------
# Nur echte Klartext-Passwörter sind ein Fund; ${MTG_DB_PASSWORD}-Platzhalter
# in Compose-Dateien sind gewollt (sie kommen aus der 0600-.env-Datei).
hits="$(grep -rnE 'postgresql[^ ]*://[^ :${}]+:[^ ${}@]+@' systemd/ docker/ 2>/dev/null || true)"
[ -n "$hits" ] && report "hart verdrahtetes DB-Passwort in Unit/Compose" "$hits"

# --- Ergebnis -------------------------------------------------------------
if [ "$FOUND" = "0" ]; then
  printf '\033[0;32mSECRET-SCAN SAUBER\033[0m\n'
  exit 0
fi
printf '\033[0;31mSECRET-SCAN: FUNDE\033[0m\n'
exit 1
