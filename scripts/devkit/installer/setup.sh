#!/usr/bin/env bash
# devkit-Installer: richtet eine Spring-Boot-Anwendung auf einem Linux-Rechner ein und hält sie aktuell.
# Liegt in jedem Release-Paket (./dev.sh release) und nach der Installation unter /opt/<app>/bin/setup.sh,
# erreichbar als Befehl `<app>`. Was die Anwendung ausmacht, steht in app.conf daneben (Vorlage und alle
# Einstellungen: scripts/devkit/README.de.md, Abschnitt „Installer“).
#
#   setup.sh install --domain <fqdn> [--hestia-user <u>]   Server: nginx-Site bzw. HestiaCP-Domain (TLS dort)
#   setup.sh install --standalone [--hostname <name>]      eigener Rechner, z.B. beim Kunden: installiert
#                    [--http-port 80] [--https-port 443]   nginx und MariaDB mit, HTTPS mit selbst signiertem
#                    [--cert <crt> --key <key>]            oder mitgegebenem Zertifikat, Firewall-Freigabe
#   setup.sh install ... --no-web                          ohne nginx (Anwendung nur auf 127.0.0.1)
#   setup.sh update [<paket.zip|verzeichnis>]              neue Version einspielen (ohne Angabe: dieses Paket)
#   setup.sh rollback                                      vorherige Version aktivieren
#   setup.sh status | version | config [--secrets]         Zustand, Version, Konfiguration (Geheimnisse maskiert)
#   setup.sh logs [-n <zeilen>] [--no-follow]              Log des Dienstes
#   setup.sh start | stop | restart                        Dienst steuern
#   setup.sh backup [--tag <tag>]                          sofort sichern (braucht den backup-agent)
#   setup.sh uninstall [--purge] [--yes]                   entfernen; --purge löscht auch Daten und Datenbank
#
# Aufbau auf dem Rechner:
#   /opt/<app>/releases/<version>/   Jar (und public_html) je Version     /opt/<app>/current → aktive Version
#   /opt/<app>/bin/                  dieses Skript, app.conf, hooks.sh, conf/
#   /opt/<app>/data/ …               Daten (DATA_DIRS), bleiben bei Updates
#   /etc/<app>/<app>.env             Konfiguration und Zugangsdaten (0600)   /etc/<app>/install.conf  Installationsart
#
# Nach jedem Start wird HEALTH_PATH abgefragt; antwortet nicht genau die neue Version, wird automatisch auf
# die vorherige zurückgestellt. Exit-Codes: 0 ok, 1 Fehler, 2 Env-Datei braucht noch Werte.
# Quelle: ProjectTemplate/scripts/devkit/installer/setup.sh – nicht im Projekt ändern.
set -euo pipefail
umask 022

step() { echo "==> $*"; }
info() { echo "    $*"; }
ok()   { echo "  ✓ $*"; }
warn() { echo "  ! $*" >&2; }
die()  { echo "  ✗ $*" >&2; exit 1; }

usage() { sed -n '2,/^# Aufbau/p' "$SELF" | sed '$d' | sed 's/^# \{0,1\}//'; }

SELF="$(readlink -f "$0")"
HERE="$(dirname "$SELF")"

# ---------------------------------------------------------------- app.conf

APP=""                        # Kurzname: Systembenutzer, Dienst, /opt/<app>, Befehl
APP_NAME=""                   # Anzeigename
FIRST_PORT=8100               # erster Port, ab dem für die Anwendung ein freier gesucht wird (nur 127.0.0.1)
PORT_KEY=SERVER_PORT          # Env-Variable für den Port
BASE_URL_KEY=APP_BASE_URL     # Env-Variable für die öffentliche Adresse (leer: keine)
JAVA_MIN=17
JAVA_OPTS_DEFAULT="-Xmx384m"  # in der Env-Datei mit JAVA_OPTS überschreibbar
SPRING_PROFILES=prod          # --spring.profiles.active (leer: keins)
JAR_ARGS=""                   # weitere Argumente für die Anwendung
HEALTH_PATH=/api/version      # muss {"version":"<version>"} liefern; HEALTH_VERSION=0: nur HTTP 2xx
HEALTH_VERSION=1
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}
WEB=static                    # static: nginx liefert public_html aus, PROXY_PATHS gehen an die Anwendung
                              # proxy:  alles geht an die Anwendung (Oberfläche im Jar)
PROXY_PATHS="/api/"
PROXY_BUFFERING=on            # off für Server-Sent Events / Streaming
PROXY_TIMEOUT=120s
MAX_BODY=20m
DATABASE=mariadb              # mariadb | none
DB_NAME=""                    # Standard: APP (unter HestiaCP: <benutzer>_<app>)
DB_URL_KEY=DB_URL; DB_USER_KEY=DB_USER; DB_PASSWORD_KEY=DB_PASSWORD
DB_URL_PARAMS="?allowPublicKeyRetrieval=true"
PACKAGES=""                   # zusätzliche Pakete; "a|b" = a, sonst b
PACKAGES_APT=""; PACKAGES_DNF=""; PACKAGES_ZYPPER=""; PACKAGES_PACMAN=""   # statt PACKAGES je Paketmanager
NEEDS_DOCKER=0                # 1: Docker installieren und starten (z.B. für Begleitdienste in hooks.sh)
DATA_DIRS="data"              # unter /opt/<app>, gehören dem Systembenutzer
SERVICE_AFTER=""              # weitere systemd-Units für After=/Wants=
FIREWALL_EXTRA=""             # weitere Freigaben im Standalone-Betrieb, z.B. "8081/udp"
KEEP_RELEASES=5

[ -f "$HERE/app.conf" ] || die "app.conf fehlt neben $SELF."
# shellcheck source=/dev/null
. "$HERE/app.conf"
[[ "$APP" =~ ^[a-z][a-z0-9-]*$ ]] || die "APP in app.conf fehlt oder ist ungültig ('$APP')."
APP_NAME="${APP_NAME:-$APP}"

BASE=/opt/$APP
BIN=$BASE/bin
RELEASES=$BASE/releases
CURRENT=$BASE/current
CONF_DIR=/etc/$APP
ENV_FILE=$CONF_DIR/$APP.env
INSTALL_CONF=$CONF_DIR/install.conf
TLS_DIR=$CONF_DIR/tls
SERVICE=$APP
UNIT_FILE=/etc/systemd/system/$SERVICE.service
HESTIA=/usr/local/hestia
HBIN=$HESTIA/bin

# Hooks (alle optional) – app_prepare <install|update>, app_installed, app_status, app_uninstall <0|1 purge>
# shellcheck source=/dev/null
[ ! -f "$HERE/hooks.sh" ] || . "$HERE/hooks.sh"
has_hook() { declare -F "$1" >/dev/null 2>&1; }
hook() { local fn="$1"; shift; if has_hook "$fn"; then "$fn" "$@"; fi; }

# ---------------------------------------------------------------- Env-Datei

env_get() { grep -E "^$1=" "${2:-$ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- || true; }

env_set() {
  local key="$1" value="$2" file="${3:-$ENV_FILE}"
  if grep -qE "^$key=" "$file"; then
    # awk statt sed, damit Sonderzeichen im Wert egal sind
    awk -v k="$key" -v v="$value" 'index($0, k "=") == 1 { print k "=" v; next } { print }' "$file" >"$file.tmp"
    cat "$file.tmp" >"$file" && rm -f "$file.tmp"
  else
    echo "$key=$value" >>"$file"
  fi
}

random_secret() { openssl rand -base64 48 | tr -d '/+=\n' | cut -c1-"${1:-40}"; }

# Platzhalter @GENERATE@ in der Env-Datei durch zufällige Geheimnisse ersetzen
env_generate() {
  local key
  for key in $(grep -E '^[A-Za-z_][A-Za-z0-9_]*=@GENERATE@$' "$ENV_FILE" | cut -d= -f1); do
    env_set "$key" "$(random_secret)"
    info "$key erzeugt"
  done
}

# Schlüssel, die in der Vorlage neu dazugekommen sind, in die bestehende Env-Datei übernehmen
env_merge_new_keys() {
  local example="$1" line key added=0
  [ -f "$example" ] || return 0
  while IFS= read -r line; do
    case "$line" in [A-Za-z_]*=*) ;; *) continue ;; esac
    key="${line%%=*}"
    grep -qE "^#? *$key=" "$ENV_FILE" && continue
    [ "$added" = 1 ] || { printf '\n# ergänzt von setup.sh %s\n' "$(date '+%Y-%m-%d')" >>"$ENV_FILE"; added=1; }
    echo "$line" >>"$ENV_FILE"
    info "neue Einstellung $key in $ENV_FILE"
  done <"$example"
  env_generate
}

