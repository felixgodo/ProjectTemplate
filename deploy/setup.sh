#!/usr/bin/env bash
# Läuft auf dem Server (als root). Liegt im Release-Paket und nach der Installation unter
# /opt/projecttemplate/bin/setup.sh, erreichbar als Befehl `projecttemplate`.
#
#   setup.sh install --domain app.example.org [--hestia-user admin] [--hosting webhost|hestia|plain]
#                                      Erstinstallation aus diesem Paket
#   setup.sh update                    neue Version aus diesem Paket einspielen
#   setup.sh rollback                  vorheriges Release aktivieren
#   setup.sh status                    Version, Dienst, Health
#   setup.sh logs                      Log des Dienstes mitlesen
#   setup.sh restart                   Dienst neu starten
#   setup.sh backup [--tag <tag>]      sofort auf die Storage Box sichern (braucht den backup-agent)
#   setup.sh migrate-webhost           bestehende HestiaCP-Installation auf webhost umstellen
#   setup.sh migrate-hestia            Rückweg: webhost deactivate, wieder HestiaCP
#
# Webserver (HOSTING in /etc/projecttemplate/install.conf):
#   webhost  Server-Werkzeug webhost (docs/dockpanel-migration.md): Domain mit Vorlage projecttemplate,
#            Let's Encrypt über webhost ssl, Oberfläche im Webroot der Domain (webhost root)
#   hestia   HestiaCP: Oberfläche im public_html der Domain, Nginx-Template projecttemplate
#   plain    eigene nginx-Site (nur HTTP – TLS z. B. mit certbot), nginx zeigt auf current/
# install wählt: --hosting; sonst hestia bei --hestia-user oder bestehender Hestia-Installation
# (install.conf); sonst webhost, wenn installiert; sonst hestia, wenn HestiaCP da ist; sonst plain.
# migrate-webhost holt die Domain per webhost import-hestia, aktiviert sie und setzt HOSTING=webhost.
# Rückweg: migrate-hestia (webhost deactivate <domain>, HOSTING=hestia, Oberfläche zurück ins
# public_html) – von Hand: webhost deactivate <domain>, in install.conf HOSTING=hestia, setup.sh update.
#
# Aufbau auf dem Server:
#   /opt/projecttemplate/releases/<version>/   Jar und public_html je Release
#   /opt/projecttemplate/current               Symlink auf das aktive Release
#   /etc/projecttemplate/projecttemplate.env   Konfiguration und Zugangsdaten (0600)
#   /etc/projecttemplate/install.conf          DOMAIN, HESTIA_USER, HOSTING
#   projecttemplate.service                    systemd-Dienst, lauscht nur auf 127.0.0.1
#
# Schlägt der Health-Check nach dem Neustart fehl, wird auf das vorherige Release zurückgestellt.
#
# Ist auf dem Server der Backup-Agent von LicenseHub eingerichtet, meldet install das Projekt
# dort als Ziel an (conf/backup-target.json), und update sichert vor dem Einspielen.
#
# SETUP_ROOT (nur für Tests, deploy/setup.test.sh): Präfix für alle Pfade auf dem Server.
#
# Exit-Codes: 0 ok, 1 Fehler, 2 Env-Datei muss noch ausgefüllt werden.
set -euo pipefail

APP=projecttemplate
ROOT_PREFIX="${SETUP_ROOT:-}"
BASE=$ROOT_PREFIX/opt/$APP
BIN=$BASE/bin
RELEASES=$BASE/releases
CURRENT=$BASE/current
CONF_DIR=$ROOT_PREFIX/etc/$APP
ENV_FILE=$CONF_DIR/$APP.env
INSTALL_CONF=$CONF_DIR/install.conf
SYSTEMD_DIR=$ROOT_PREFIX/etc/systemd/system
SERVICE=$APP
FIRST_PORT=8100
KEEP_RELEASES=5
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-120}
HESTIA=$ROOT_PREFIX/usr/local/hestia
HBIN=$HESTIA/bin
# Liegt neben diesem Skript (Paket bzw. $BIN): Vorlagen unter conf/
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

step() { echo "==> $*"; }
info() { echo "    $*"; }
warn() { echo "!   $*" >&2; }
die()  { echo "✗   $*" >&2; exit 1; }

