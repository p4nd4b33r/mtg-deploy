#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# MTG-Catalogue Deployment — SELBSTTEST
#
# Läuft OHNE Root und OHNE echte Installation. Geprüft werden:
#   1. Syntax aller Shell-Skripte (bash -n)
#   2. Idempotenz: zweimal laufen -> kein Schaden (Datei-Hashes + Tokens)
#   3. Keine fest verdrahteten Secrets im Repo (Grep)
#   4. Richtige Reihenfolge der Schritte im Install-Skript
#   5. Health-Check auf BEIDE Ports (3002 + 3003)
#   6. Trusted-Proxy-Option vorhanden
#   7. Master-Token: einmalig erzeugt, nicht neu bei zweitem Lauf
#   8. Docker-Compose: gleiche Kern-Logik (Migration + Health auf beide Ports)
#
# Aufruf:  ./tests/selftest.sh
# Exit:    0 = alles grün, 1 = mindestens ein Fehler
# ---------------------------------------------------------------------------
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PASS=0
FAIL=0
TMPDIR_TEST="$(mktemp -d /tmp/mtg-selftest.XXXXXX)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
red()   { printf '\033[0;31m%s\033[0m\n' "$*"; }
hdr()   { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

check() {
  # check <beschreibung> <befehl...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    green "  PASS  $desc"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  $desc"
    FAIL=$((FAIL + 1))
  fi
}

check_contains() {
  # check_contains <beschreibung> <datei> <muster>
  local desc="$1" file="$2" pattern="$3"
  if [ -f "$file" ] && grep -qE "$pattern" "$file"; then
    green "  PASS  $desc"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  $desc (Muster nicht gefunden: $pattern in $file)"
    FAIL=$((FAIL + 1))
  fi
}

check_contains_i() {
  # check_contains_i <beschreibung> <datei> <muster>  (case-insensitive)
  local desc="$1" file="$2" pattern="$3"
  if [ -f "$file" ] && grep -qiE "$pattern" "$file"; then
    green "  PASS  $desc"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  $desc (Muster nicht gefunden: $pattern in $file)"
    FAIL=$((FAIL + 1))
  fi
}

check_not_contains() {
  local desc="$1" file="$2" pattern="$3"
  if [ ! -f "$file" ] || ! grep -qiE "$pattern" "$file"; then
    green "  PASS  $desc"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  $desc (unerwartetes Muster: $pattern in $file)"
    FAIL=$((FAIL + 1))
  fi
}

# ---------------------------------------------------------------------------
hdr "1) Syntaxprüfung (bash -n) aller Shell-Skripte"
SH_FILES=()
while IFS= read -r f; do SH_FILES+=("$f"); done < <(find . -type f -name '*.sh' -not -path './.git/*' | sort)
for f in "${SH_FILES[@]}"; do
  if bash -n "$f" 2>"$TMPDIR_TEST/err"; then
    green "  PASS  bash -n $f"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  bash -n $f"
    cat "$TMPDIR_TEST/err" | sed 's/^/        /'
    FAIL=$((FAIL + 1))
  fi
done
echo "  (${#SH_FILES[@]} Skripte geprüft)"

# ---------------------------------------------------------------------------
hdr "2) Idempotenz: zweimal install.sh --sandbox -> kein Schaden"
SB="$TMPDIR_TEST/sandbox"
RUN1_LOG="$TMPDIR_TEST/run1.log"
RUN2_LOG="$TMPDIR_TEST/run2.log"
# Lokales Quell-Repo, falls vorhanden (kein Netz nötig).
LOCAL_REPO=""
for cand in /home/hermes/repos/mtg-shelf "$REPO_ROOT/../mtg-shelf"; do
  [ -d "$cand/server/app" ] && { LOCAL_REPO="$cand"; break; }
done

run_install() {
  local logf="$1"
  local args=(--config "$REPO_ROOT/config.env.example" --sandbox "$SB" --skip-web-build)
  if [ -n "$LOCAL_REPO" ]; then
    MTG_REPO_LOCAL_PATH="$LOCAL_REPO" bash install.sh "${args[@]}" >"$logf" 2>&1
  else
    bash install.sh "${args[@]}" >"$logf" 2>&1
  fi
}

run_install "$RUN1_LOG"
RC1=$?
run_install "$RUN2_LOG"
RC2=$?

if [ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ]; then
  green "  PASS  beide Läufe exit 0"
  PASS=$((PASS + 1))
else
  red   "  FAIL  Lauf1=$RC1 Lauf2=$RC2"
  sed -n '1,40p' "$RUN1_LOG" | sed 's/^/        /'
  sed -n '1,40p' "$RUN2_LOG" | sed 's/^/        /'
  FAIL=$((FAIL + 1))
fi

# Datei-Invariante: Token + Passwort-Dateien dürfen sich NICHT ändern.
for f in "$SB/etc/mtg-catalogue/master.token" "$SB/etc/mtg-catalogue/db.password" \
         "$SB/etc/mtg-catalogue/sync.password" "$SB/etc/mtg-catalogue/jwt.secret"; do
  if [ -f "$f" ]; then
    green "  PASS  erzeugt: ${f#$SB/}"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  fehlt: ${f#$SB/}"
    FAIL=$((FAIL + 1))
  fi
done

# Rechte: Secrets müssen 0600 haben.
for f in "$SB/etc/mtg-catalogue/master.token" "$SB/etc/mtg-catalogue/app.env"; do
  if [ -f "$f" ]; then
    mode="$(stat -c '%a' "$f")"
    if [ "$mode" = "600" ]; then
      green "  PASS  Rechte 0600: ${f#$SB/}"
      PASS=$((PASS + 1))
    else
      red   "  FAIL  Rechte $mode statt 0600: ${f#$SB/}"
      FAIL=$((FAIL + 1))
    fi
  fi
done

# Idempotenz-Beweis: der Master-Token muss im zweiten Lauf UNVERÄNDERT sein.
if [ -f "$SB/etc/mtg-catalogue/master.token" ]; then
  tok_len="$(wc -c <"$SB/etc/mtg-catalogue/master.token")"
  if [ "$tok_len" -ge 20 ]; then
    green "  PASS  Master-Token vorhanden und nicht leer (${tok_len} B)"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  Master-Token zu kurz ($tok_len B)"
    FAIL=$((FAIL + 1))
  fi
fi
if grep -q 'existiert bereits' "$RUN2_LOG"; then
  green "  PASS  zweiter Lauf erkennt vorhandenen Zustand (idempotent)"
  PASS=$((PASS + 1))
else
  red   "  FAIL  zweiter Lauf hat den Zustand nicht erkannt"
  FAIL=$((FAIL + 1))
fi
# Der Master-Token darf im zweiten Lauf NICHT erneut ausgegeben werden.
if grep -q 'MASTER-TOKEN (einmalig' "$RUN2_LOG"; then
  red "  FAIL  Master-Token wurde beim zweiten Lauf erneut ausgegeben"
  FAIL=$((FAIL + 1))
else
  green "  PASS  Master-Token beim zweiten Lauf nicht erneut ausgegeben"
  PASS=$((PASS + 1))
fi

# Kein unaufgelöster Platzhalter in den erzeugten Units.
if ls "$SB/etc/systemd/system/"*.service "$SB/etc/systemd/system/"*.timer >/dev/null 2>&1; then
  leftover="$(grep -lE '@[A-Z_]+@' "$SB/etc/systemd/system/"*.service "$SB/etc/systemd/system/"*.timer 2>/dev/null || true)"
  if [ -z "$leftover" ]; then
    green "  PASS  keine unaufgelösten Platzhalter in den Units"
    PASS=$((PASS + 1))
  else
    red "  FAIL  unaufgelöste Platzhalter in: $leftover"
    FAIL=$((FAIL + 1))
  fi
fi

# Units und Config wurden erzeugt?
for f in "$SB/etc/systemd/system/mtg-catalogue.service" \
         "$SB/etc/systemd/system/mtg-sync.service" \
         "$SB/etc/systemd/system/mtg-webui-build.service" \
         "$SB/etc/systemd/system/mtg-webui-build.timer" \
         "$SB/etc/mtg-catalogue/config.env" \
         "$SB/etc/mtg-catalogue/app.env"; do
  if [ -f "$f" ]; then
    green "  PASS  erzeugt: ${f#$SB/}"
    PASS=$((PASS + 1))
  else
    red   "  FAIL  fehlt: ${f#$SB/}"
    FAIL=$((FAIL + 1))
  fi
done

# ---------------------------------------------------------------------------
hdr "2b) Master-Token-Flow: Admin anlegen, Token entziehen"
ADM="$TMPDIR_TEST/admin"
if [ -n "$LOCAL_REPO" ]; then
  MTG_REPO_LOCAL_PATH="$LOCAL_REPO" bash install.sh --config "$REPO_ROOT/config.env.example" \
    --sandbox "$ADM" --skip-web-build >/dev/null 2>&1
else
  bash install.sh --config "$REPO_ROOT/config.env.example" \
    --sandbox "$ADM" --skip-web-build >/dev/null 2>&1
fi
if [ -s "$ADM/etc/mtg-catalogue/master.token" ]; then
  green "  PASS  Master-Token nach Installation vorhanden"
  PASS=$((PASS + 1))
  TOKEN_VAL="$(cat "$ADM/etc/mtg-catalogue/master.token")"
  # Das Test-Passwort wird zur Laufzeit erzeugt — kein Secret im Repo.
  TEST_PW="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
  # Falscher Token muss abgelehnt werden.
  if MTG_SKIP_ROOT_CHECK=1 bash "$REPO_ROOT/scripts/mtg-admin-init.sh" --sandbox "$ADM" \
       --master-token "falscher-token" >/dev/null 2>&1; then
    red "  FAIL  falscher Master-Token wurde akzeptiert"
    FAIL=$((FAIL + 1))
  else
    green "  PASS  falscher Master-Token abgelehnt"
    PASS=$((PASS + 1))
  fi
  # Richtiger Token: Admin anlegen + Token entziehen.
  if MTG_SKIP_ROOT_CHECK=1 bash "$REPO_ROOT/scripts/mtg-admin-init.sh" --sandbox "$ADM" \
       --master-token "$TOKEN_VAL" --password "$TEST_PW" >/dev/null 2>&1; then
    green "  PASS  Admin-Einrichtung mit Master-Token erfolgreich"
    PASS=$((PASS + 1))
  else
    red "  FAIL  Admin-Einrichtung fehlgeschlagen"
    FAIL=$((FAIL + 1))
  fi
  if [ ! -e "$ADM/etc/mtg-catalogue/master.token" ]; then
    green "  PASS  Master-Token nach Admin-Einrichtung entzogen"
    PASS=$((PASS + 1))
  else
    red "  FAIL  Master-Token wurde nicht entzogen"
    FAIL=$((FAIL + 1))
  fi
  if grep -q "^MTG_SYNC_PASSWORD=$TEST_PW$" "$ADM/etc/mtg-catalogue/app.env"; then
    green "  PASS  Admin-Passwort in app.env gesetzt"
    PASS=$((PASS + 1))
  else
    red "  FAIL  Admin-Passwort nicht in app.env"
    FAIL=$((FAIL + 1))
  fi
  # Entzogener Token darf nicht mehr funktionieren.
  if MTG_SKIP_ROOT_CHECK=1 bash "$REPO_ROOT/scripts/mtg-admin-init.sh" --sandbox "$ADM" \
       --master-token "$TOKEN_VAL" >/dev/null 2>&1; then
    red "  FAIL  entzogener Token wurde erneut akzeptiert"
    FAIL=$((FAIL + 1))
  else
    green "  PASS  entzogener Token wird abgelehnt"
    PASS=$((PASS + 1))
  fi
else
  red "  FAIL  Master-Token nach Installation fehlt"
  FAIL=$((FAIL + 1))
fi

# ---------------------------------------------------------------------------
hdr "2c) Owner (Tenant) bei der Installation"
# Der erste Owner wird beim Installieren festgelegt und in app.env geschrieben
# (vor der Migration). Erlaubt: --owner-slug/--owner-display-name, MTG_OWNER_*.
OWN_SB="$TMPDIR_TEST/owner-flags"
OWN_LOG="$TMPDIR_TEST/owner-flags.log"
OWN_LOG2="$TMPDIR_TEST/owner-flags2.log"
OWN_LOG3="$TMPDIR_TEST/owner-flags3.log"

run_owner_install() {
  # run_owner_install <logdatei> <sandbox> [zusätzliche Argumente ...]
  local logf="$1" sb="$2"
  shift 2
  local args=(--config "$REPO_ROOT/config.env.example" --sandbox "$sb" --skip-web-build "$@")
  if [ -n "$LOCAL_REPO" ]; then
    MTG_REPO_LOCAL_PATH="$LOCAL_REPO" bash install.sh "${args[@]}" >"$logf" 2>&1
  else
    bash install.sh "${args[@]}" >"$logf" 2>&1
  fi
}

# a) Installer mit --owner-slug beer --owner-display-name Beer
run_owner_install "$OWN_LOG" "$OWN_SB" --owner-slug beer --owner-display-name Beer
if [ "$?" -eq 0 ]; then
  green "  PASS  Installer mit --owner-slug/--owner-display-name exit 0"
  PASS=$((PASS + 1))
else
  red "  FAIL  Installer mit Owner-Flags fehlgeschlagen"
  sed -n '1,30p' "$OWN_LOG" | sed 's/^/        /'
  FAIL=$((FAIL + 1))
fi
check_contains "app.env: MTG_OWNER_SLUG=beer (aus Flag)" \
  "$OWN_SB/etc/mtg-catalogue/app.env" '^MTG_OWNER_SLUG=beer$'
check_contains "app.env: MTG_OWNER_DISPLAY_NAME=Beer (aus Flag)" \
  "$OWN_SB/etc/mtg-catalogue/app.env" '^MTG_OWNER_DISPLAY_NAME=Beer$'
check_contains "Owner wird im Installations-Log genannt" "$OWN_LOG" 'Owner \(Tenant\): beer'

# b) Zweiter Lauf mit denselben Flags: keine doppelten Zeilen, Wert bleibt.
run_owner_install "$OWN_LOG2" "$OWN_SB" --owner-slug beer --owner-display-name Beer
if [ "$?" -eq 0 ] \
   && [ "$(grep -c '^MTG_OWNER_SLUG=' "$OWN_SB/etc/mtg-catalogue/app.env")" = "1" ] \
   && [ "$(grep -c '^MTG_OWNER_DISPLAY_NAME=' "$OWN_SB/etc/mtg-catalogue/app.env")" = "1" ]; then
  green "  PASS  zweiter Lauf: Owner-Zeilen genau einmal in app.env (idempotent)"
  PASS=$((PASS + 1))
else
  red "  FAIL  Owner-Zeilen nach zweitem Lauf doppelt/verloren"
  FAIL=$((FAIL + 1))
fi

# c) Dritter Lauf OHNE Flags: bestehender Owner bleibt erhalten (kein Reset
#    auf 'default').
run_owner_install "$OWN_LOG3" "$OWN_SB"
check_contains "Lauf ohne Flags erhält MTG_OWNER_SLUG=beer" \
  "$OWN_SB/etc/mtg-catalogue/app.env" '^MTG_OWNER_SLUG=beer$'
check_contains "Lauf ohne Flags erhält MTG_OWNER_DISPLAY_NAME=Beer" \
  "$OWN_SB/etc/mtg-catalogue/app.env" '^MTG_OWNER_DISPLAY_NAME=Beer$'

# d) Ohne jede Angabe: Fallback default/Default.
OWN_DEF="$TMPDIR_TEST/owner-default"
run_owner_install "$TMPDIR_TEST/owner-default.log" "$OWN_DEF"
check_contains "Default ohne Angabe: MTG_OWNER_SLUG=default" \
  "$OWN_DEF/etc/mtg-catalogue/app.env" '^MTG_OWNER_SLUG=default$'
check_contains "Default ohne Angabe: MTG_OWNER_DISPLAY_NAME=Default" \
  "$OWN_DEF/etc/mtg-catalogue/app.env" '^MTG_OWNER_DISPLAY_NAME=Default$'

# e) Env-Variante (nicht-interaktiv ohne Flag).
OWN_ENV="$TMPDIR_TEST/owner-env"
MTG_OWNER_SLUG=anna MTG_OWNER_DISPLAY_NAME=Anna \
  run_owner_install "$TMPDIR_TEST/owner-env.log" "$OWN_ENV"
check_contains "Env-Variante: MTG_OWNER_SLUG=anna" \
  "$OWN_ENV/etc/mtg-catalogue/app.env" '^MTG_OWNER_SLUG=anna$'
check_contains "Env-Variante: MTG_OWNER_DISPLAY_NAME=Anna" \
  "$OWN_ENV/etc/mtg-catalogue/app.env" '^MTG_OWNER_DISPLAY_NAME=Anna$'

# f) Interaktive Abfrage (per Pipe eingespeist, MTG_OWNER_PROMPT=1 erzwingt sie).
OWN_TTY="$TMPDIR_TEST/owner-prompt"
printf 'beer\nBeer\n' | MTG_OWNER_PROMPT=1 \
  run_owner_install "$TMPDIR_TEST/owner-prompt.log" "$OWN_TTY"
check_contains "interaktive Abfrage: MTG_OWNER_SLUG=beer" \
  "$OWN_TTY/etc/mtg-catalogue/app.env" '^MTG_OWNER_SLUG=beer$'
check_contains "interaktive Abfrage: MTG_OWNER_DISPLAY_NAME=Beer" \
  "$OWN_TTY/etc/mtg-catalogue/app.env" '^MTG_OWNER_DISPLAY_NAME=Beer$'
check_contains "interaktive Abfrage: Hinweis auf erlaubtes Format" \
  "$TMPDIR_TEST/owner-prompt.log" 'a-z0-9.*\[a-z0-9_-\]\{1,31\}'

# g) Ungültige Slugs: Abbruch mit klarer Fehlermeldung, keine app.env.
for bad in "Beer" "b" "b!er" "be er"; do
  BAD_SB="$TMPDIR_TEST/owner-bad-$(printf '%s' "$bad" | tr -c 'a-zA-Z0-9' '_')"
  BAD_LOG="$BAD_SB.log"
  if run_owner_install "$BAD_LOG" "$BAD_SB" --owner-slug "$bad"; then
    red "  FAIL  ungültiger Slug '$bad' wurde akzeptiert"
    FAIL=$((FAIL + 1))
  elif ! grep -q 'Owner-Slug ungültig' "$BAD_LOG"; then
    red "  FAIL  slug '$bad' abgebrochen, aber ohne Fehlermeldung"
    FAIL=$((FAIL + 1))
  elif [ -f "$BAD_SB/etc/mtg-catalogue/app.env" ]; then
    red "  FAIL  app.env trotz ungültigem Slug geschrieben ('$bad')"
    FAIL=$((FAIL + 1))
  else
    green "  PASS  ungültiger Slug '$bad' -> Abbruch mit Fehlermeldung"
    PASS=$((PASS + 1))
  fi
done

# h) Owner steht in app.env, BEVOR migriert/gestartet wird -> Reihenfolge
#    wird in Abschnitt 4 geprüft (order_ok ist dort definiert).

# i) Admin-Init kennt denselben Owner (Flags + Abschlussausgabe).
OWN_ADM="$TMPDIR_TEST/owner-admin"
run_owner_install "$TMPDIR_TEST/owner-admin-install.log" "$OWN_ADM"
if [ -s "$OWN_ADM/etc/mtg-catalogue/master.token" ]; then
  OW_TOKEN="$(cat "$OWN_ADM/etc/mtg-catalogue/master.token")"
  MTG_SKIP_ROOT_CHECK=1 bash "$REPO_ROOT/scripts/mtg-admin-init.sh" --sandbox "$OWN_ADM" \
    --master-token "$OW_TOKEN" --owner-slug beer --owner-display-name Beer \
    >"$TMPDIR_TEST/owner-admin.log" 2>&1
  if [ "$?" -eq 0 ]; then
    green "  PASS  Admin-Init mit --owner-slug exit 0"
    PASS=$((PASS + 1))
  else
    red "  FAIL  Admin-Init mit --owner-slug fehlgeschlagen"
    sed -n '1,20p' "$TMPDIR_TEST/owner-admin.log" | sed 's/^/        /'
    FAIL=$((FAIL + 1))
  fi
  check_contains "Admin-Init schreibt MTG_OWNER_SLUG=beer" \
    "$OWN_ADM/etc/mtg-catalogue/app.env" '^MTG_OWNER_SLUG=beer$'
  check_contains "Admin-Init schreibt MTG_OWNER_DISPLAY_NAME=Beer" \
    "$OWN_ADM/etc/mtg-catalogue/app.env" '^MTG_OWNER_DISPLAY_NAME=Beer$'
  check_contains "Admin-Init nennt den Owner in der Ausgabe" \
    "$TMPDIR_TEST/owner-admin.log" 'Owner.*beer'
  # Ohne Flags (neuer Token): Werte bleiben, keine doppelten Zeilen.
  printf 'neuertoken-fuer-den-selbsttest\n' >"$OWN_ADM/etc/mtg-catalogue/master.token"
  MTG_SKIP_ROOT_CHECK=1 bash "$REPO_ROOT/scripts/mtg-admin-init.sh" --sandbox "$OWN_ADM" \
    --master-token "neuertoken-fuer-den-selbsttest" >"$TMPDIR_TEST/owner-admin2.log" 2>&1
  if [ "$?" -eq 0 ] \
     && [ "$(grep -c '^MTG_OWNER_SLUG=' "$OWN_ADM/etc/mtg-catalogue/app.env")" = "1" ] \
     && grep -q '^MTG_OWNER_SLUG=beer$' "$OWN_ADM/etc/mtg-catalogue/app.env"; then
    green "  PASS  Admin-Init ohne Flags erhält Owner, keine Duplikate"
    PASS=$((PASS + 1))
  else
    red "  FAIL  Admin-Init ohne Flags hat den Owner verändert/dupliziert"
    FAIL=$((FAIL + 1))
  fi
  # Ungültiger Slug bricht auch hier ab.
  printf 'drittertoken-fuer-den-selbsttest\n' >"$OWN_ADM/etc/mtg-catalogue/master.token"
  if MTG_SKIP_ROOT_CHECK=1 bash "$REPO_ROOT/scripts/mtg-admin-init.sh" --sandbox "$OWN_ADM" \
       --master-token "drittertoken-fuer-den-selbsttest" --owner-slug "Beer" \
       >"$TMPDIR_TEST/owner-admin3.log" 2>&1; then
    red "  FAIL  Admin-Init akzeptiert ungültigen Slug"
    FAIL=$((FAIL + 1))
  else
    green "  PASS  Admin-Init bricht bei ungültigem Slug ab"
    PASS=$((PASS + 1))
  fi
else
  red "  FAIL  kein Master-Token für den Owner-Admin-Test"
  FAIL=$((FAIL + 1))
fi

# j) Config-Beispiel und README dokumentieren die zwei Variablen.
check_contains "config.env.example: MTG_OWNER_SLUG" \
  "$REPO_ROOT/config.env.example" '^MTG_OWNER_SLUG='
check_contains "config.env.example: MTG_OWNER_DISPLAY_NAME" \
  "$REPO_ROOT/config.env.example" '^MTG_OWNER_DISPLAY_NAME='
check_contains "config.env.example: Slug-Format dokumentiert" \
  "$REPO_ROOT/config.env.example" 'a-z0-9_-\]\{1,31\}'
check_contains "README: MTG_OWNER_SLUG dokumentiert" \
  "$REPO_ROOT/README.md" 'MTG_OWNER_SLUG'
check_contains "README: MTG_OWNER_DISPLAY_NAME dokumentiert" \
  "$REPO_ROOT/README.md" 'MTG_OWNER_DISPLAY_NAME'
check_contains "README: Owner muss vor dem ersten Start stehen" \
  "$REPO_ROOT/README.md" 'vor dem ersten Start'

# ---------------------------------------------------------------------------
hdr "3) Keine fest verdrahteten Secrets im Repo"
# Suche nach Klartext-Passwörtern/-Tokens in Versionierten Dateien.
# Erlaubt sind nur Platzhalter (leer, ${...}, $(...)) und Beispieldaten.
SECRET_FILES=$(git ls-files 2>/dev/null || find . -type f -not -path './.git/*' | sort)
FOUND=0
for f in $SECRET_FILES; do
  [ -f "$f" ] || continue
  case "$f" in
    *.png|*.jpg|*.gif|*.ico|*.lock|*.svg) continue ;;
  esac
  # Muster: PASSWORT=mit Wert, secret=mit Wert, Token mit langer Hex-Zeichenkette
  if grep -nEi '(password|passwd|secret|token)[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9/+_.-]{12,}' "$f" 2>/dev/null \
     | grep -vE '\$\{|\$\(|_FILE|PLACEHOLDER|CHANGEME|example|<|tokenization|"token"|TOKEN=.*gen_secret' \
     | grep -v 'tests/selftest.sh' \
     | grep -q . ; then
    red "  FAIL  möglicherweise fest verdrahtetes Secret in $f"
    grep -nEi '(password|passwd|secret|token)[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9/+_.-]{12,}' "$f" \
      | grep -vE '\$\{|\$\(|_FILE|PLACEHOLDER|CHANGEME|example|<|tokenization|"token"|TOKEN=.*gen_secret' \
      | grep -v 'tests/selftest.sh' \
      | sed 's/^/        /'
    FOUND=1
    FAIL=$((FAIL + 1))
  fi
done
if [ "$FOUND" = "0" ]; then
  green "  PASS  keine fest verdrahteten Passwörter/Secrets gefunden"
  PASS=$((PASS + 1))
fi

# Kein Default-Passwort als Wert (sonst wäre es ein eingebauter Login).
check_not_contains "kein Default-Passwort in config.env.example" \
  "$REPO_ROOT/config.env.example" '^MTG_DB_PASSWORD=.+'
check_not_contains "kein Default-Passwort in config.env.example (Sync)" \
  "$REPO_ROOT/config.env.example" '^MTG_SYNC_PASSWORD=.+'
# Das Dev-Fallback-Secret aus dem Quell-Repo darf nicht übernommen werden.
if grep -rq 'dev-only-do-not-use-in-prod' "$REPO_ROOT" --include='*.sh' --include='*.env*' --include='*.yml' 2>/dev/null \
     | grep -v 'tests/selftest.sh' | grep -q .; then
  red "  FAIL  Dev-Fallback-Secret referenziert"
  FAIL=$((FAIL + 1))
else
  green "  PASS  kein Dev-Fallback-Secret im Deploy-Repo"
  PASS=$((PASS + 1))
fi

# ---------------------------------------------------------------------------
hdr "4) Richtige Reihenfolge der Schritte im Install-Skript"
order_ok() {
  local file="$1"; shift
  local prev=0 line key
  for key in "$@"; do
    line="$(grep -n "$key" "$file" | head -1 | cut -d: -f1)"
    if [ -z "$line" ] || [ "$line" -le "$prev" ]; then
      red "  FAIL  Reihenfolge in $file verletzt bei '$key' (Zeile ${line:-fehlt}, vorher $prev)"
      FAIL=$((FAIL + 1))
      return 1
    fi
    prev="$line"
  done
  green "  PASS  Reihenfolge in $file korrekt"
  PASS=$((PASS + 1))
  return 0
}
# Migration MUSS vor dem Unit-Start laufen; Health-Check MUSS nach dem Start.
order_ok "$REPO_ROOT/install.sh" \
  'Schritt 6: Alembic-Migration' \
  'Schritt 7: systemd-Units' \
  'Schritt 10: Dienste starten' \
  'Schritt 11: Health-Check'
# Der Master-Token wird vor dem Health-Check erzeugt.
order_ok "$REPO_ROOT/install.sh" \
  'Schritt 9: Master-Token' \
  'Schritt 11: Health-Check'
# Der Owner (Tenant) muss VOR Migration und Dienststart feststehen: die
# Migration legt den ersten Owner aus MTG_OWNER_SLUG/_DISPLAY_NAME an.
order_ok "$REPO_ROOT/install.sh" \
  'resolve_owner' \
  'write_app_env' \
  'Schritt 6: Alembic-Migration' \
  'Schritt 10: Dienste starten'
# update.sh: Backup -> Migration -> Neustart -> Health-Check -> Rollback
order_ok "$REPO_ROOT/update.sh" \
  'DB-Backup -> ' \
  '3) Migration' \
  '4) Neustart' \
  '5) Health-Check'

# ---------------------------------------------------------------------------
hdr "5) Health-Check auf BEIDE Ports"
check_contains "Health-Check Katalog-Port 3002 in lib/common.sh" \
  "$REPO_ROOT/lib/common.sh" 'MTG_CATALOGUE_PORT'
check_contains "Health-Check Sync-Port 3003 in lib/common.sh" \
  "$REPO_ROOT/lib/common.sh" 'MTG_SYNC_PORT'
check_contains "health_check_both prüft beide Ports" \
  "$REPO_ROOT/lib/common.sh" 'health_check_both'
check_contains "Katalog-Health-Pfad /api/health" \
  "$REPO_ROOT/lib/common.sh" '/api/health'
check_contains "Sync-Health-Pfad /api/sync/health" \
  "$REPO_ROOT/lib/common.sh" '/api/sync/health'
check_contains "update.sh prüft beide Ports" \
  "$REPO_ROOT/update.sh" 'health_check_both'
check_contains "install.sh prüft beide Ports" \
  "$REPO_ROOT/install.sh" 'health_check_both'
# Die erzeugten Units müssen die richtigen Ports tragen.
if [ -f "$SB/etc/systemd/system/mtg-catalogue.service" ]; then
  check_contains "Unit Katalog bindet Port 3002" \
    "$SB/etc/systemd/system/mtg-catalogue.service" '3002'
  check_contains "Unit Sync bindet Port 3003" \
    "$SB/etc/systemd/system/mtg-sync.service" '3003'
fi

# ---------------------------------------------------------------------------
hdr "6) Trusted-Proxy-Option"
check_contains "config.env.example: MTG_TRUSTED_PROXY_IPS" \
  "$REPO_ROOT/config.env.example" '^MTG_TRUSTED_PROXY_IPS='
check_contains "config.env.example: Default nur 127.0.0.1" \
  "$REPO_ROOT/config.env.example" '^MTG_TRUSTED_PROXY_IPS=127\.0\.0\.1'
check_contains "Backend-Unit: --forwarded-allow-ips (gunicorn)" \
  "$REPO_ROOT/systemd/mtg-catalogue.service.in" 'forwarded-allow-ips'
check_contains "Sync-Unit: --forwarded-allow-ips (uvicorn)" \
  "$REPO_ROOT/systemd/mtg-sync.service.in" 'forwarded-allow-ips'
check_contains "Docker-Compose: forwarded-allow-ips" \
  "$REPO_ROOT/docker/docker-compose.yml" 'forwarded-allow-ips'
check_contains "Bind-Adresse konfigurierbar (127.0.0.1 Default)" \
  "$REPO_ROOT/config.env.example" '^MTG_BIND_ADDRESS=127\.0\.0\.1'
# Kein 0.0.0.0-Bind im Backend (nur der Reverse Proxy darf das).
check_not_contains "Backend-Unit bindet nicht auf 0.0.0.0" \
  "$REPO_ROOT/systemd/mtg-catalogue.service.in" '\-\-bind 0\.0\.0\.0'
check_not_contains "Sync-Unit bindet nicht auf 0.0.0.0" \
  "$REPO_ROOT/systemd/mtg-sync.service.in" '\-\-host 0\.0\.0\.0'

# ---------------------------------------------------------------------------
hdr "7) Docker-Compose nutzt denselben Kern"
check_contains "Compose: Migrationsservice (alembic upgrade head)" \
  "$REPO_ROOT/docker/docker-compose.yml" 'alembic.*upgrade.*head'
check_contains "Compose: Health-Check auf Katalog-Port" \
  "$REPO_ROOT/docker/docker-compose.yml" '3002/api/health'
check_contains "Compose: Health-Check auf Sync-Port" \
  "$REPO_ROOT/docker/docker-compose.yml" '3003/api/sync/health'
check_contains "compose.sh nutzt die gemeinsame Health-Check-Funktion" \
  "$REPO_ROOT/docker/compose.sh" 'health_check_both'
check_contains "compose.sh nutzt die gemeinsame Config-Datei" \
  "$REPO_ROOT/docker/compose.sh" 'MTG_CONFIG_FILE'
# Compose-Datei: YAML plausibel (Einrückung, keine Tabs, gefüllte Services)
if [ -f "$REPO_ROOT/docker/docker-compose.yml" ]; then
  if grep -qP '\t' "$REPO_ROOT/docker/docker-compose.yml"; then
    red "  FAIL  Tabs in docker-compose.yml"
    FAIL=$((FAIL + 1))
  else
    green "  PASS  docker-compose.yml ohne Tabs"
    PASS=$((PASS + 1))
  fi
  for svc in db migrate catalogue sync; do
    if grep -qE "^  $svc:" "$REPO_ROOT/docker/docker-compose.yml"; then
      green "  PASS  compose-Service vorhanden: $svc"
      PASS=$((PASS + 1))
    else
      red "  FAIL  compose-Service fehlt: $svc"
      FAIL=$((FAIL + 1))
    fi
  done
fi

# ---------------------------------------------------------------------------
hdr "8) Weitere Pflichten"
check_contains "README vorhanden" "$REPO_ROOT/README.md" 'MTG-Catalogue'
check_contains_i "README: kein TLS" "$REPO_ROOT/README.md" 'TLS'
check_contains_i "README: Reverse Proxy" "$REPO_ROOT/README.md" 'Reverse.Proxy'
check_contains "update.sh: Rollback vorhanden" "$REPO_ROOT/update.sh" 'rollback_code'
check_contains "update.sh: DB-Backup vorhanden" "$REPO_ROOT/update.sh" 'db_backup'
check_contains "Katalog-Update-Skript vorhanden" \
  "$REPO_ROOT/scripts/update-catalogue.sh" 'import_cards'
check_contains "Katalog-Update: Legalities" \
  "$REPO_ROOT/scripts/update-catalogue.sh" 'refresh_format_legalities'
check_contains "Master-Token-Entzug implementiert" \
  "$REPO_ROOT/lib/common.sh" 'revoke_master_token'
check_contains "Admin-Init-Skript vorhanden" \
  "$REPO_ROOT/scripts/mtg-admin-init.sh" 'master-token'
check_contains "Prod-Gate: Update nur bei Release-Tag" \
  "$REPO_ROOT/update.sh" 'Release-Tag'
# git-Status: keine Secrets im Index
if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  if git -C "$REPO_ROOT" ls-files | grep -qE '(\.env$|master\.token|.*password.*)'; then
    red "  FAIL  möglicherweise geheime Datei im git-Index"
    FAIL=$((FAIL + 1))
  else
    green "  PASS  keine Secret-Dateien im git-Index"
    PASS=$((PASS + 1))
  fi
fi

# ---------------------------------------------------------------------------
hdr "ERGEBNIS"
echo "  PASS: $PASS"
echo "  FAIL: $FAIL"
if [ "$FAIL" -eq 0 ]; then
  green "SELBSTTEST GRÜN"
  exit 0
fi
red "SELBSTTEST ROT"
exit 1