open_env_keys() { grep -E '=CHANGE_ME$' "$ENV_FILE" | cut -d= -f1 || true; }

require_env_complete() {
  local keys k
  keys="$(open_env_keys)"
  [ -n "$keys" ] || return 0
  warn "In $ENV_FILE fehlen noch Werte:"
  for k in $keys; do warn "  - $k"; done
  warn "Eintragen (sudo nano $ENV_FILE) und denselben Befehl erneut ausführen."
  exit 2
}

# ---------------------------------------------------------------- Installationsart

load_install_conf() {
  MODE=server; DOMAIN=""; HESTIA_USER=""; HTTP_PORT=80; HTTPS_PORT=443; DB_CREATED=0
  # shellcheck source=/dev/null
  [ ! -f "$INSTALL_CONF" ] || . "$INSTALL_CONF"
}

save_install_conf() {
  {
    printf '# Von setup.sh geschrieben – Art der Installation\n'
    printf 'MODE=%q\nDOMAIN=%q\nHESTIA_USER=%q\nHTTP_PORT=%q\nHTTPS_PORT=%q\nDB_CREATED=%q\n' \
      "$MODE" "$DOMAIN" "$HESTIA_USER" "$HTTP_PORT" "$HTTPS_PORT" "$DB_CREATED"
  } >"$INSTALL_CONF"
}

load_port() {
  APP_PORT="$(env_get "$PORT_KEY")"
  APP_PORT="${APP_PORT:-$FIRST_PORT}"
  HEALTH_URL="http://127.0.0.1:$APP_PORT$HEALTH_PATH"
}

port_in_use() { [ -n "$(ss -ltnH "sport = :$1" 2>/dev/null)" ]; }

next_free_port() {
  local port=$FIRST_PORT
  while port_in_use "$port"; do port=$((port + 1)); done
  echo "$port"
}

public_url() {
  case "$MODE" in
    standalone) if [ "$HTTPS_PORT" = 443 ]; then echo "https://$DOMAIN"; else echo "https://$DOMAIN:$HTTPS_PORT"; fi ;;
    none)       echo "http://127.0.0.1:$APP_PORT" ;;
    *)          if [ -n "$HESTIA_USER" ]; then echo "https://$DOMAIN"; else echo "http://$DOMAIN"; fi ;;
  esac
}

# ---------------------------------------------------------------- Releases

bundle_version()   { sed -n 's/^version=//p' "$1/VERSION" 2>/dev/null | head -1; }
current_version()  { if [ -L "$CURRENT" ]; then basename "$(readlink "$CURRENT")"; fi; }
previous_version() { cat "$BASE/previous" 2>/dev/null || true; }
has_web()          { [ "$WEB" = static ]; }

require_bundle() {
  BUNDLE="$HERE"
  [ -f "$BUNDLE/VERSION" ] && [ -f "$BUNDLE/$APP.jar" ] \
    || die "Hier liegt kein Release-Paket ($BUNDLE). Aufruf aus dem entpackten Paket oder: $APP update <paket.zip>"
  if has_web && [ ! -d "$BUNDLE/public_html" ]; then die "public_html/ fehlt im Paket."; fi
  VERSION="$(bundle_version "$BUNDLE")"
  [[ "$VERSION" =~ ^[0-9A-Za-z.+-]+$ ]] || die "Ungültige Version '$VERSION' im Paket."
}

require_installed() {
  [ -f "$ENV_FILE" ] && [ -f "$UNIT_FILE" ] \
    || die "$APP_NAME ist hier noch nicht eingerichtet – erst: setup.sh install (siehe setup.sh help)."
}

# Wartet, bis die Anwendung antwortet – mit genau der erwarteten Version
health_ok() {
  local want="$1" deadline=$((SECONDS + HEALTH_TIMEOUT)) body
  while [ $SECONDS -lt $deadline ]; do
    if body="$(curl -fsS --max-time 3 "$HEALTH_URL" 2>/dev/null)"; then
      [ "$HEALTH_VERSION" = 1 ] || return 0
      if [[ "$body" == *"\"version\":\"$want\""* ]]; then return 0; fi
    fi
    if systemctl is-failed --quiet "$SERVICE"; then return 1; fi
    sleep 2
  done
  return 1
}

switch_to() {
  ln -sfn "$RELEASES/$1" "$CURRENT.new"
  mv -Tf "$CURRENT.new" "$CURRENT"
}

# Mit HestiaCP liegt die Oberfläche im public_html der Domain; sonst zeigt nginx direkt auf current/.
sync_frontend() {
  has_web && [ -n "$HESTIA_USER" ] || return 0
  local web_root="/home/$HESTIA_USER/web/$DOMAIN/public_html"
  step "Oberfläche $1 → $web_root"
  mkdir -p "$web_root/assets"
  # Erst die neuen Assets dazulegen, dann index.html tauschen – so zeigt index.html nie ins Leere.
  # Alte Assets bleiben 14 Tage liegen, für noch offene Browser-Tabs.
  if [ -d "$RELEASES/$1/public_html/assets" ]; then
    rsync -a --no-times "$RELEASES/$1/public_html/assets/" "$web_root/assets/"
  fi
  rsync -a -c --delete --exclude '/.well-known' --exclude '/assets/' "$RELEASES/$1/public_html/" "$web_root/"
  find "$web_root/assets" -type f -mtime +14 -delete
  chown -R "$HESTIA_USER:$HESTIA_USER" "$web_root"
}

# Startet die Version und prüft sie. Bei Fehler: zurück auf $2 (falls vorhanden).
start_version() {
  local version="$1" fallback="${2:-}"
  switch_to "$version"
  step "Starte $SERVICE $version"
  systemctl restart "$SERVICE"
  if health_ok "$version"; then
    ok "läuft ($HEALTH_URL)"
    return 0
  fi
  warn "$version antwortet nicht wie erwartet ($HEALTH_URL). Letzte Log-Zeilen:"
  journalctl -u "$SERVICE" -n 60 --no-pager >&2 || true
  if [ -n "$fallback" ] && [ -d "$RELEASES/$fallback" ]; then
    warn "Stelle zurück auf $fallback"
    switch_to "$fallback"
    systemctl restart "$SERVICE"
    if health_ok "$fallback"; then warn "$fallback läuft wieder."
    else warn "Auch $fallback startet nicht – bitte prüfen: journalctl -u $SERVICE -e"; fi
  fi
  exit 1
}

place_and_activate() {
  local bundle="$1" version="$2" prev fallback="" old keep_prev
  prev="$(current_version)"
  step "Lege Version $version ab"
  rm -rf "$RELEASES/$version.new"
  mkdir -p "$RELEASES/$version.new"
  cp "$bundle/VERSION" "$bundle/$APP.jar" "$RELEASES/$version.new/"
  if has_web; then cp -R "$bundle/public_html" "$RELEASES/$version.new/public_html"; fi
  chmod -R a+rX "$RELEASES/$version.new"
  rm -rf "${RELEASES:?}/${version:?}"
  mv "$RELEASES/$version.new" "$RELEASES/$version"
  selinux_label "$RELEASES/$version"

  [ "$prev" = "$version" ] || fallback="$prev"
  start_version "$version" "$fallback"
  sync_frontend "$version"
  if [ -n "$prev" ] && [ "$prev" != "$version" ]; then echo "$prev" >"$BASE/previous"; fi

  # Alte Versionen aufräumen (aktive und vorherige bleiben immer)
  keep_prev="$(previous_version)"
  # shellcheck disable=SC2012
  ls -1t "$RELEASES" | tail -n +$((KEEP_RELEASES + 1)) | while read -r old; do
    if [ "$old" = "$version" ] || [ "$old" = "$keep_prev" ]; then continue; fi
    info "Entferne alte Version $old"
    rm -rf "${RELEASES:?}/$old"
  done
}