usage() { sed -n '2,/^# Aufbau/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

# ---------------------------------------------------------------- Helfer

env_get() { grep -E "^$1=" "${2:-$ENV_FILE}" 2>/dev/null | head -1 | cut -d= -f2- || true; }

env_set() {
  local key="$1" value="$2"
  if grep -qE "^$key=" "$ENV_FILE"; then
    # per awk statt sed, damit Sonderzeichen im Wert egal sind
    awk -v k="$key" -v v="$value" 'index($0, k "=") == 1 { print k "=" v; next } { print }' "$ENV_FILE" >"$ENV_FILE.tmp"
    cat "$ENV_FILE.tmp" >"$ENV_FILE" && rm -f "$ENV_FILE.tmp"
  else
    echo "$key=$value" >>"$ENV_FILE"
  fi
}

random_password() { openssl rand -base64 24 | tr -d '/+=' | cut -c1-20; }

next_free_port() {
  local port=$FIRST_PORT
  while [ -n "$(ss -ltnH "sport = :$port" 2>/dev/null)" ]; do port=$((port + 1)); done
  echo "$port"
}

load_port() {
  APP_PORT="$(env_get SERVER_PORT)"
  APP_PORT="${APP_PORT:-$FIRST_PORT}"
  HEALTH_URL="http://127.0.0.1:$APP_PORT/api/version"
}

# Ältere install.conf haben kein HOSTING: mit HESTIA_USER war es Hestia, sonst plain. So bleibt eine
# bestehende Installation beim bisherigen Weg, bis sie bewusst umgestellt wird (migrate-webhost).
load_install_conf() {
  DOMAIN=""; HESTIA_USER=""; HOSTING=""
  [ -f "$INSTALL_CONF" ] || return 0
  # shellcheck disable=SC1090
  . "$INSTALL_CONF"
  if [ -z "$HOSTING" ]; then
    if [ -n "$HESTIA_USER" ]; then HOSTING=hestia; else HOSTING=plain; fi
  fi
}

write_install_conf() {
  printf 'DOMAIN=%q\nHESTIA_USER=%q\nHOSTING=%q\n' "$DOMAIN" "$HESTIA_USER" "$HOSTING" >"$INSTALL_CONF.tmp"
  mv -f "$INSTALL_CONF.tmp" "$INSTALL_CONF"
}

bundle_version() { sed -n 's/^version=//p' "$1/VERSION" 2>/dev/null | head -1; }
current_version() { [ -L "$CURRENT" ] && basename "$(readlink "$CURRENT")" || true; }
previous_version() { cat "$BASE/previous" 2>/dev/null || true; }

# Wartet, bis das Backend antwortet – und zwar mit genau der erwarteten Version
health_ok() {
  local want="$1" deadline=$((SECONDS + HEALTH_TIMEOUT)) body
  while [ $SECONDS -lt $deadline ]; do
    body="$(curl -fsS --max-time 3 "$HEALTH_URL" 2>/dev/null || true)"
    if [[ "$body" == *"\"version\":\"$want\""* ]]; then return 0; fi
    if systemctl is-failed --quiet "$SERVICE"; then return 1; fi
    sleep 2
  done
  return 1
}

switch_to() {
  ln -sfn "$RELEASES/$1" "$CURRENT.new"
  mv -Tf "$CURRENT.new" "$CURRENT"
}

# Mit HestiaCP und webhost liegt die Oberfläche im Webroot der Domain; plain zeigt nginx direkt auf current/.
sync_frontend() {
  local web_root owner
  case "$HOSTING" in
    hestia)
      web_root="$ROOT_PREFIX/home/$HESTIA_USER/web/$DOMAIN/public_html"
      owner="$HESTIA_USER:$HESTIA_USER" ;;
    webhost)
      web_root="$(webhost root "$DOMAIN")" || die "webhost root $DOMAIN fehlgeschlagen."
      owner="$(webhost owner "$DOMAIN")" || die "webhost owner $DOMAIN fehlgeschlagen."
      [ -n "$web_root" ] && [ "$web_root" != / ] || die "webhost root $DOMAIN liefert keinen Webroot."
      # Ohne Gruppe: chown nimmt die Login-Gruppe des Besitzers
      owner="${owner:-$APP}:" ;;
    *) return 0 ;;
  esac
  step "Oberfläche $1 → $web_root"
  mkdir -p "$web_root/assets"
  # Erst die neuen Assets dazulegen, dann index.html tauschen – so zeigt index.html nie ins Leere.
  # Alte Assets bleiben 14 Tage liegen, für noch offene Browser-Tabs.
  if [ -d "$RELEASES/$1/public_html/assets" ]; then
    rsync -a --no-times "$RELEASES/$1/public_html/assets/" "$web_root/assets/"
  fi
  rsync -a -c --delete --exclude '/.well-known' --exclude '/assets/' "$RELEASES/$1/public_html/" "$web_root/"
  find "$web_root/assets" -type f -mtime +14 -delete
  chown -R "$owner" "$web_root"
}

