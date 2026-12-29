# MTG-Catalogue — Deployment

Installationsskript für den MTG-Catalogue-Server (Backend + Web-Frontend +
PostgreSQL) auf einem beliebigen Debian/Ubuntu-Host oder LXC.

**Zwei Wege, ein Kern (D5):**

| Weg | Default | Start-Mechanik |
|---|---|---|
| **nativ** | ja | PostgreSQL + venv + systemd |
| **Docker Compose** | Alternative | Container, gleiche Config-Datei, gleiche Migration, gleicher Health-Check |

Die gesamte Fachlogik (Konfiguration, Migrationen, Units, Health-Check,
Master-Token) liegt in `lib/common.sh` und wird von **beiden** Wegen
benutzt. Es gibt keine doppelte Logik — nur eine andere Start-Mechanik.

---

## Voraussetzungen

* Debian 11+ / Ubuntu 20.04+ (getestet auf Debian 13 „trixie")
* Root-Rechte (`sudo`)
* Internetzugang für `apt-get` und `git clone` (alternativ:
  `MTG_REPO_LOCAL_PATH` auf einen lokalen Checkout setzen)
* ca. 2 GB freier Plattenplatz (Python-venv, npm, Katalog-Datenbank)

**Nicht** nötig: Docker (nur für die Compose-Variante), ein vorhandener
Reverse Proxy (siehe unten).

---

## Aufruf

### 1. Konfiguration anlegen

```bash
cp config.env.example config.env
$EDITOR config.env          # Ports, Proxy, Trusted Proxies, Repo-Ref ...
```

`config.env.example` enthält **alle** Optionen mit Erklärung. Passwort-Felder
werden absichtlich **leer** gelassen — sie werden beim ersten Installationslauf
zufällig erzeugt.

### 2. Installieren (nativ, Default)

```bash
sudo ./install.sh --config ./config.env
```

Das Skript ist **idempotent**: ein zweiter Lauf überschreibt keine bereits
gesetzten Passwörter, erzeugt keinen neuen Master-Token und macht kein
`CREATE DATABASE` doppelt.

### 3. Admin anlegen (einmalig)

Beim ersten Lauf wird ein **Master-Token** erzeugt und **einmalig** ausgegeben
(Setup-Code-Charakter). Damit wird der erste Admin angelegt:

```bash
sudo /opt/mtg-catalogue/scripts/mtg-admin-init.sh --master-token <TOKEN>
```

Danach wird der Master-Token **entzogen** (Datei gelöscht). Ab jetzt läuft
alles über den Admin-Login.

### 3b. Owner (Tenant) festlegen

Der Datenbestand gehört einem **Owner** (Tenant). Der erste Owner wird
beim Installieren festgelegt — der Name ist **nicht** hartcodiert:

| Variable | Bedeutung | Format | Fallback |
|---|---|---|---|
| `MTG_OWNER_SLUG` | technischer Name des Owners | `^[a-z0-9][a-z0-9_-]{1,31}$` (2–32 Zeichen: Kleinbuchstaben, Ziffern, `_`, `-`), z. B. `beer` | `default` |
| `MTG_OWNER_DISPLAY_NAME` | Anzeigename, z. B. `Beer` | freier Text, max. 64 Zeichen; keine `"`, `'`, Backtick, `$`, `;`, `&`, `\|`, `<`, `>`, `=` | `Default`, bei eigenem Slug der Slug selbst |

Wege, den Owner zu setzen (in dieser Reihenfolge gilt):

1. Flag: `./install.sh --config ./config.env --owner-slug beer --owner-display-name Beer`
2. Env: `MTG_OWNER_SLUG=beer MTG_OWNER_DISPLAY_NAME=Beer ./install.sh --config ./config.env`
3. `config.env` (`MTG_OWNER_SLUG=` / `MTG_OWNER_DISPLAY_NAME=`)
4. interaktive Abfrage, wenn ein Terminal da ist und nichts vorgegeben wurde
5. bereits gesetzter Wert in `/etc/mtg-catalogue/app.env` (bleibt erhalten)
6. sonst `default` / `Default`

Ein **ungültiger Slug bricht die Installation mit Fehlermeldung ab.**

Die Werte landen in `/etc/mtg-catalogue/app.env` — und zwar **bevor**
migriert und der Dienst zum ersten Mal gestartet wird: die
Alembic-Migration legt den ersten Owner aus genau diesen zwei Werten an.
Deshalb gilt: **Slug vor dem ersten Start festlegen.** Ein späterer Lauf
ohne Flags überschreibt einen bestehenden Owner nicht (idempotent).

`scripts/mtg-admin-init.sh` kennt dieselben Flags/Env (`--owner-slug`,
`--owner-display-name`) und hält die Werte in `app.env` aktuell — genannt
werden sie auch in der Abschlussausgabe. Ein bereits angelegter Owner wird
dabei nicht umbenannt; der Slug ist sein Schlüssel.

### 4. Docker Compose (Alternative)

```bash
sudo ./install.sh --config ./config.env --method docker
# oder direkt:
sudo /etc/mtg-catalogue/config.env → docker/compose.sh up
```

`docker/compose.sh up|down|update|status` nutzt dieselbe `config.env`, führt
dieselbe Migration (`alembic upgrade head`) aus und macht denselben
Health-Check auf beide Ports.

---

## Was das Skript tut

1. **Systempakete**: `postgresql`, `postgresql-client`, `python3-venv`,
   `python3-pip`, `git`, `curl`, `rsync`, `nodejs`, `npm`.
2. **PostgreSQL**: legt Rolle `mtg` und Datenbank `mtg_catalogue` an
   (idempotent). Das Passwort wird erzeugt und in
   `/etc/mtg-catalogue/db.password` (0600) abgelegt.
3. **Quellcode**: klont `MTG_REPO_URL` und checkoutet `MTG_REPO_REF`
   (Branch oder Release-Tag). Alternativ `MTG_REPO_LOCAL_PATH`.
4. **venv**: legt `/opt/mtg-catalogue/venv` an, installiert das Paket
   `server/` aus dem Repo (`pip install -e`).
5. **Konfiguration**: kopiert die Config nach
   `/etc/mtg-catalogue/config.env` (0600) und erzeugt die Dienst-Environment
   `/etc/mtg-catalogue/app.env` (0600) mit DB-DSN, Sync-Credentials,
   Owner (`MTG_OWNER_SLUG` / `MTG_OWNER_DISPLAY_NAME`), JWT-Secret und
   Proxy-Hebeln.
6. **Migration**: `alembic upgrade head` (hartes Fehlschlagen, kein
   `|| true`).
7. **systemd-Units**: `mtg-catalogue.service` (3002, gunicorn),
   `mtg-sync.service` (3003, uvicorn), `mtg-webui-build.service` + `.timer`.
8. **Web-UI**: `npm ci && npm run build`, Ergebnis nach
   `/opt/mtg-catalogue/app/client/dist`.
9. **Master-Token**: erzeugt und **einmalig ausgegeben** (siehe oben).
10. **Start + Health-Check**: startet beide Dienste und prüft **3002 und
    3003** — erst wenn beide antworten, gilt die Installation als erfolgreich.
11. **Katalog-Import** (D8): lädt den kompletten Scryfall-Katalog
    (`oracle_cards`) in die Datenbank, damit die Apps **autark** nutzbar sind.

## Was das Skript NICHT tut

* **Kein TLS.** Das Backend richtet keine Zertifikate und kein HTTPS ein.
  HTTPS ist Sache des Reverse Proxy. Deshalb bindet das Backend per Default
  nur auf `127.0.0.1` (`MTG_BIND_ADDRESS`).
* **Keine App-Auslieferung.** Das Skript liefert Backend, Web-UI und
  Katalogdaten — **keine** iOS-/Android-App, keine Store-Veröffentlichung.
* **Kein Reverse-Proxy.** Kein nginx/Caddy/Traefik wird installiert oder
  konfiguriert. Wer einen Proxy betreibt, trägt dessen Adresse in
  `MTG_TRUSTED_PROXY_IPS` ein.
* **Keine fest verdrahteten Passwörter.** Kein Default-Admin, kein
  Default-DB-Passwort im Repo. Alle Secrets werden zur Laufzeit erzeugt.
* **Kein Rootless-Betrieb.** `sudo` ist nötig (systemd, Pakete, Postgres).
* **Keine Datenübernahme** von einem bestehenden Server — die Installation
  legt eine frische Datenbank an.

---

## Reverse Proxy & Trusted Proxies (D1/D1c)

Das Backend nimmt `X-Forwarded-For` **nur** von IPs in
`MTG_TRUSTED_PROXY_IPS` an (Default: `127.0.0.1`). Steht die Proxy-IP dort
nicht drin, ist die Client-IP für das Backend nicht fälschbar — aber der
Proxy verliert die Original-IP.

Beispiel nginx (auf demselben Host):

```nginx
location / {
    proxy_pass http://127.0.0.1:3002;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Real-IP $remote_addr;
}
```

Beispiel nginx (anderer Host, `10.10.50.5`):

```nginx
proxy_pass http://10.10.50.7:3002;
```

→ dann `MTG_TRUSTED_PROXY_IPS=10.10.50.5` setzen und den Dienst neu starten.

---

## Update (FD-Muster)

Muster: Family Dashboard, LXC 105 (`/opt/family-dashboard/update.sh`).

```bash
sudo /opt/mtg-catalogue/update.sh
```

Ablauf, harte Fehler ohne `|| true`:

```
1) DB-Backup      pg_dump → /var/backups/mtg-catalogue/pre-update-<ts>.sql.gz
2) Code holen     git checkout MTG_REPO_REF  (in prod NUR Release-Tags)
3) Migration      alembic upgrade head
4) Neustart       systemctl restart mtg-catalogue mtg-sync
5) Health-Check   3002 UND 3003 müssen antworten
6) Rollback       bei Fehler: alter Code, DB-Restore, Neustart, erneuter Check
```

In `prod` bricht `update.sh` ab, wenn `MTG_REPO_REF` kein Tag ist — ein
Update läuft nur bei einem Release-Tag. In `test` sind auch Branches erlaubt.

### Katalog & Legalities aktualisieren (D8)

```bash
sudo /opt/mtg-catalogue/scripts/update-catalogue.sh
```

Aktualisiert den Scryfall-Katalog (`import_cards`), die Format-Legalities
(`refresh_format_legalities`) und die Preise. Alle Jobs sind idempotent
(Upsert statt Insert).

---

## Backup & Restore

**Backup** (macht `update.sh` automatisch vor jedem Update):

```bash
sudo -u postgres pg_dump mtg_catalogue | gzip > /var/backups/mtg-catalogue/manual-$(date +%F).sql.gz
```

**Restore**:

```bash
gunzip -c /var/backups/mtg-catalogue/manual-2026-12-19.sql.gz \
  | sudo -u postgres psql mtg_catalogue
```

Ein Restore überschreibt den aktuellen Datenbestand — vorher sichern.

---

## Dateien auf dem Host

| Pfad | Inhalt |
|---|---|
| `/etc/mtg-catalogue/config.env` | Konfiguration (0600) |
| `/etc/mtg-catalogue/app.env` | Dienst-Environment: DSN, Credentials (0600) |
| `/etc/mtg-catalogue/master.token` | Master-Token — existiert nur bis zur Admin-Einrichtung (0600) |
| `/etc/mtg-catalogue/db.password` | DB-Passwort (0600) |
| `/etc/mtg-catalogue/sync.password` | Sync-/Admin-Passwort (0600) |
| `/etc/mtg-catalogue/jwt.secret` | JWT-Signing-Secret (0600) |
| `/opt/mtg-catalogue/app/src` | Server-Code (`app/`, `alembic/`) |
| `/opt/mtg-catalogue/app/client/dist` | gebaute Web-UI |
| `/opt/mtg-catalogue/venv` | Python-venv |
| `/opt/mtg-catalogue/repo` | Git-Checkout |
| `/opt/mtg-catalogue/update.sh` | Update-Pfad |
| `/opt/mtg-catalogue/scripts/` | Admin-Init, Katalog-Update, Web-Build |
| `/var/backups/mtg-catalogue/` | DB-Backups |
| `/var/log/mtg-catalogue/update.log` | Update-Log |

---

## Selbsttest

```bash
./tests/selftest.sh      # 77 Checks, ohne Root, ohne echte Installation
./tests/secret-scan.sh   # Secret-Scan des Repos, ohne externe Tools
```

`tests/selftest.sh` prüft:

1. Syntax aller Shell-Skripte (`bash -n`)
2. Idempotenz: `install.sh --sandbox` zweimal → kein Schaden; die Hashes von
   Master-Token, DB-Passwort, Sync-Passwort und JWT-Secret sind **identisch**;
   der Master-Token wird **nicht** erneut ausgegeben
3. Master-Token-Flow: falscher Token wird abgelehnt, richtiger Token legt den
   Admin an, Token wird danach **entzogen**, und der entzogene Token wird
   erneut abgelehnt
4. Keine fest verdrahteten Secrets im Repo (Grep über alle versionierten Datei)
5. Reihenfolge der Schritte (Migration vor Unit-Start, Health-Check danach;
   Backup → Migration → Neustart → Health-Check → Rollback in `update.sh`)
6. Health-Check auf **beide** Ports (3002 + 3003)
7. Trusted-Proxy-Option vorhanden und Bind auf `127.0.0.1`
8. Compose nutzt denselben Kern (Migration + beide Health-Checks)
9. Keine unaufgelösten `@PLATZHALTER@` in den erzeugten Units
10. Master-Token-Entzug, Katalog-Update, Admin-Init vorhanden

Exit-Code `0` = grün, `1` = rot.

### Sandbox-Modus

`install.sh --sandbox <dir>` legt alle Artefakte (Config, Env-Dateien, Units,
Deploy-Skripte) unter `<dir>` an, ohne Pakete, Postgres oder systemd zu
berühren. Damit lässt sich der Installationspfad ohne Root durchspielen.

`update.sh` und `scripts/mtg-admin-init.sh` akzeptieren für Testläufe
`MTG_SKIP_ROOT_CHECK=1` (nur mit Stub-Pfaden für `systemctl` sinnvoll).

---

## Repo-Struktur

```
config.env.example      alle Optionen, kommentiert
install.sh              Installationsskript (nativ, Default)
update.sh               Update nach FD-Muster (Backup → Migration → Restart → Health → Rollback)
lib/common.sh           GEMEINSAMER KERN: Config, Secrets, Migration, Health-Check, Master-Token
systemd/*.service.in    Unit-Templates (Platzhalter @PORT@, @BIND_ADDRESS@, …)
docker/docker-compose.yml   Compose-Variante (DB, migrate, catalogue, sync)
docker/Dockerfile       Backend-Image
docker/compose.sh       Compose-Steuerung (nutzt lib/common.sh)
scripts/mtg-admin-init.sh    Admin anlegen mit Master-Token, danach Token entziehen
scripts/update-catalogue.sh  Katalog + Legalities aktualisieren
scripts/build-web.sh          Web-UI bauen und deployen
tests/selftest.sh       Selbsttest (ohne Root, 77 Checks)
tests/secret-scan.sh    Secret-Scan des Repos (ohne externe Tools)
```

---

## Bekannte Grenzen

* Eine **echte** Installation (apt-get, Postgres-Rolle, systemd-Start,
  Alembic gegen eine echte DB, npm-Build) wurde in der Entwicklungsumgebung
  **nicht** durchgeführt: dort gibt es kein Root, kein systemd und kein
  Docker. Verifiziert sind:
  * `bash -n` auf allen Skripten (lokal + CI)
  * Selbsttest mit 77 Checks (lokal + CI)
  * Sandbox-Lauf von `install.sh` bis „Config, Env-Dateien und Units erzeugt",
    inklusive zweitem Lauf (Idempotenz per SHA256-Vergleich)
  * `update.sh` vollständig durchlaufen (Backup → Code → Migration → Restart →
    Health-Check auf **beide** Ports → Erfolg) mit gestubbtem `systemctl`
    und lokalen HTTP-Servern auf 3002/3003; der Rollback-Pfad wurde
    ebenfalls durchlaufen (Health-Check-Ausfall → Rollback + DB-Restore)
  * Master-Token-Flow vollständig (falscher Token abgelehnt, Admin angelegt,
    Token entzogen, entzogener Token abgelehnt)
  * Secret-Scan und CI-Lauf auf GitHub Actions (grün)
  * **Nicht** verifiziert: `apt-get`-Installation, `CREATE ROLE`/`CREATE
    DATABASE` gegen echtes Postgres, `alembic upgrade head` gegen eine echte
    DB, `npm ci && npm run build`, `docker compose build/up` (kein Docker
    verfügbar), `systemctl`-Start der Units.
* `MTG_REPO_REF` muss im Quell-Repo existieren; das Skript prüft das nicht
  vorab, sondern bricht mit klarer Meldung ab.
* Der Katalog-Import lädt ~30 MB von Scryfall und dauert je nach Anbindung
  einige Minuten.
* Der Sync-Server hat keine Benutzer-Tabelle (Service-Account-Login). Der
  „erste Admin“ ist deshalb der Service-Account `MTG_SYNC_USERNAME`; das
  Master-Token schützt genau diese Einrichtung.