# ---------------------------------------------------------------- Pakete

detect_pm() {
  PM=""
  if command -v apt-get >/dev/null; then PM=apt
  elif command -v dnf >/dev/null; then PM=dnf
  elif command -v yum >/dev/null; then PM=yum
  elif command -v zypper >/dev/null; then PM=zypper
  elif command -v pacman >/dev/null; then PM=pacman
  fi
}

PM_UPDATED=0
pm_refresh() {
  [ "$PM_UPDATED" = 0 ] || return 0
  PM_UPDATED=1
  case "$PM" in
    apt)    DEBIAN_FRONTEND=noninteractive apt-get update -qq ;;
    pacman) pacman -Sy --noconfirm >/dev/null ;;
    zypper) zypper --non-interactive --quiet refresh >/dev/null ;;
  esac
}

pm_install() {
  [ -n "$PM" ] || die "Kein bekannter Paketmanager (apt, dnf, zypper, pacman) – bitte von Hand installieren: $*"
  pm_refresh
  case "$PM" in
    apt)     DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null ;;
    dnf|yum) "$PM" install -y -q "$@" >/dev/null ;;
    zypper)  zypper --non-interactive --quiet install -y "$@" >/dev/null ;;
    pacman)  pacman -S --noconfirm --needed "$@" >/dev/null ;;
  esac
}

pm_has() {
  case "$PM" in
    apt)     dpkg -s "$1" >/dev/null 2>&1 ;;
    dnf|yum|zypper) rpm -q "$1" >/dev/null 2>&1 ;;
    pacman)  pacman -Q "$1" >/dev/null 2>&1 ;;
    *)       return 1 ;;
  esac
}

# pm_install_any <a|b|c> – das erste Paket, das sich installieren lässt
pm_install_any() {
  local p IFS='|'
  # shellcheck disable=SC2086
  set -- $1
  for p in "$@"; do pm_has "$p" && return 0; done
  for p in "$@"; do
    if pm_install "$p" 2>/dev/null; then info "installiert: $p"; return 0; fi
  done
  return 1
}

# Logische Namen → Pakete des jeweiligen Paketmanagers (Alternativen mit |)
pkg() {
  local j=$JAVA_MIN
  case "$PM:$1" in
    apt:java)        echo "openjdk-$j-jre-headless|openjdk-21-jre-headless|openjdk-25-jre-headless|default-jre-headless" ;;
    dnf:java|yum:java) echo "java-$j-openjdk-headless|java-21-openjdk-headless|java-25-openjdk-headless|java-latest-openjdk-headless" ;;
    zypper:java)     echo "java-$j-openjdk-headless|java-21-openjdk-headless|java-25-openjdk-headless" ;;
    pacman:java)     echo "jre$j-openjdk-headless|jre21-openjdk-headless|jre-openjdk-headless" ;;
    apt:mariadb|dnf:mariadb|yum:mariadb) echo "mariadb-server|default-mysql-server" ;;
    zypper:mariadb|pacman:mariadb) echo "mariadb" ;;
    apt:docker)      echo "docker.io|docker-ce" ;;
    dnf:docker|yum:docker) echo "moby-engine|docker-ce|docker" ;;
    *:docker)        echo "docker" ;;
    apt:ss|pacman:ss) echo "iproute2" ;;
    *:ss)            echo "iproute" ;;
    *)               echo "$1" ;;
  esac
}

java_major_of() { "$1" -version 2>&1 | awk -F'"' '/version/ { split($2, v, "."); print (v[1] == "1" ? v[2] : v[1]); exit }'; }