# Startet die angegebene Version und prüft sie. Bei Fehler: zurück auf $2 (falls vorhanden).
start_version() {
  local version="$1" fallback="${2:-}"
  switch_to "$version"
  step "Starte $SERVICE $version"
  systemctl restart "$SERVICE"
  if health_ok "$version"; then
    info "Health-Check ok ($HEALTH_URL)"
    return 0
  fi
  warn "Health-Check für $version fehlgeschlagen. Letzte Log-Zeilen:"
  journalctl -u "$SERVICE" -n 50 --no-pager >&2 || true
  if [ -n "$fallback" ] && [ -d "$RELEASES/$fallback" ]; then
    warn "Stelle zurück auf $fallback"
    switch_to "$fallback"
    systemctl restart "$SERVICE"
    if health_ok "$fallback"; then warn "$fallback läuft wieder."
    else warn "Auch $fallback startet nicht – bitte prüfen: journalctl -u $SERVICE -e"; fi
  fi
  exit 1
}

# Legt das Release aus dem Paket ab und aktiviert es
place_and_activate() {
  local bundle="$1" version="$2" prev fallback="" old keep_prev
  prev="$(current_version)"
  step "Lege Release $version ab"
  rm -rf "$RELEASES/$version.new"
  mkdir -p "$RELEASES/$version.new"
  cp "$bundle/VERSION" "$bundle/$APP.jar" "$RELEASES/$version.new/"
  cp -R "$bundle/public_html" "$RELEASES/$version.new/public_html"
  chmod -R a+rX "$RELEASES/$version.new"
  rm -rf "${RELEASES:?}/${version:?}"
  mv "$RELEASES/$version.new" "$RELEASES/$version"

  # Erst das Backend starten, die Oberfläche nur bei erfolgreichem Health-Check umschalten
  [ "$prev" = "$version" ] || fallback="$prev"
  start_version "$version" "$fallback"
  sync_frontend "$version"
  if [ -n "$prev" ] && [ "$prev" != "$version" ]; then echo "$prev" >"$BASE/previous"; fi

  # Alte Releases aufräumen (aktives und vorheriges bleiben immer)
  keep_prev="$(previous_version)"
  # shellcheck disable=SC2012
  ls -1t "$RELEASES" | tail -n +$((KEEP_RELEASES + 1)) | while read -r old; do
    if [ "$old" = "$version" ] || [ "$old" = "$keep_prev" ]; then continue; fi
    info "Entferne altes Release $old"
    rm -rf "${RELEASES:?}/$old"
  done
}

print_status() {
  echo "Aktiv:      $(current_version)"
  echo "Vorherige:  $(previous_version)"
  # shellcheck disable=SC2012
  echo "Releases:   $(ls -1t "$RELEASES" 2>/dev/null | tr '\n' ' ')"
  echo "Backend:    $(curl -fsS --max-time 5 "$HEALTH_URL" 2>/dev/null || echo 'keine Antwort') (Port $APP_PORT)"
  [ -z "$DOMAIN" ] || echo "Domain:     $DOMAIN ($(hosting_label))"
  echo
  systemctl --no-pager status "$SERVICE" 2>/dev/null | head -12 || true
}

require_installed() {
  [ -f "$ENV_FILE" ] && [ -f "$SYSTEMD_DIR/$SERVICE.service" ] \
    || die "$APP ist auf diesem Server noch nicht eingerichtet – erst: setup.sh install --domain <fqdn>"
}

require_bundle() {
  BUNDLE="$(cd "$(dirname "$0")" && pwd)"
  [ -f "$BUNDLE/VERSION" ] && [ -f "$BUNDLE/$APP.jar" ] && [ -d "$BUNDLE/public_html" ] \
    || die "Kein Release-Paket in $BUNDLE (VERSION, $APP.jar, public_html/ erwartet)."
  VERSION="$(bundle_version "$BUNDLE")"
  [[ "$VERSION" =~ ^[0-9A-Za-z.+-]+$ ]] || die "Ungültige Version '$VERSION' im Paket."
}

# ---------------------------------------------------------------- Installation