# Das neueste Java ≥ JAVA_MIN – auch wenn ein älteres als Standard eingestellt ist
find_java() {
  local c best="" best_v=0 v
  for c in "$(command -v java 2>/dev/null || true)" /usr/lib/jvm/*/bin/java; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    v="$(java_major_of "$c" 2>/dev/null || true)"
    [[ "$v" =~ ^[0-9]+$ ]] || continue
    if [ "$v" -ge "$JAVA_MIN" ] && [ "$v" -gt "$best_v" ]; then best="$(readlink -f "$c")"; best_v=$v; fi
  done
  JAVA_BIN="$best"
  [ -n "$JAVA_BIN" ]
}

project_packages() {
  case "$PM" in
    apt)     echo "${PACKAGES_APT:-$PACKAGES}" ;;
    dnf|yum) echo "${PACKAGES_DNF:-$PACKAGES}" ;;
    zypper)  echo "${PACKAGES_ZYPPER:-$PACKAGES}" ;;
    pacman)  echo "${PACKAGES_PACMAN:-$PACKAGES}" ;;
    *)       echo "$PACKAGES" ;;
  esac
}

install_packages() {
  local want_db="$1" want_web="$2" p tool
  detect_pm
  step "Pakete prüfen${PM:+ ($PM)}"
  for tool in curl openssl rsync unzip; do
    command -v "$tool" >/dev/null || pm_install_any "$tool" || die "$tool ließ sich nicht installieren."
  done
  command -v ss >/dev/null || pm_install_any "$(pkg ss)" || die "ss (iproute2) ließ sich nicht installieren."
  if ! find_java; then
    pm_install_any "$(pkg java)" || die "Java $JAVA_MIN oder neuer ließ sich nicht installieren – bitte von Hand."
    find_java || die "Java $JAVA_MIN oder neuer nicht gefunden."
  fi
  info "Java: $JAVA_BIN ($(java_major_of "$JAVA_BIN"))"
  if [ "$want_web" = 1 ] && ! command -v nginx >/dev/null; then
    pm_install_any nginx || die "nginx ließ sich nicht installieren."
  fi
  if [ "$want_db" = 1 ]; then install_mariadb; fi
  if [ "$NEEDS_DOCKER" = 1 ]; then install_docker; fi
  for p in $(project_packages); do
    pm_install_any "$p" || warn "Paket $p ließ sich nicht installieren – bitte von Hand nachholen."
  done
}

install_docker() {
  if ! command -v docker >/dev/null; then
    pm_install_any "$(pkg docker)" || die "Docker ließ sich nicht installieren – bitte von Hand (https://docs.docker.com/engine/install/)."
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 30); do docker info >/dev/null 2>&1 && return 0; sleep 1; done
  die "Docker läuft nicht (systemctl status docker)."
}

db_client() {
  DB_CLIENT=""
  if command -v mariadb >/dev/null; then DB_CLIENT=mariadb
  elif command -v mysql >/dev/null; then DB_CLIENT=mysql; fi
}

db_root_ok() { db_client; [ -n "$DB_CLIENT" ] && "$DB_CLIENT" -e 'SELECT 1' >/dev/null 2>&1; }

install_mariadb() {
  local unit i
  if ! systemctl list-unit-files 2>/dev/null | grep -qE '^(mariadb|mysql|mysqld)\.service'; then
    pm_install_any "$(pkg mariadb)" || die "MariaDB ließ sich nicht installieren."
    # Arch liefert MariaDB ohne Datenverzeichnis
    if [ "$PM" = pacman ] && [ ! -d /var/lib/mysql/mysql ]; then
      mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql >/dev/null
    fi
  fi
  for unit in mariadb mysql mysqld; do
    if systemctl list-unit-files "$unit.service" 2>/dev/null | grep -q "^$unit.service"; then
      systemctl enable --now "$unit" >/dev/null 2>&1 || true
      break
    fi
  done
  for i in $(seq 1 30); do db_root_ok && return 0; sleep 1; done
  warn "Kein Zugang zu MariaDB als root über den Unix-Socket."
}

# ---------------------------------------------------------------- Datenbank

create_database() {
  [ "$DATABASE" = mariadb ] || return 0
  [ "$(env_get "$DB_PASSWORD_KEY")" = CHANGE_ME ] || return 0
  local pw db
  pw="$(random_secret 24)"
  db="${DB_NAME:-$APP}"
  if [ -n "$HESTIA_USER" ]; then
    db="${HESTIA_USER}_${DB_NAME:-$APP}"
    if "$HBIN/v-list-database" "$HESTIA_USER" "$db" >/dev/null 2>&1; then
      warn "Datenbank $db existiert schon, Passwort unbekannt → $DB_PASSWORD_KEY in $ENV_FILE eintragen."
      return 0
    fi
    step "Lege Datenbank $db an (HestiaCP)"
    "$HBIN/v-add-database" "$HESTIA_USER" "${DB_NAME:-$APP}" "${DB_NAME:-$APP}" "$pw" mysql localhost utf8mb4 \
      || { warn "Datenbank konnte nicht angelegt werden."; return 0; }
  else
    if ! db_root_ok; then
      warn "Kein lokaler MariaDB-Zugang als root → Datenbank von Hand anlegen und ${DB_URL_KEY}/${DB_USER_KEY}/${DB_PASSWORD_KEY} in $ENV_FILE eintragen."
      return 0
    fi
    step "Lege Datenbank $db an"
    "$DB_CLIENT" -e "CREATE DATABASE IF NOT EXISTS \`$db\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
      CREATE USER IF NOT EXISTS '$db'@'localhost' IDENTIFIED BY '$pw';
      ALTER USER '$db'@'localhost' IDENTIFIED BY '$pw';
      GRANT ALL PRIVILEGES ON \`$db\`.* TO '$db'@'localhost';
      FLUSH PRIVILEGES;"
    DB_CREATED=1
  fi
  env_set "$DB_URL_KEY" "jdbc:mariadb://localhost:3306/$db$DB_URL_PARAMS"
  env_set "$DB_USER_KEY" "$db"
  env_set "$DB_PASSWORD_KEY" "$pw"
}

drop_database() {
  [ "$DATABASE" = mariadb ] && [ "$DB_CREATED" = 1 ] || return 0
  local db="${DB_NAME:-$APP}"
  db_root_ok || { warn "Kein MariaDB-Zugang – Datenbank $db bitte von Hand löschen."; return 0; }
  step "Lösche Datenbank $db"
  "$DB_CLIENT" -e "DROP DATABASE IF EXISTS \`$db\`; DROP USER IF EXISTS '$db'@'localhost';"
}

# ---------------------------------------------------------------- systemd

write_unit() {
  local new profile="" after="network-online.target" src="$HERE/conf/$APP.service"
  new="$(mktemp)"
  if [ -f "$src" ]; then
    # Eigene Unit des Projekts (Pfad zu Java wird eingesetzt)
    sed "s#@JAVA@#$JAVA_BIN#g" "$src" >"$new"
  else
    [ -z "$SPRING_PROFILES" ] || profile=" --spring.profiles.active=$SPRING_PROFILES"
    [ "$DATABASE" != mariadb ] || after="$after mariadb.service mysql.service"
    [ "$NEEDS_DOCKER" != 1 ] || after="$after docker.service"
    after="$after $SERVICE_AFTER"
    cat >"$new" <<EOF
# Von setup.sh erzeugt – Änderungen gehen beim nächsten Update verloren.
# Eigene Einstellungen: systemctl edit $SERVICE
[Unit]
Description=$APP_NAME
After=$after
Wants=network-online.target${SERVICE_AFTER:+ $SERVICE_AFTER}

[Service]
Type=simple
User=$APP
Group=$APP
WorkingDirectory=$BASE/data
# Standard; JAVA_OPTS in $ENV_FILE hat Vorrang
Environment="JAVA_OPTS=$JAVA_OPTS_DEFAULT"
EnvironmentFile=$ENV_FILE
ExecStart=$JAVA_BIN \$JAVA_OPTS -jar $CURRENT/$APP.jar$profile${JAR_ARGS:+ $JAR_ARGS}
Restart=on-failure
RestartSec=5
# 143 = SIGTERM: ein normales Ende der JVM
SuccessExitStatus=143
TimeoutStopSec=60
NoNewPrivileges=true
ProtectSystem=full
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
  fi
  if ! cmp -s "$new" "$UNIT_FILE"; then
    step "systemd-Unit $SERVICE.service"
    install -m 644 "$new" "$UNIT_FILE"
    systemctl daemon-reload
  fi
  rm -f "$new"
  systemctl is-enabled --quiet "$SERVICE" 2>/dev/null || systemctl enable --quiet "$SERVICE"
}

# ---------------------------------------------------------------- nginx

proxy_block() {  # proxy_block <einrückung>
  local i="$1"
  cat <<EOF
${i}proxy_pass         http://127.0.0.1:$APP_PORT;
${i}proxy_http_version 1.1;
${i}proxy_set_header   Host              \$host;
${i}proxy_set_header   X-Real-IP         \$remote_addr;
${i}proxy_set_header   X-Forwarded-For   \$proxy_add_x_forwarded_for;
${i}proxy_set_header   X-Forwarded-Proto \$scheme;
${i}proxy_set_header   Upgrade           \$http_upgrade;
${i}proxy_set_header   Connection        \$http_connection;
${i}proxy_read_timeout $PROXY_TIMEOUT;
${i}proxy_send_timeout $PROXY_TIMEOUT;
${i}proxy_buffering    $PROXY_BUFFERING;
EOF
}

# Die location-Blöcke – gleich für HestiaCP, Server und Standalone
nginx_locations() {
  local p
  if has_web; then
    for p in $PROXY_PATHS; do
      printf '    location %s {\n' "$p"; proxy_block '        '; printf '    }\n\n'
    done
    cat <<'EOF'
    # Gehashte Build-Dateien dürfen lange gecacht werden
    location /assets/ {
        expires 1y;
        add_header Cache-Control "public, immutable";
        try_files $uri =404;
    }

    # Single-Page-App: alle anderen Pfade liefern index.html
    location / {
        add_header Cache-Control "no-cache";
        try_files $uri $uri/ /index.html;
    }
EOF
  else
    printf '    location / {\n'; proxy_block '        '; printf '    }\n'
  fi
}

nginx_common() {
  echo "    client_max_body_size $MAX_BODY;"
  # Bei WEB=proxy setzt die Anwendung ihre Sicherheits-Header selbst – sonst kämen sie doppelt
  has_web || return 0
  echo "    add_header X-Content-Type-Options nosniff always;"
  echo "    add_header Referrer-Policy strict-origin-when-cross-origin always;"
}

install_if_changed() {  # install_if_changed <neu> <ziel> – 0 wenn geändert
  if cmp -s "$1" "$2"; then rm -f "$1"; return 1; fi
  install -m 644 "$1" "$2"; rm -f "$1"; return 0
}

nginx_site_path() {
  if [ -d /etc/nginx/sites-available ]; then echo "/etc/nginx/sites-available/$APP"
  else echo "/etc/nginx/conf.d/$APP.conf"; fi
}

nginx_apply() {  # nginx_apply <datei>
  local target="$1"
  [ ! -d /etc/nginx/sites-enabled ] || [ "$target" = "${target#/etc/nginx/sites-available/}" ] \
    || ln -sfn "$target" "/etc/nginx/sites-enabled/$APP"
  nginx -t 2>&1 | sed 's/^/    /' || die "nginx-Konfiguration fehlerhaft – siehe oben ($target)."
  systemctl enable --quiet nginx 2>/dev/null || true
  if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi
}

setup_nginx_server() {
  local target new
  command -v nginx >/dev/null || { warn "nginx ist nicht installiert → Weiterleitung auf 127.0.0.1:$APP_PORT von Hand einrichten."; return 0; }
  target="$(nginx_site_path)"; new="$(mktemp)"
  {
    echo "# Von setup.sh erzeugt ($APP_NAME). TLS z.B.: certbot --nginx -d $DOMAIN"
    echo "server {"
    echo "    listen      80;"
    echo "    server_name $DOMAIN;"
    if has_web; then echo "    root        $CURRENT/public_html;"; echo "    index       index.html;"; fi
    echo
    nginx_common
    echo
    nginx_locations
    echo "}"
  } >"$new"
  # certbot trägt TLS in die Datei ein – dann nicht mehr überschreiben
  if [ -f "$target" ] && grep -q 'managed by Certbot' "$target"; then
    rm -f "$new"
    info "nginx-Site $target wird von certbot verwaltet – unverändert gelassen."
    return 0
  fi
  if install_if_changed "$new" "$target"; then step "nginx-Site für $DOMAIN ($target)"; nginx_apply "$target"; fi
}

# " default_server", wenn noch keine andere nginx-Konfiguration für den Port der Standard ist – so landen
# Aufrufe per IP oder unbekanntem Namen hier (z.B. statt bei der Beispielseite in Fedoras nginx.conf)
default_flag() {
  local port="$1" target="$2"
  if grep -rqsE "listen[^;]*\b$port\b[^;]*default_server" /etc/nginx --exclude="$(basename "$target")"; then return 0; fi
  printf ' default_server'
}

setup_nginx_standalone() {
  local target new cert_url="/$APP-zertifikat.crt" d80 d443
  target="$(nginx_site_path)"; new="$(mktemp)"
  d80="$(default_flag "$HTTP_PORT" "$target")"; d443="$(default_flag "$HTTPS_PORT" "$target")"
  {
    echo "# Von setup.sh erzeugt ($APP_NAME, Standalone)."
    echo "server {"
    echo "    listen      $HTTP_PORT$d80;"
    echo "    listen      [::]:$HTTP_PORT$d80;"
    echo "    server_name $DOMAIN;"
    echo "    # Zertifikat zum Installieren auf Endgeräten"
    echo "    location = $cert_url { alias $TLS_DIR/$APP.crt; default_type application/x-x509-ca-cert; }"
    if [ "$HTTPS_PORT" = 443 ]; then echo "    location / { return 301 https://\$host\$request_uri; }"
    else echo "    location / { return 301 https://\$host:$HTTPS_PORT\$request_uri; }"; fi
    echo "}"
    echo
    echo "server {"
    echo "    listen      $HTTPS_PORT ssl$d443;"
    echo "    listen      [::]:$HTTPS_PORT ssl$d443;"
    echo "    server_name $DOMAIN;"
    echo "    ssl_certificate     $TLS_DIR/$APP.crt;"
    echo "    ssl_certificate_key $TLS_DIR/$APP.key;"
    echo "    ssl_protocols       TLSv1.2 TLSv1.3;"
    if has_web; then echo "    root        $CURRENT/public_html;"; echo "    index       index.html;"; fi
    echo
    nginx_common
    echo "    location = $cert_url { alias $TLS_DIR/$APP.crt; default_type application/x-x509-ca-cert; }"
    echo
    nginx_locations
    echo "}"
  } >"$new"
  # Die Beispiel-Site der Distribution belegt Port 80 als default_server
  if [ "$HTTP_PORT" = 80 ] && [ -L /etc/nginx/sites-enabled/default ]; then
    info "Deaktiviere die nginx-Beispielseite (sites-enabled/default)"
    rm -f /etc/nginx/sites-enabled/default
  fi
  if install_if_changed "$new" "$target" || ! systemctl is-active --quiet nginx; then
    step "nginx-Site (HTTP $HTTP_PORT → HTTPS $HTTPS_PORT)"
    nginx_apply "$target"
  fi
}

hestia_conf() { grep -oP "^$1='\K[^']*" "$HESTIA/conf/hestia.conf" 2>/dev/null || true; }
web_domain_field() {
  grep "^DOMAIN='$DOMAIN'" "$HESTIA/data/users/$HESTIA_USER/web.conf" 2>/dev/null | grep -oP "\b$1='\K[^']*" || true
}

hestia_tpl() {
  cat <<'EOF'
# Von setup.sh erzeugt (HTTP) – leitet auf HTTPS um.
server {
    listen      %ip%:%proxy_port%;
    server_name %domain_idn% %alias_idn%;

    include %home%/%user%/conf/web/%domain%/nginx.forcessl.conf*;

    location / {
        return 301 https://%domain_idn%$request_uri;
    }

    location /error/ {
        alias   %home%/%user%/web/%domain%/document_errors/;
    }
}
EOF
}

hestia_stpl() {
  echo "# Von setup.sh erzeugt (HTTPS, $APP_NAME)."
  cat <<'EOF'
server {
    listen      %ip%:%proxy_ssl_port% ssl;
    http2       on;
    server_name %domain_idn% %alias_idn%;
    root        %sdocroot%;
    index       index.html;

    ssl_certificate     %ssl_pem%;
    ssl_certificate_key %ssl_key%;
    ssl_stapling        on;
    ssl_stapling_verify on;

    include %home%/%user%/conf/web/%domain%/nginx.hsts.conf*;

EOF
  nginx_common
  echo
  nginx_locations
  cat <<'EOF'

    location /error/ {
        alias   %home%/%user%/web/%domain%/document_errors/;
    }

    location ~ /\.(?!well-known\/) {
        deny all;
        return 404;
    }

    include %home%/%user%/conf/web/%domain%/nginx.ssl.conf_*;
}
EOF
}

setup_nginx_hestia() {
  local tpl_dir tpl_field tpl_cmd ext new changed=false
  if [ "$(hestia_conf PROXY_SYSTEM)" = nginx ]; then
    tpl_dir="$HESTIA/data/templates/web/nginx"; tpl_field=PROXY; tpl_cmd="v-change-web-domain-proxy-tpl"
  elif [ "$(hestia_conf WEB_SYSTEM)" = nginx ]; then
    tpl_dir="$HESTIA/data/templates/web/nginx/php-fpm"; tpl_field=TPL; tpl_cmd="v-change-web-domain-tpl"
  else
    die "Kein Nginx in HestiaCP gefunden."
  fi
  for ext in tpl stpl; do
    new="$(mktemp)"
    if [ -f "$HERE/conf/hestia/$APP.$ext" ]; then sed "s/@APP_PORT@/$APP_PORT/g" "$HERE/conf/hestia/$APP.$ext" >"$new"
    elif [ "$ext" = tpl ]; then hestia_tpl >"$new"
    else hestia_stpl >"$new"; fi
    # Nginx ohne Apache: Web-Template statt Proxy-Template, Port-Variablen umbenennen
    [ "$tpl_field" = PROXY ] || sed -i -e 's/%proxy_ssl_port%/%web_ssl_port%/g' -e 's/%proxy_port%/%web_port%/g' "$new"
    if install_if_changed "$new" "$tpl_dir/$APP.$ext"; then changed=true; fi
  done
  if $changed || [ "$(web_domain_field "$tpl_field")" != "$APP" ]; then
    step "Aktiviere Nginx-Template '$APP' für $DOMAIN"
    "$HBIN/$tpl_cmd" "$HESTIA_USER" "$DOMAIN" "$APP"
  fi
}

setup_web() {
  case "$MODE" in
    standalone) setup_tls; setup_nginx_standalone ;;
    none)       ;;
    *)          if [ -n "$HESTIA_USER" ]; then setup_nginx_hestia; else setup_nginx_server; fi ;;
  esac
}

# ---------------------------------------------------------------- Standalone: TLS, Firewall, SELinux

local_ips() { hostname -I 2>/dev/null || ip -o -4 addr show scope global 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }'; }

cert_matches() {
  [ -s "$TLS_DIR/$APP.crt" ] && [ -s "$TLS_DIR/$APP.key" ] || return 1
  [ ! -f "$TLS_DIR/.eigenes" ] || return 0
  openssl x509 -in "$TLS_DIR/$APP.crt" -noout -ext subjectAltName 2>/dev/null | grep -q "DNS:$DOMAIN\b" \
    && openssl x509 -in "$TLS_DIR/$APP.crt" -noout -checkend $((30 * 86400)) >/dev/null
}

setup_tls() {
  local san ip
  mkdir -p "$TLS_DIR"; chmod 755 "$TLS_DIR"
  if [ -n "${OPT_CERT:-}" ]; then
    step "Übernehme Zertifikat $OPT_CERT"
    install -m 644 "$OPT_CERT" "$TLS_DIR/$APP.crt"
    install -m 600 "$OPT_KEY" "$TLS_DIR/$APP.key"
    touch "$TLS_DIR/.eigenes"
    return 0
  fi
  cert_matches && return 0
  step "Erzeuge selbst signiertes Zertifikat für $DOMAIN"
  [ ! -f "$TLS_DIR/$APP.crt" ] || mv -f "$TLS_DIR/$APP.crt" "$TLS_DIR/$APP.crt.alt"
  san="DNS:$DOMAIN,DNS:localhost,IP:127.0.0.1"
  case "$DOMAIN" in *.*) ;; *) san="$san,DNS:$DOMAIN.local" ;; esac
  for ip in $(local_ips); do
    case "$ip" in *:*|127.*) ;; *) san="$san,IP:$ip" ;; esac
  done
  # 825 Tage und serverAuth: das verlangen iOS/macOS für Serverzertifikate
  openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 825 \
    -keyout "$TLS_DIR/$APP.key" -out "$TLS_DIR/$APP.crt" -subj "/CN=$DOMAIN/O=$APP_NAME" \
    -addext "subjectAltName=$san" -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign" \
    -addext "extendedKeyUsage=serverAuth" >/dev/null 2>&1 || die "Zertifikat konnte nicht erzeugt werden (openssl ≥ 1.1.1 nötig)."
  chmod 600 "$TLS_DIR/$APP.key"; chmod 644 "$TLS_DIR/$APP.crt"
  info "$san"
}

setup_firewall() {
  local ports="$HTTP_PORT/tcp $HTTPS_PORT/tcp $FIREWALL_EXTRA" p
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    step "Firewall (ufw): $ports"
    for p in $ports; do ufw allow "$p" >/dev/null; done
  elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    step "Firewall (firewalld): $ports"
    for p in $ports; do firewall-cmd --quiet --permanent --add-port="$p"; done
    firewall-cmd --quiet --reload
  fi
}

selinux_on() { command -v getenforce >/dev/null && [ "$(getenforce 2>/dev/null)" = Enforcing ]; }

# nginx darf unter SELinux weder an 127.0.0.1:<port> weiterleiten noch aus /opt lesen
selinux_setup() {
  local p
  selinux_on || return 0
  [ "$MODE" != none ] || return 0
  step "SELinux: nginx darf an die Anwendung weiterleiten"
  setsebool -P httpd_can_network_connect 1 || warn "setsebool fehlgeschlagen."
  if [ "$MODE" = standalone ] && command -v semanage >/dev/null; then
    for p in "$HTTP_PORT" "$HTTPS_PORT"; do
      case "$p" in 80|443) ;; *) semanage port -a -t http_port_t -p tcp "$p" 2>/dev/null || true ;; esac
    done
  fi
}

selinux_label() {
  selinux_on && has_web || return 0
  chcon -R -t httpd_sys_content_t "$1/public_html" 2>/dev/null || true
  chcon -R -t httpd_sys_content_t "$TLS_DIR" 2>/dev/null || true
}

# ---------------------------------------------------------------- Backup (backup-agent von LicenseHub)

backup_agent_ready() { command -v backup-agent >/dev/null 2>&1 && [ -r /etc/backup-agent/agent.env ]; }

write_backup_target() {
  local dirs="" d
  [ ! -f "$HERE/conf/backup-target.json" ] || { install -m 644 "$HERE/conf/backup-target.json" "$BIN/conf/backup-target.json"; return 0; }
  for d in $DATA_DIRS; do dirs="$dirs\"$BASE/$d\", "; done
  cat >"$BIN/conf/backup-target.json" <<EOF
{
  "name": "$APP",
  "description": "Angemeldet von setup.sh",
  "databases": [$([ "$DATABASE" = mariadb ] && echo "\"env:$ENV_FILE:$DB_URL_KEY\"")],
  "paths": [$dirs"$CONF_DIR"],
  "excludes": [],
  "serviceName": "$SERVICE"
}
EOF
}

register_backup() {
  backup_agent_ready || return 0
  [ -r "$BIN/conf/backup-target.json" ] || return 0
  backup-agent register "$BIN/conf/backup-target.json" >/dev/null \
    || warn "Anmeldung beim Backup-Agenten fehlgeschlagen – Ziel in LicenseHub von Hand anlegen."
}

# Scheitert die Sicherung, geht das Update trotzdem weiter: lieber eine neue Version ohne frische
# Sicherung als ein liegengebliebenes Update.
pre_update_backup() {
  backup_agent_ready || return 0
  register_backup
  step "Sichere $APP vor dem Update (backup-agent)"
  backup-agent run "$APP" --tag pre-deploy >/dev/null || warn "Sicherung vor dem Update fehlgeschlagen – Details in LicenseHub unter Backup."
}

# ---------------------------------------------------------------- Programm installieren

# Skript, app.conf, hooks.sh und conf/ nach /opt/<app>/bin – damit `<app> status` usw. auch ohne Paket gehen
install_program() {
  mkdir -p "$BIN/conf"
  [ "$HERE" = "$BIN" ] && return 0
  # Für alle lesbar: `<app> status|restart|…` ruft sich als normaler Benutzer selbst mit sudo auf und muss dafür
  # starten und app.conf/hooks.sh lesen können. Geheimnisse stehen nur in der Env-Datei (0600).
  install -m 755 "$HERE/setup.sh" "$BIN/setup.sh.new" && mv -f "$BIN/setup.sh.new" "$BIN/setup.sh"
  install -m 644 "$HERE/app.conf" "$BIN/app.conf"
  if [ -f "$HERE/hooks.sh" ]; then install -m 644 "$HERE/hooks.sh" "$BIN/hooks.sh"; else rm -f "$BIN/hooks.sh"; fi
  rm -rf "$BIN/conf.new"
  if [ -d "$HERE/conf" ]; then cp -R "$HERE/conf" "$BIN/conf.new"; else mkdir -p "$BIN/conf.new"; fi
  rm -rf "$BIN/conf"; mv "$BIN/conf.new" "$BIN/conf"
  [ ! -f "$HERE/INSTALL.txt" ] || install -m 644 "$HERE/INSTALL.txt" "$BIN/INSTALL.txt"
  ln -sfn "$BIN/setup.sh" "/usr/local/bin/$APP"
  write_backup_target
}

# Freie System-ID (UID und GID gleich) unterhalb von 999. useradd -r nimmt sonst die höchste freie, meist 999 –
# dieselbe ID, unter der viele Container-Images laufen (mysql, mariadb, postgres, redis …). Deren Prozesse und
# Dateien in Volumes erschienen dann auf dem Rechner als dieser Benutzer.
free_system_id() {
  local id
  for id in $(seq 998 -1 100); do
    getent passwd "$id" >/dev/null || getent group "$id" >/dev/null || { echo "$id"; return 0; }
  done
  return 1
}

create_user_and_dirs() {
  local d id
  if ! id "$APP" >/dev/null 2>&1; then
    step "Systembenutzer $APP"
    if id="$(free_system_id)" && ! getent group "$APP" >/dev/null && groupadd -r -g "$id" "$APP" 2>/dev/null; then
      useradd -r -u "$id" -g "$APP" -s /usr/sbin/nologin -d "$BASE" "$APP" 2>/dev/null \
        || useradd -r -u "$id" -g "$APP" -s /sbin/nologin -d "$BASE" "$APP"
    else
      useradd -r -s /usr/sbin/nologin -d "$BASE" -U "$APP" 2>/dev/null || useradd -r -s /sbin/nologin -d "$BASE" "$APP"
    fi
  fi
  mkdir -p "$RELEASES" "$BIN" "$CONF_DIR"
  chmod 755 "$BASE" "$RELEASES"
  # 751: nginx muss zum öffentlichen Zertifikat in tls/ durchgehen; die Env-Datei selbst ist 0600
  chmod 751 "$CONF_DIR"; chgrp "$APP" "$CONF_DIR"
  for d in $DATA_DIRS; do
    mkdir -p "$BASE/$d"
    chown "$APP:$APP" "$BASE/$d"
    chmod 750 "$BASE/$d"
  done
}

create_env_file() {
  local example="$HERE/conf/$APP.env.example"
  if [ -f "$ENV_FILE" ]; then
    env_merge_new_keys "$example"
    return 0
  fi
  step "Erzeuge $ENV_FILE"
  if [ -f "$example" ]; then install -m 600 -o root -g root "$example" "$ENV_FILE"
  else install -m 600 -o root -g root /dev/null "$ENV_FILE"; fi
  env_set "$PORT_KEY" "$(next_free_port)"
  [ -z "$BASE_URL_KEY" ] || env_set "$BASE_URL_KEY" "$(public_url)"
  if [ "$DATABASE" = mariadb ] && [ -z "$(env_get "$DB_PASSWORD_KEY")" ]; then env_set "$DB_PASSWORD_KEY" CHANGE_ME; fi
  env_generate
}

# ---------------------------------------------------------------- Befehle

cmd_install() {
  local no_web=0 standalone=0 hostname="" domain_given=0
  MODE=server; DOMAIN=""; HESTIA_USER=""; HTTP_PORT=80; HTTPS_PORT=443; DB_CREATED=0; OPT_CERT=""; OPT_KEY=""
  load_install_conf   # Wiederholung (z.B. nach Exit 2): bisherige Art übernehmen
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain)      DOMAIN="${2:?--domain braucht einen Wert}"; domain_given=1; shift 2 ;;
      --hestia-user) HESTIA_USER="${2:?--hestia-user braucht einen Wert}"; shift 2 ;;
      --standalone)  standalone=1; shift ;;
      --hostname)    hostname="${2:?--hostname braucht einen Wert}"; shift 2 ;;
      --http-port)   HTTP_PORT="${2:?}"; shift 2 ;;
      --https-port)  HTTPS_PORT="${2:?}"; shift 2 ;;
      --cert)        OPT_CERT="$(readlink -f "${2:?}")"; shift 2 ;;
      --key)         OPT_KEY="$(readlink -f "${2:?}")"; shift 2 ;;
      --no-web)      no_web=1; shift ;;
      --yes|-y)      shift ;;
      *) die "Unbekannte Option für install: $1   (setup.sh help)" ;;
    esac
  done
  require_bundle
  if [ "$standalone" = 1 ] || { [ "$MODE" = standalone ] && [ "$domain_given" = 0 ] && [ "$no_web" = 0 ]; }; then
    MODE=standalone; HESTIA_USER=""
    DOMAIN="${hostname:-${DOMAIN:-$(hostname -f 2>/dev/null || hostname)}}"
  elif [ "$no_web" = 1 ]; then MODE=none
  elif [ "$domain_given" = 1 ]; then MODE=server
  fi
  if [ -n "$OPT_CERT$OPT_KEY" ]; then
    [ "$MODE" = standalone ] || die "--cert/--key gibt es nur mit --standalone."
    [ -r "$OPT_CERT" ] && [ -r "$OPT_KEY" ] || die "--cert und --key müssen beide lesbare Dateien sein."
  fi
  if [ "$MODE" = server ]; then
    [ -n "$DOMAIN" ] || die "--domain <fqdn> angeben – oder --standalone für einen eigenen Rechner ohne Domain."
    if [ -x "$HBIN/v-list-web-domain" ]; then
      HESTIA_USER="${HESTIA_USER:-admin}"
      "$HBIN/v-list-user" "$HESTIA_USER" >/dev/null 2>&1 || die "Hestia-Benutzer '$HESTIA_USER' existiert nicht."
      "$HBIN/v-list-web-domain" "$HESTIA_USER" "$DOMAIN" >/dev/null 2>&1 \
        || die "Web-Domain $DOMAIN existiert nicht. In HestiaCP anlegen (mit Let's Encrypt SSL) und erneut ausführen."
    else
      [ -z "$HESTIA_USER" ] || die "--hestia-user angegeben, aber HestiaCP ist hier nicht installiert."
    fi
  fi
  [[ "$HTTP_PORT" =~ ^[0-9]+$ && "$HTTPS_PORT" =~ ^[0-9]+$ ]] || die "Ports müssen Zahlen sein."

  step "Installiere $APP_NAME $VERSION ($MODE${DOMAIN:+, $DOMAIN}${HESTIA_USER:+, HestiaCP-Benutzer $HESTIA_USER})"
  local want_db=0 want_web=0
  # MariaDB mitinstallieren, solange keine eigene Datenbank eingetragen ist (HestiaCP bringt sie mit)
  if [ "$DATABASE" = mariadb ] && [ -z "$HESTIA_USER" ] \
     && { [ ! -f "$ENV_FILE" ] || [ "$(env_get "$DB_PASSWORD_KEY")" = CHANGE_ME ]; }; then want_db=1; fi
  [ "$MODE" != standalone ] || want_web=1
  install_packages "$want_db" "$want_web"
  create_user_and_dirs
  install_program
  save_install_conf
  create_env_file
  create_database
  save_install_conf
  require_env_complete
  load_port
  hook app_prepare install
  write_unit
  selinux_setup
  setup_web
  [ "$MODE" != standalone ] || setup_firewall
  place_and_activate "$HERE" "$VERSION"
  register_backup
  hook app_installed
  echo
  ok "$APP_NAME $VERSION läuft: $(public_url)"
  [ "$MODE" != standalone ] || info "Zertifikat für Endgeräte: $(public_url)/$APP-zertifikat.crt"
  info "Verwaltung: $APP status | logs | restart | update <paket.zip> | rollback | uninstall"
}

# update [<paket.zip|verzeichnis>] – mit Angabe: entpacken und das setup.sh des neuen Pakets ausführen
cmd_update() {
  local src="${1:-}" dir sum
  if [ -n "$src" ]; then
    [ -e "$src" ] || die "$src nicht gefunden."
    src="$(readlink -f "$src")"
    if [ -d "$src" ]; then dir="$src"
    else
      if [ -f "$src.sha256" ]; then
        sum="$(sha256sum "$src" | cut -d' ' -f1)"
        grep -q "^$sum " "$src.sha256" || die "Prüfsumme von $(basename "$src") stimmt nicht mit $(basename "$src").sha256 überein."
        ok "Prüfsumme stimmt"
      fi
      UPDATE_TMP="$(mktemp -d "/tmp/$APP-update-XXXXXX")"
      trap 'rm -rf "$UPDATE_TMP"' EXIT
      case "$src" in
        *.zip)            command -v unzip >/dev/null || { detect_pm; pm_install_any unzip; }; unzip -q "$src" -d "$UPDATE_TMP" ;;
        *.tar.gz|*.tgz)   tar -xzf "$src" -C "$UPDATE_TMP" ;;
        *) die "Unbekanntes Paketformat: $src (.zip oder .tar.gz)" ;;
      esac
      dir="$(find "$UPDATE_TMP" -mindepth 1 -maxdepth 2 -name setup.sh -printf '%h\n' | head -1)"
    fi
    [ -n "$dir" ] && [ -f "$dir/setup.sh" ] && [ -f "$dir/app.conf" ] || die "Im Paket fehlt setup.sh/app.conf."
    # shellcheck disable=SC2016
    grep -q "^APP=$APP\$" "$dir/app.conf" || grep -q "^APP=\"$APP\"\$" "$dir/app.conf" \
      || die "Das Paket gehört nicht zu $APP."
    bash "$dir/setup.sh" update
    return
  fi
  require_bundle
  require_installed
  load_install_conf
  step "Aktualisiere $APP_NAME $(current_version) → $VERSION"
  detect_pm
  if ! find_java; then install_packages 0 0; fi
  install_program
  create_env_file
  require_env_complete
  load_port
  pre_update_backup
  hook app_prepare update
  write_unit
  setup_web
  place_and_activate "$HERE" "$VERSION"
  ok "$APP_NAME $VERSION läuft: $(public_url)"
}

cmd_rollback() {
  require_installed; load_install_conf; load_port
  local cur prev
  cur="$(current_version)"; prev="$(previous_version)"
  [ -n "$prev" ] && [ -d "$RELEASES/$prev" ] || die "Keine vorherige Version vorhanden."
  [ "$prev" != "$cur" ] || die "$prev ist bereits aktiv."
  step "Rollback $cur → $prev"
  start_version "$prev" "$cur"
  sync_frontend "$prev"
  [ -z "$cur" ] || echo "$cur" >"$BASE/previous"
  ok "Rollback auf $prev abgeschlossen."
}

cmd_status() {
  require_installed; load_install_conf; load_port
  local body state
  body="$(curl -fsS --max-time 5 "$HEALTH_URL" 2>/dev/null || echo 'keine Antwort')"
  state="$(systemctl is-active "$SERVICE" 2>/dev/null || true)"
  echo "$APP_NAME"
  echo "  Dienst:     $state"
  echo "  Version:    $(current_version)   (vorherige: $(previous_version))"
  # shellcheck disable=SC2012
  echo "  Versionen:  $(ls -1t "$RELEASES" 2>/dev/null | tr '\n' ' ')"
  echo "  Antwort:    $body   (127.0.0.1:$APP_PORT$HEALTH_PATH)"
  echo "  Adresse:    $(public_url)   ($MODE)"
  [ "$DATABASE" != mariadb ] || echo "  Datenbank:  $(env_get "$DB_URL_KEY" | sed 's/?.*//')"
  echo "  Speicher:   $(du -sh "$BASE" 2>/dev/null | cut -f1) unter $BASE, frei: $(df -h "$BASE" | awk 'NR==2 { print $4 }')"
  if [ "$MODE" = standalone ] && [ -f "$TLS_DIR/$APP.crt" ]; then
    echo "  Zertifikat: gültig bis $(openssl x509 -in "$TLS_DIR/$APP.crt" -noout -enddate | cut -d= -f2)"
  fi
  hook app_status
  [ "$state" = active ] && [ "$body" != 'keine Antwort' ]
}