install_packages() {
  local missing=() java_major
  command -v rsync >/dev/null || missing+=(rsync)
  command -v curl >/dev/null || missing+=(curl)
  command -v openssl >/dev/null || missing+=(openssl)
  java_major="$(java -version 2>&1 | awk -F'"' '/version/ { split($2, v, "."); print v[1]; exit }' || true)"
  if [ -z "$java_major" ] || [ "$java_major" -lt 17 ]; then missing+=(openjdk-17-jre-headless); fi
  [ ${#missing[@]} -gt 0 ] || return 0
  command -v apt-get >/dev/null || die "Bitte von Hand installieren: ${missing[*]}"
  step "Installiere Pakete: ${missing[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null
}

create_env_file() {
  [ ! -f "$ENV_FILE" ] || return 0
  step "Erzeuge $ENV_FILE"
  mkdir -p "$CONF_DIR"
  install -m 600 -o root -g root "$BUNDLE/conf/$APP.env.example" "$ENV_FILE"
  env_set SERVER_PORT "$(next_free_port)"
  env_set APP_BASE_URL "https://$DOMAIN"
}

# Datenbank anlegen, falls das Passwort noch nicht eingetragen ist
create_database() {
  [ "$(env_get DB_PASSWORD)" = CHANGE_ME ] || return 0
  local pw db
  pw="$(random_password)"
  if [ "$HOSTING" = webhost ]; then
    create_database_webhost
    return 0
  elif [ "$HOSTING" = hestia ]; then
    # Hestia stellt "<benutzer>_" voran
    db="${HESTIA_USER}_$APP"
    if "$HBIN/v-list-database" "$HESTIA_USER" "$db" >/dev/null 2>&1; then
      warn "Datenbank $db existiert schon, Passwort unbekannt → DB_PASSWORD in $ENV_FILE eintragen."
      return 0
    fi
    step "Lege Datenbank $db an (HestiaCP)"
    "$HBIN/v-add-database" "$HESTIA_USER" "$APP" "$APP" "$pw" mysql localhost utf8mb4 \
      || { warn "Datenbank konnte nicht angelegt werden."; return 0; }
  else
    db="$APP"
    local client=""
    command -v mariadb >/dev/null && client=mariadb
    [ -n "$client" ] || { command -v mysql >/dev/null && client=mysql; }
    if [ -z "$client" ] || ! "$client" -e 'SELECT 1' >/dev/null 2>&1; then
      warn "Kein lokaler MariaDB/MySQL-Zugang als root → Datenbank von Hand anlegen und DB_* in $ENV_FILE eintragen."
      return 0
    fi
    step "Lege Datenbank $db an"
    "$client" -e "CREATE DATABASE IF NOT EXISTS \`$db\` CHARACTER SET utf8mb4;
      CREATE USER IF NOT EXISTS '$db'@'localhost' IDENTIFIED BY '$pw';
      ALTER USER '$db'@'localhost' IDENTIFIED BY '$pw';
      GRANT ALL PRIVILEGES ON \`$db\`.* TO '$db'@'localhost';
      FLUSH PRIVILEGES;"
  fi
  env_set DB_URL "jdbc:mariadb://localhost:3306/$db?allowPublicKeyRetrieval=true"
  env_set DB_USER "$db"
  env_set DB_PASSWORD "$pw"
}

# webhost db add gibt DB_NAME=…, DB_USER=…, DB_PASSWORD=… aus (Exit 2: existiert schon)
create_database_webhost() {
  local out rc=0 name user pw
  step "Lege Datenbank $APP an (webhost)"
  out="$(webhost db add "$APP")" || rc=$?
  if [ "$rc" = 2 ]; then
    warn "Datenbank $APP existiert schon, Passwort unbekannt → DB_PASSWORD in $ENV_FILE eintragen."
    return 0
  elif [ "$rc" != 0 ]; then
    warn "Datenbank konnte nicht angelegt werden (webhost db add, Exit $rc)."
    return 0
  fi
  name="$(kv_get DB_NAME "$out")"; user="$(kv_get DB_USER "$out")"; pw="$(kv_get DB_PASSWORD "$out")"
  if [ -z "$name" ] || [ -z "$user" ] || [ -z "$pw" ]; then
    warn "webhost db add lieferte nicht DB_NAME/DB_USER/DB_PASSWORD → DB_* in $ENV_FILE eintragen."
    return 0
  fi
  env_set DB_URL "jdbc:mariadb://localhost:3306/$name?allowPublicKeyRetrieval=true"
  env_set DB_USER "$user"
  env_set DB_PASSWORD "$pw"
}

# kv_get <schlüssel> <text>: Wert aus KEY=VALUE-Zeilen, eine Ebene '…' oder "…" entfernt
kv_get() {
  printf '%s\n' "$2" | sed -n "s/^$1=//p" | head -1 | sed -e "s/^'\(.*\)'\$/\1/" -e 's/^"\(.*\)"$/\1/'
}

hestia_conf() { grep -oP "^$1='\K[^']*" "$HESTIA/conf/hestia.conf" 2>/dev/null || true; }
web_domain_field() {
  grep "^DOMAIN='$DOMAIN'" "$HESTIA/data/users/$HESTIA_USER/web.conf" 2>/dev/null | grep -oP "\b$1='\K[^']*" || true
}

setup_nginx_hestia() {
  local tpl_dir tpl_field tpl_cmd tpl_filter ext new changed=false
  if [ "$(hestia_conf PROXY_SYSTEM)" = nginx ]; then
    tpl_dir="$HESTIA/data/templates/web/nginx"; tpl_field=PROXY; tpl_cmd=v-change-web-domain-proxy-tpl
    tpl_filter='cat'
  elif [ "$(hestia_conf WEB_SYSTEM)" = nginx ]; then
    # Nginx ohne Apache: Web-Template statt Proxy-Template, Port-Variablen umbenennen
    tpl_dir="$HESTIA/data/templates/web/nginx/php-fpm"; tpl_field=TPL; tpl_cmd=v-change-web-domain-tpl
    tpl_filter="sed -e s/%proxy_ssl_port%/%web_ssl_port%/g -e s/%proxy_port%/%web_port%/g"
  else
    die "Kein Nginx in HestiaCP gefunden."
  fi
  for ext in tpl stpl; do
    new="$(mktemp)"
    $tpl_filter "$BUNDLE/conf/hestia/$APP.$ext" | sed "s/@APP_PORT@/$APP_PORT/g" >"$new"
    if ! cmp -s "$new" "$tpl_dir/$APP.$ext"; then
      install -m 644 "$new" "$tpl_dir/$APP.$ext"
      changed=true
    fi
    rm -f "$new"
  done
  if $changed || [ "$(web_domain_field "$tpl_field")" != "$APP" ]; then
    step "Aktiviere Nginx-Template '$APP' für $DOMAIN"
    "$HBIN/$tpl_cmd" "$HESTIA_USER" "$DOMAIN" "$APP"
  fi
}

setup_nginx_plain() {
  local target new
  command -v nginx >/dev/null || { warn "nginx ist nicht installiert → Site von Hand einrichten (conf/nginx-$APP.conf)."; return 0; }
  if [ -d /etc/nginx/sites-available ]; then target="/etc/nginx/sites-available/$APP"
  else target="/etc/nginx/conf.d/$APP.conf"; fi
  new="$(mktemp)"
  sed -e "s/@APP_PORT@/$APP_PORT/g" -e "s/@DOMAIN@/$DOMAIN/g" "$BUNDLE/conf/nginx-$APP.conf" >"$new"
  if ! cmp -s "$new" "$target"; then
    step "Richte nginx-Site für $DOMAIN ein ($target)"
    install -m 644 "$new" "$target"
    [ ! -d /etc/nginx/sites-enabled ] || ln -sfn "$target" "/etc/nginx/sites-enabled/$APP"
    nginx -t && systemctl reload nginx
  fi
  rm -f "$new"
}

# Vorlage projecttemplate ablegen; webhost erzeugt den vhost daraus (HTTP-Block mit ACME selbst)
webhost_template_put() {
  local tpl="$1/conf/webhost/$APP.conf"
  [ -f "$tpl" ] || die "Vorlage fehlt: $tpl"
  webhost template put "$APP" "$tpl" || die "webhost template put $APP fehlgeschlagen."
}

# Wert aus `webhost show <domain>` (Zeilen KEY=VALUE); leer, wenn die Ausgabe anders aussieht
webhost_field() { kv_get "$1" "$(webhost show "$DOMAIN" 2>/dev/null || true)"; }

setup_nginx_webhost() {
  local new=false
  webhost_template_put "$BUNDLE"
  if webhost show "$DOMAIN" >/dev/null 2>&1; then
    # Port nur setzen, wenn er abweicht (oder show ihn nicht verrät – set ist idempotent)
    if [ "$(webhost_field PORT)" != "$APP_PORT" ]; then
      step "webhost: Port $APP_PORT für $DOMAIN"
      webhost set "$DOMAIN" "PORT=$APP_PORT" || die "webhost set $DOMAIN PORT=$APP_PORT fehlgeschlagen."
    fi
    # Geänderte Vorlage in den vhost übernehmen
    webhost render "$DOMAIN" || die "webhost render $DOMAIN fehlgeschlagen."
  else
    step "webhost: Lege Domain $DOMAIN an (Vorlage $APP, Port $APP_PORT)"
    webhost add "$DOMAIN" --template "$APP" --port "$APP_PORT" --owner "$APP" \
      || die "webhost add $DOMAIN fehlgeschlagen."
    new=true
  fi
  if $new || [ "$(webhost_field CERT)" = none ]; then
    step "webhost: Zertifikat für $DOMAIN (Let's Encrypt)"
    webhost ssl "$DOMAIN" \
      || warn "Zertifikat für $DOMAIN fehlgeschlagen (DNS schon auf diesen Server?) – später: webhost ssl $DOMAIN"
  fi
}

# ---------------------------------------------------------------- Backup

backup_agent_ready() { command -v backup-agent >/dev/null 2>&1 && [ -r /etc/backup-agent/agent.env ]; }

# Meldet das Projekt als Ziel an; ein bestehendes Ziel bleibt, wie es in LicenseHub gepflegt ist.
register_backup() {
  backup_agent_ready || return 0
  local target="${1:-$BUNDLE}/conf/backup-target.json"
  [ -r "$target" ] || return 0
  backup-agent register "$target" >/dev/null || warn "Anmeldung beim Backup-Agenten fehlgeschlagen – Ziel in LicenseHub von Hand anlegen."
}

# Sicherung vor einem Update. Scheitert sie, geht das Update trotzdem weiter: lieber ein
# eingespieltes Release ohne frische Sicherung als ein liegengebliebenes Deploy.
pre_deploy_backup() {
  backup_agent_ready || return 0
  register_backup
  step "Sichere $APP vor dem Update (backup-agent)"
  backup-agent run "$APP" --tag pre-deploy >/dev/null || warn "Sicherung vor dem Update fehlgeschlagen – Details in LicenseHub unter Backup."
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
  register_backup "$BIN"
  exec backup-agent run "$APP" --tag "$tag"
}

# Webserver-Weg für install festlegen (Reihenfolge siehe Kopf)
choose_hosting() {
  local opt_hosting="$1" opt_huser="$2"
  if [ -n "$opt_hosting" ]; then HOSTING="$opt_hosting"
  elif [ -n "$opt_huser" ]; then HOSTING=hestia
  elif [ -n "$HOSTING" ]; then :   # bestehende Installation (install.conf) bleibt beim bisherigen Weg
  elif command -v webhost >/dev/null 2>&1; then HOSTING=webhost
  elif [ -x "$HBIN/v-list-web-domain" ]; then HOSTING=hestia
  else HOSTING=plain; fi
  [ -z "$opt_huser" ] || HESTIA_USER="$opt_huser"

  case "$HOSTING" in
    hestia)
      [ -x "$HBIN/v-list-web-domain" ] || die "HestiaCP ist hier nicht installiert (--hestia-user/--hosting hestia)."
      HESTIA_USER="${HESTIA_USER:-admin}"
      "$HBIN/v-list-user" "$HESTIA_USER" >/dev/null 2>&1 || die "Hestia-Benutzer '$HESTIA_USER' existiert nicht."
      "$HBIN/v-list-web-domain" "$HESTIA_USER" "$DOMAIN" >/dev/null 2>&1 \
        || die "Web-Domain $DOMAIN existiert nicht. In HestiaCP anlegen (mit Let's Encrypt SSL) und erneut ausführen." ;;
    webhost)
      [ -z "$opt_huser" ] || die "--hestia-user passt nicht zu --hosting webhost."
      command -v webhost >/dev/null 2>&1 || die "webhost ist hier nicht installiert (docs/dockpanel-migration.md)." ;;
    plain)
      [ -z "$opt_huser" ] || die "--hestia-user angegeben, aber HestiaCP ist hier nicht installiert."
      HESTIA_USER="" ;;
    *) die "Unbekanntes --hosting '$HOSTING' (webhost, hestia oder plain)." ;;
  esac
}

hosting_label() {
  case "$HOSTING" in
    hestia)  echo "HestiaCP-Benutzer $HESTIA_USER" ;;
    webhost) echo "webhost" ;;
    *)       echo "eigene nginx-Site" ;;
  esac
}

# Skript und Vorlagen nach $BIN, damit status/rollback/migrate-* ohne Paket laufen
install_bin_files() {
  install -m 750 "$BUNDLE/setup.sh" "$BIN/setup.sh"
  install -d "$BIN/conf" && install -m 644 "$BUNDLE/conf/backup-target.json" "$BIN/conf/" 2>/dev/null || true
  if [ -d "$BUNDLE/conf/webhost" ]; then
    install -d "$BIN/conf/webhost" && install -m 644 "$BUNDLE/conf/webhost/"*.conf "$BIN/conf/webhost/"
  fi
}

cmd_install() {
  local opt_domain="" opt_huser="" opt_hosting=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain)      opt_domain="${2:?--domain braucht einen Wert}"; shift 2 ;;
      --hestia-user) opt_huser="${2:?--hestia-user braucht einen Wert}"; shift 2 ;;
      --hosting)     opt_hosting="${2:?--hosting braucht einen Wert}"; shift 2 ;;
      --yes)         shift ;;
      *) die "Unbekannte Option für install: $1" ;;
    esac
  done
  require_bundle
  [ -n "$opt_domain" ] || die "--domain <fqdn> angeben."
  load_install_conf
  DOMAIN="$opt_domain"
  choose_hosting "$opt_hosting" "$opt_huser"
  step "Installiere $APP $VERSION für $DOMAIN ($(hosting_label))"

  install_packages
  if ! id "$APP" >/dev/null 2>&1; then
    step "Lege Systemuser $APP an"
    useradd -r -s /usr/sbin/nologin -d "$BASE" "$APP"
  fi
  mkdir -p "$BASE/data" "$RELEASES" "$BIN" "$CONF_DIR"
  chown "$APP:$APP" "$BASE/data"
  install_bin_files
  mkdir -p "$ROOT_PREFIX/usr/local/bin" && ln -sfn "$BIN/setup.sh" "$ROOT_PREFIX/usr/local/bin/$APP"
  write_install_conf

  create_env_file
  create_database
  local open_keys k
  open_keys="$(grep -E '=CHANGE_ME' "$ENV_FILE" | cut -d= -f1 || true)"
  if [ -n "$open_keys" ]; then
    warn "In $ENV_FILE fehlen noch Werte:"
    for k in $open_keys; do warn "  - $k"; done
    warn "Ausfüllen und die Installation erneut starten."
    exit 2
  fi
  load_port

  case "$HOSTING" in
    hestia)  setup_nginx_hestia ;;
    webhost) setup_nginx_webhost ;;
    *)       setup_nginx_plain ;;
  esac

  if ! cmp -s "$BUNDLE/conf/$APP.service" "$SYSTEMD_DIR/$SERVICE.service"; then
    step "Installiere systemd-Unit $SERVICE.service"
    install -m 644 "$BUNDLE/conf/$APP.service" "$SYSTEMD_DIR/$SERVICE.service"
    systemctl daemon-reload
  fi
  systemctl is-enabled --quiet "$SERVICE" 2>/dev/null || systemctl enable --quiet "$SERVICE"

  place_and_activate "$BUNDLE" "$VERSION"
  register_backup
  echo "✓   $APP $VERSION läuft für $DOMAIN (Port $APP_PORT, $(hosting_label)). Verwaltung: $APP status | logs | restart | rollback"
}

cmd_update() {
  [ $# -eq 0 ] || die "update nimmt keine Optionen."
  require_bundle
  require_installed
  load_install_conf
  load_port
  step "Aktualisiere $APP $(current_version) → $VERSION"
  # Skript und Vorlagen mitziehen, Konfiguration und Daten bleiben unangetastet
  install_bin_files
  pre_deploy_backup
  case "$HOSTING" in
    hestia)  setup_nginx_hestia ;;
    webhost) command -v webhost >/dev/null 2>&1 || die "HOSTING=webhost, aber webhost ist nicht installiert."
             setup_nginx_webhost ;;
  esac
  if ! cmp -s "$BUNDLE/conf/$APP.service" "$SYSTEMD_DIR/$SERVICE.service"; then
    install -m 644 "$BUNDLE/conf/$APP.service" "$SYSTEMD_DIR/$SERVICE.service"
    systemctl daemon-reload
  fi
  place_and_activate "$BUNDLE" "$VERSION"
  echo "✓   $APP $VERSION läuft."
}

cmd_rollback() {
  require_installed
  load_install_conf
  load_port
  local cur prev
  cur="$(current_version)"
  prev="$(previous_version)"
  [ -n "$prev" ] && [ -d "$RELEASES/$prev" ] || die "Kein vorheriges Release vorhanden."
  [ "$prev" != "$cur" ] || die "$prev ist bereits aktiv."
  step "Rollback $cur → $prev"
  start_version "$prev" "$cur"
  sync_frontend "$prev"
  [ -z "$cur" ] || echo "$cur" >"$BASE/previous"
  echo "✓   Rollback auf $prev abgeschlossen."
}

# ---------------------------------------------------------------- Umstellen HestiaCP ↔ webhost

# Bestehende Hestia-Installation auf webhost: Domain importieren (Webroot, Aliase, Snippets,
# Zertifikat), aktivieren (Hestias nginx-Dateien der Domain gehen beiseite), HOSTING=webhost.
# Erneut aufrufbar: eine schon importierte Domain wird nur noch aktiviert.
cmd_migrate_webhost() {
  [ $# -eq 0 ] || die "migrate-webhost nimmt keine Optionen."
  require_installed
  load_install_conf
  load_port
  command -v webhost >/dev/null 2>&1 || die "webhost ist hier nicht installiert (docs/dockpanel-migration.md)."
  [ -n "$DOMAIN" ] || die "Keine DOMAIN in $INSTALL_CONF."
  case "$HOSTING" in
    hestia) [ -n "$HESTIA_USER" ] || die "Kein HESTIA_USER in $INSTALL_CONF." ;;
    webhost) info "$APP läuft schon über webhost – prüfe Domain und Oberfläche." ;;
    *) die "migrate-webhost geht nur von einer HestiaCP-Installation aus (HOSTING=$HOSTING)." ;;
  esac
  step "Stelle $DOMAIN auf webhost um"
  webhost_template_put "$SCRIPT_DIR"
  if webhost show "$DOMAIN" >/dev/null 2>&1; then
    info "$DOMAIN ist in webhost schon angelegt – kein erneuter Import."
  else
    [ -n "$HESTIA_USER" ] || die "$DOMAIN fehlt in webhost und HESTIA_USER ist leer."
    webhost import-hestia "$HESTIA_USER" "$DOMAIN" --template "$APP" --port "$APP_PORT" \
      || die "webhost import-hestia $HESTIA_USER $DOMAIN fehlgeschlagen – HestiaCP bedient weiter."
  fi
  if [ "$(webhost_field PORT)" != "$APP_PORT" ]; then
    webhost set "$DOMAIN" "PORT=$APP_PORT" || die "webhost set $DOMAIN PORT=$APP_PORT fehlgeschlagen."
  fi
  webhost activate "$DOMAIN" \
    || die "webhost activate $DOMAIN fehlgeschlagen – HestiaCP bedient weiter (Rückweg: webhost deactivate $DOMAIN)."
  HOSTING=webhost
  write_install_conf
  # Seit dem Import kann ein Update ins alte public_html gegangen sein – aktuelles Release nachziehen
  local cur
  cur="$(current_version)"
  [ -z "$cur" ] || sync_frontend "$cur"
  step "webhost: Zertifikat für $DOMAIN (Let's Encrypt)"
  webhost ssl "$DOMAIN" \
    || warn "Let's Encrypt für $DOMAIN fehlgeschlagen – übernommenes Hestia-Zertifikat bleibt aktiv; später: webhost ssl $DOMAIN"
  echo "✓   $DOMAIN läuft über webhost (HOSTING=webhost). Rückweg: $APP migrate-hestia"
}

# Rückweg: webhost-vhost entfernen, Hestias nginx-Dateien zurück, Oberfläche wieder ins public_html
cmd_migrate_hestia() {
  [ $# -eq 0 ] || die "migrate-hestia nimmt keine Optionen."
  require_installed
  load_install_conf
  load_port
  [ "$HOSTING" = webhost ] || die "migrate-hestia geht nur von HOSTING=webhost aus (jetzt: $HOSTING)."
  [ -n "$HESTIA_USER" ] || die "Kein HESTIA_USER in $INSTALL_CONF – die Installation kam nicht aus HestiaCP."
  [ -x "$HBIN/v-list-web-domain" ] || die "HestiaCP ist hier nicht (mehr) installiert."
  command -v webhost >/dev/null 2>&1 || die "webhost ist hier nicht installiert."
  step "Stelle $DOMAIN zurück auf HestiaCP"
  webhost deactivate "$DOMAIN" || die "webhost deactivate $DOMAIN fehlgeschlagen."
  HOSTING=hestia
  write_install_conf
  local cur
  cur="$(current_version)"
  [ -z "$cur" ] || sync_frontend "$cur"
  echo "✓   $DOMAIN läuft wieder über HestiaCP (HOSTING=hestia)."
}

# ---------------------------------------------------------------- Einstieg

cmd="${1:-}"
[ $# -eq 0 ] || shift
case "$cmd" in
  help|-h|--help|'') usage; exit 0 ;;
esac
[ "$(id -u)" -eq 0 ] || die "setup.sh muss als root laufen."
case "$cmd" in
  install)  cmd_install "$@" ;;
  update)   cmd_update "$@" ;;
  rollback) cmd_rollback ;;
  status)   require_installed; load_install_conf; load_port; print_status ;;
  logs)     exec journalctl -u "$SERVICE" -f -n 100 ;;
  restart)  require_installed; systemctl restart "$SERVICE"; echo "✓   $SERVICE neu gestartet." ;;
  backup)   require_installed; cmd_backup "$@" ;;
  migrate-webhost) cmd_migrate_webhost "$@" ;;
  migrate-hestia)  cmd_migrate_hestia "$@" ;;
  *) usage >&2; die "Unbekannter Befehl: $cmd" ;;
esac