cmd_config() {
  require_installed
  if [ "${1:-}" = --secrets ]; then cat "$ENV_FILE"; return; fi
  sed -E 's/^([A-Za-z0-9_]*(PASSWORD|SECRET|TOKEN|KEY)[A-Za-z0-9_]*)=.+$/\1=********/' "$ENV_FILE"
  echo "# Geheimnisse maskiert – vollständig: $APP config --secrets   Bearbeiten: sudo nano $ENV_FILE && $APP restart"
}

cmd_logs() {
  local n=100 follow=1
  while [ $# -gt 0 ]; do
    case "$1" in
      -n|--lines)  n="${2:?}"; shift 2 ;;
      --no-follow) follow=0; shift ;;
      *) die "Unbekannte Option für logs: $1" ;;
    esac
  done
  if [ "$follow" = 1 ]; then exec journalctl -u "$SERVICE" -f -n "$n"; fi
  journalctl -u "$SERVICE" -n "$n" --no-pager
}

cmd_backup() {
  local tag=manual
  while [ $# -gt 0 ]; do
    case "$1" in
      --tag) tag="${2:?--tag braucht einen Wert}"; shift 2 ;;
      *) die "Unbekannte Option für backup: $1" ;;
    esac
  done
  backup_agent_ready || die "Kein backup-agent eingerichtet (LicenseHub: /opt/licensehub/backup-agent/install.sh)."
  register_backup
  exec backup-agent run "$APP" --tag "$tag"
}

cmd_uninstall() {
  local purge=0 yes=0 answer target db_note=
  while [ $# -gt 0 ]; do
    case "$1" in
      --purge) purge=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "Unbekannte Option für uninstall: $1" ;;
    esac
  done
  load_install_conf
  [ "$DB_CREATED" != 1 ] || db_note=", Datenbank ${DB_NAME:-$APP}"
  if [ "$yes" = 0 ]; then
    [ -t 0 ] || die "Keine Rückfrage möglich – mit --yes bestätigen."
    if [ "$purge" = 1 ]; then
      echo "Entfernt $APP_NAME samt ALLEN Daten ($BASE, $CONF_DIR$db_note). Nicht rückgängig zu machen."
    else
      echo "Entfernt $APP_NAME (Dienst, nginx-Site, Programm). Daten, Konfiguration und Datenbank bleiben."
    fi
    printf 'Zum Bestätigen "%s" eingeben: ' "$APP"
    read -r answer
    [ "$answer" = "$APP" ] || die "Abgebrochen."
  fi
  step "Entferne $APP_NAME"
  systemctl disable --now "$SERVICE" 2>/dev/null || true
  rm -f "$UNIT_FILE"; systemctl daemon-reload
  if [ -n "$HESTIA_USER" ] && [ -x "$HBIN/v-change-web-domain-proxy-tpl" ]; then
    "$HBIN/v-change-web-domain-proxy-tpl" "$HESTIA_USER" "$DOMAIN" default 2>/dev/null \
      || warn "HestiaCP-Template für $DOMAIN bitte von Hand zurückstellen."
  else
    target="$(nginx_site_path)"
    if [ -f "$target" ]; then
      rm -f "$target" "/etc/nginx/sites-enabled/$APP"
      if command -v nginx >/dev/null && nginx -t >/dev/null 2>&1; then systemctl reload nginx 2>/dev/null || true; fi
    fi
  fi
  rm -f "/usr/local/bin/$APP"
  hook app_uninstall "$purge"
  if [ "$purge" = 1 ]; then
    drop_database
    rm -rf "${BASE:?}" "${CONF_DIR:?}"
    userdel "$APP" 2>/dev/null || true
    ok "$APP_NAME vollständig entfernt."
  else
    rm -rf "${RELEASES:?}" "$CURRENT" "$BASE/previous"
    ok "$APP_NAME entfernt. Geblieben: Daten unter $BASE, Konfiguration unter $CONF_DIR$db_note."
    info "Endgültig löschen: sudo bash $BIN/setup.sh uninstall --purge"
  fi
}

# ---------------------------------------------------------------- Einstieg

cmd="${1:-help}"
[ $# -eq 0 ] || shift
case "$cmd" in
  help|-h|--help) usage; exit 0 ;;
  version) if [ -L "$CURRENT" ]; then current_version; else bundle_version "$HERE"; fi; exit 0 ;;
esac
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null || die "$cmd muss als root laufen."
  exec sudo bash "$SELF" "$cmd" "$@"
fi
case "$cmd" in
  install)   cmd_install "$@" ;;
  update)    cmd_update "$@" ;;
  rollback)  cmd_rollback ;;
  status)    cmd_status ;;
  config)    cmd_config "$@" ;;
  logs)      require_installed; cmd_logs "$@" ;;
  start|stop|restart) require_installed; systemctl "$cmd" "$SERVICE"; ok "$SERVICE: $cmd" ;;
  backup)    require_installed; cmd_backup "$@" ;;
  uninstall) cmd_uninstall "$@" ;;
  *) usage >&2; die "Unbekannter Befehl: $cmd" ;;
esac
