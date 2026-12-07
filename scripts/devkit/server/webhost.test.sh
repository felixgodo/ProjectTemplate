#!/usr/bin/env bash
# Erwartete nginx-/SQL-Texte stehen absichtlich in einfachen Anführungszeichen.
# shellcheck disable=SC2016
# Tests für webhost: alle Pfade unter WEBHOST_ROOT=<tmp>, Attrappen für nginx, systemctl,
# certbot, mysql und ss in einem eigenen PATH. Läuft mit /bin/bash 3.2 (macOS) und bash 5 (Debian).
#
#   bash scripts/devkit/server/webhost.test.sh

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
WEBHOST="$HERE/webhost"
TEMPLATES="$HERE/templates"

PASS=0
FAILED=0
CURRENT=''

T=$(mktemp -d "${TMPDIR:-/tmp}/webhost-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

# ---------------------------------------------------------------- Hilfen

t() { CURRENT=$1; }
pass() { PASS=$((PASS + 1)); }
bad() { FAILED=$((FAILED + 1)); printf 'FEHLER [%s] %s\n' "$CURRENT" "$*"; }

check_eq() { if [ "$1" = "$2" ]; then pass; else bad "$3: erwartet '$2', war '$1'"; fi; }
check_file() { if [ -f "$1" ]; then pass; else bad "Datei fehlt: ${1#"$ROOT"}"; fi; }
check_nofile() { if [ ! -e "$1" ]; then pass; else bad "Datei sollte fehlen: ${1#"$ROOT"}"; fi; }
check_grep() { if grep -qF -- "$2" "$1" 2>/dev/null; then pass; else bad "'$2' fehlt in ${1#"$ROOT"}"; fi; }
check_nogrep() { if grep -qF -- "$2" "$1" 2>/dev/null; then bad "'$2' sollte nicht in ${1#"$ROOT"} stehen"; else pass; fi; }

# wh <args…> – webhost ausführen; RC, OUT (stdout), ERR (stderr)
wh() {
  WEBHOST_ROOT=$ROOT PATH="$BIN:$PATH" NO_COLOR=1 FAKE_LOG="$LOG" "$WEBHOST" "$@" >"$T/out" 2>"$T/err"
  RC=$?
  OUT=$(cat "$T/out")
  ERR=$(cat "$T/err")
}
# wh_in <datei> <args…> – wie wh, stdin aus Datei
wh_in() {
  local in=$1
  shift
  WEBHOST_ROOT=$ROOT PATH="$BIN:$PATH" NO_COLOR=1 FAKE_LOG="$LOG" "$WEBHOST" "$@" <"$in" >"$T/out" 2>"$T/err"
  RC=$?
  OUT=$(cat "$T/out")
  ERR=$(cat "$T/err")
}
rc_is() {
  if [ "$RC" = "$1" ]; then pass; else bad "$2: Exit $RC statt $1. stderr: $ERR"; fi
}
log_count() { grep -c -- "$1" "$LOG" 2>/dev/null || true; }

# ---------------------------------------------------------------- Attrappen

BIN="$T/bin"
mkdir -p "$BIN"

cat >"$BIN/nginx" <<'EOF'
#!/bin/bash
echo "nginx $*" >>"$FAKE_LOG"
if [ "${FAKE_NGINX_FAIL:-0}" = 1 ]; then echo "nginx: [emerg] Testfehler" >&2; exit 1; fi
echo "nginx: configuration file test is successful" >&2
EOF

# id/chown: FAKE_UID=0 spielt root, chown wird nur protokolliert
cat >"$BIN/id" <<'EOF'
#!/bin/bash
if [ "$1" = -u ] && [ -n "${FAKE_UID:-}" ]; then echo "$FAKE_UID"; else exec /usr/bin/id "$@"; fi
EOF

cat >"$BIN/chown" <<'EOF'
#!/bin/bash
echo "chown $*" >>"$FAKE_LOG"
EOF

cat >"$BIN/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >>"$FAKE_LOG"
EOF

# certbot: legt ein Zertifikat unter $WEBHOST_ROOT/etc/letsencrypt/live/<cert-name>/ an
cat >"$BIN/certbot" <<'EOF'
#!/bin/bash
echo "certbot $*" >>"$FAKE_LOG"
[ "${FAKE_CERTBOT_FAIL:-0}" = 1 ] && exit 1
name=''
while [ $# -gt 0 ]; do
  [ "$1" = --cert-name ] && name=$2
  shift
done
dir="$WEBHOST_ROOT/etc/letsencrypt/live/$name"
mkdir -p "$dir"
cp "$FAKE_CERT" "$dir/fullchain.pem"
cp "$FAKE_KEY" "$dir/privkey.pem"
EOF

# mysql: protokolliert Argumente und stdin; Abfragen auf SCHEMATA/mysql.user aus FAKE_MYSQL_DBS/USERS
cat >"$BIN/mysql" <<'EOF'
#!/bin/bash
echo "mysql $*" >>"$FAKE_LOG"
q=''
while [ $# -gt 0 ]; do
  [ "$1" = -e ] && q=$2
  shift
done
if [ -n "$q" ]; then
  case "$q" in
    *SCHEMATA*) for n in ${FAKE_MYSQL_DBS:-}; do case "$q" in *"'$n'"*) echo "$n" ;; esac; done ;;
    *mysql.user*) for n in ${FAKE_MYSQL_USERS:-}; do case "$q" in *"'$n'"*) echo "$n" ;; esac; done ;;
  esac
  exit 0
fi
{ echo "--- SQL"; cat; } >>"$FAKE_LOG"
EOF

# ss: lauscht nur auf den Ports in FAKE_PORTS
cat >"$BIN/ss" <<'EOF'
#!/bin/bash
for p in ${FAKE_PORTS:-}; do echo "LISTEN 0 128 127.0.0.1:$p 0.0.0.0:*"; done
EOF
chmod +x "$BIN"/*

# Testzertifikate: eines lange gültig, eines läuft morgen ab
openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=test.example.org \
  -keyout "$T/key.pem" -out "$T/cert.pem" >/dev/null 2>&1 || { echo "openssl fehlt"; exit 1; }
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=short.example.org \
  -keyout "$T/key-short.pem" -out "$T/cert-short.pem" >/dev/null 2>&1
export FAKE_CERT="$T/cert.pem" FAKE_KEY="$T/key.pem"

# fresh [<webhost.conf-zeilen>] – neuer, leerer Server-Baum
N=0
fresh() {
  N=$((N + 1))
  ROOT="$T/root$N"
  LOG="$T/log$N"
  : >"$LOG"
  mkdir -p "$ROOT/etc/webhost/templates" "$ROOT/etc/nginx/conf.d"
  cp "$TEMPLATES"/*.conf "$ROOT/etc/webhost/templates/"
  {
    echo "LISTEN_IP=${1-88.198.39.62}"
    echo "ACME_EMAIL=admin@example.org"
    echo "WEB_BASE=/srv/www"
  } >"$ROOT/etc/webhost/webhost.conf"
  unset FAKE_NGINX_FAIL FAKE_CERTBOT_FAIL FAKE_MYSQL_DBS FAKE_MYSQL_USERS FAKE_PORTS
}
VH() { printf '%s' "$ROOT/etc/nginx/conf.d/wh-$1.conf"; }
ST() { printf '%s' "$ROOT/etc/webhost/domains/$1.conf"; }

# ---------------------------------------------------------------- add

t "add staged"
fresh
wh add app.example.org --template spa-api --port 8081 --alias www.app.example.org --staged
rc_is 0 "add --staged"
check_file "$(ST app.example.org)"
check_grep "$(ST app.example.org)" "STATE=staged"
check_grep "$(ST app.example.org)" "PORT=8081"
check_grep "$(ST app.example.org)" 'ALIASES=www.app.example.org'
check_grep "$(ST app.example.org)" "CERT=none"
check_nofile "$(VH app.example.org)"
if [ -d "$ROOT/srv/www/app.example.org/public_html" ]; then pass; else bad "Webroot nicht angelegt"; fi
check_eq "$(log_count certbot)" 0 "kein certbot bei --staged"

t "add active mit ssl"
fresh
wh add site.example.org --template static --alias www.site.example.org --alias www.site.example.org
rc_is 0 "add aktiv"
check_grep "$(ST site.example.org)" "STATE=active"
check_grep "$(ST site.example.org)" "CERT=letsencrypt"
check_grep "$(ST site.example.org)" 'ALIASES=www.site.example.org'
check_grep "$LOG" "certbot certonly --webroot -w /var/www/acme --cert-name site.example.org -d site.example.org -d www.site.example.org --key-type rsa --non-interactive --agree-tos -m admin@example.org --deploy-hook systemctl reload nginx"
check_grep "$(VH site.example.org)" "ssl_certificate     /etc/letsencrypt/live/site.example.org/fullchain.pem;"
check_grep "$(VH site.example.org)" "server_name site.example.org www.site.example.org;"
check_grep "$(VH site.example.org)" "include /etc/webhost/domains/site.example.org/ssl.d/*.conf;"
check_grep "$(VH site.example.org)" "root /var/www/acme;"
check_grep "$(VH site.example.org)" 'return 301 https://$host$request_uri;'
check_nogrep "$(VH site.example.org)" "%"
check_nogrep "$(VH site.example.org)" "$ROOT"
check_grep "$LOG" "systemctl reload nginx"
wh add site.example.org --template static --alias www.site.example.org
rc_is 0 "add erneut gleich"
wh add site.example.org --template spa
rc_is 1 "add erneut mit anderen Werten"

t "add --no-ssl, Port-Pflicht, Alias-Konflikt"
fresh
wh add api.example.org --template proxy
rc_is 3 "proxy ohne Port"
wh add api.example.org --template proxy --port 9000 --no-ssl
rc_is 0 "add --no-ssl"
check_eq "$(log_count certbot)" 0 "kein certbot bei --no-ssl"
check_grep "$(VH api.example.org)" "Noch kein Zertifikat"
check_nogrep "$(VH api.example.org)" "listen 88.198.39.62:443 ssl;"
wh add other.example.org --template static --alias api.example.org --no-ssl
rc_is 1 "Alias einer anderen Domain"
wh add x.example.org --template gibtsnicht --no-ssl
rc_is 1 "unbekannte Vorlage"

t "add mit fehlschlagendem nginx -t"
fresh
export FAKE_NGINX_FAIL=1
wh add broken.example.org --template static --no-ssl
rc_is 1 "nginx -t schlägt fehl"
check_nofile "$(ST broken.example.org)"
check_nofile "$(VH broken.example.org)"
unset FAKE_NGINX_FAIL

# ---------------------------------------------------------------- listen

t "listen mit LISTEN_IP"
fresh "88.198.39.62"
wh add l.example.org --template static
check_grep "$(VH l.example.org)" "listen 88.198.39.62:80;"
check_grep "$(VH l.example.org)" "listen [::]:80;"
check_grep "$(VH l.example.org)" "    listen 88.198.39.62:443 ssl;"
check_grep "$(VH l.example.org)" "    listen [::]:443 ssl;"

t "listen ohne LISTEN_IP"
fresh ""
wh add l.example.org --template static
check_grep "$(VH l.example.org)" "    listen 80;"
check_grep "$(VH l.example.org)" "    listen 443 ssl;"
check_grep "$(VH l.example.org)" "    listen [::]:443 ssl;"
check_nogrep "$(VH l.example.org)" "88.198.39.62"

t "listen mit LISTEN_IP6=none und eigener IPv6"
fresh ""
echo "LISTEN_IP6=none" >>"$ROOT/etc/webhost/webhost.conf"
wh add l.example.org --template static
check_nogrep "$(VH l.example.org)" "[::]"
fresh "1.2.3.4"
echo "LISTEN_IP6=2a01:4f8:a0:141c::2" >>"$ROOT/etc/webhost/webhost.conf"
wh add l.example.org --template static
check_grep "$(VH l.example.org)" "listen [2a01:4f8:a0:141c::2]:443 ssl;"

# ---------------------------------------------------------------- render

t "render idempotent und --check"
fresh
wh add r.example.org --template spa-api --port 8080
wh add s.example.org --template spa --staged
reloads=$(log_count "systemctl reload nginx")
wh render
rc_is 0 "render"
check_eq "$(log_count "systemctl reload nginx")" "$reloads" "render ohne Änderung lädt nginx nicht neu"
cp "$(VH r.example.org)" "$T/vh-before"
wh render r.example.org
if cmp -s "$T/vh-before" "$(VH r.example.org)"; then pass; else bad "render ändert vhost ohne Grund"; fi
wh render --check
rc_is 0 "render --check ohne Abweichung"
echo "# von Hand" >>"$(VH r.example.org)"
wh render --check
rc_is 2 "render --check mit Abweichung"
wh render r.example.org --check
rc_is 2 "render --check einzelne Domain"
wh render
rc_is 0 "render repariert"
wh render --check
rc_is 0 "danach wieder sauber"
echo "server {}" >"$ROOT/etc/nginx/conf.d/wh-orphan.example.org.conf"
wh render --check
rc_is 2 "verwaister vhost"
wh render
check_nofile "$ROOT/etc/nginx/conf.d/wh-orphan.example.org.conf"
check_grep "$(VH r.example.org)" "proxy_pass         http://127.0.0.1:8080;"
check_grep "$(VH r.example.org)" 'add_header Cache-Control "public, immutable";'
check_grep "$(VH r.example.org)" 'try_files $uri $uri/ /index.html;'
check_grep "$(VH r.example.org)" "deny all;"
wh show r.example.org
rc_is 0 "show"
case "$OUT" in *"STATE=active"*) pass ;; *) bad "show: kein KEY=VALUE auf stdout" ;; esac
case "$ERR" in *"try_files \$uri \$uri/ /index.html;"*) pass ;; *) bad "show zeigt vhost nicht" ;; esac

# ---------------------------------------------------------------- snippet

t "snippet put/rm/list mit Rollback"
fresh
wh add sn.example.org --template static
printf 'location /seo/ { proxy_pass http://127.0.0.1:8887; }\n' >"$T/seo.conf"
wh snippet put sn.example.org seo "$T/seo.conf"
rc_is 0 "snippet put"
SN="$ROOT/etc/webhost/domains/sn.example.org/ssl.d/seo.conf"
check_file "$SN"
reloads=$(log_count "systemctl reload nginx")
wh snippet put sn.example.org seo "$T/seo.conf"
check_eq "$(log_count "systemctl reload nginx")" "$reloads" "gleiches Snippet lädt nginx nicht neu"
printf 'location /neu/ { return 204; }\n' >"$T/neu.conf"
export FAKE_NGINX_FAIL=1
wh snippet put sn.example.org seo "$T/neu.conf"
rc_is 1 "snippet put mit nginx-Fehler"
if cmp -s "$T/seo.conf" "$SN"; then pass; else bad "Snippet nicht zurückgelegt"; fi
wh snippet put sn.example.org extra "$T/neu.conf"
rc_is 1 "neues Snippet mit nginx-Fehler"
check_nofile "$ROOT/etc/webhost/domains/sn.example.org/ssl.d/extra.conf"
wh snippet rm sn.example.org seo
rc_is 1 "snippet rm mit nginx-Fehler"
check_file "$SN"
unset FAKE_NGINX_FAIL
wh_in "$T/neu.conf" snippet put sn.example.org redirect - --http
rc_is 0 "snippet put von stdin, --http"
check_file "$ROOT/etc/webhost/domains/sn.example.org/http.d/redirect.conf"
wh snippet list sn.example.org
case "$OUT" in *"ssl     seo"*"http    redirect"*) pass ;; *) bad "snippet list: $OUT" ;; esac
wh snippet rm sn.example.org seo
rc_is 0 "snippet rm"
check_nofile "$SN"
wh snippet rm sn.example.org seo
rc_is 0 "snippet rm erneut (idempotent)"
if ls "$ROOT/var/backups/webhost/txn" >/dev/null 2>&1; then pass; else bad "keine Sicherung des alten Stands"; fi

# ---------------------------------------------------------------- Namensprüfung

t "ungültige Namen"
fresh
for d in "../etc" "a b.example.org" "-x.example.org" ".x.example.org" "x..example.org" "X.example.org" \
         "x.example.org/../y" "x.example.org;rm" "nodot" "x.example.org-"; do
  wh add "$d" --template static --no-ssl
  rc_is 3 "Domain '$d' abgelehnt"
done
check_eq "$(find "$ROOT/etc/webhost/domains" -type f 2>/dev/null | wc -l | tr -d ' ')" 0 "keine Datei angelegt"
wh add ok.example.org --template static --no-ssl
for n in "../x" "a b" "a/b" "A" "x.conf" ""; do
  wh snippet put ok.example.org "$n" "$T/seo.conf"
  rc_is 3 "Snippet '$n' abgelehnt"
done
wh template put "../evil" "$TEMPLATES/static.conf"
rc_is 3 "Vorlagenname mit ../"
wh add y.example.org --template "../static" --no-ssl
rc_is 3 "Vorlage mit ../ bei add"
wh add y.example.org --template static --alias "*.example.org" --no-ssl
rc_is 3 "Wildcard-Alias"
wh add y.example.org --template static --root "/srv/www/../etc" --no-ssl
rc_is 3 "Webroot mit .."
wh add y.example.org --template static --owner 'root;id' --no-ssl
rc_is 3 "Besitzer mit ;"
wh set ok.example.org 'PORT=1;id'
rc_is 3 "set mit ungültigem Port"
wh set ok.example.org ROOT=/tmp
rc_is 3 "set ROOT nicht erlaubt"

t "manipulierte Zustandsdatei wird nicht ausgeführt"
fresh
wh add m.example.org --template static --no-ssl
printf 'TEMPLATE=static\nALIASES=$(touch %s/pwned)\nOWNER=www-data\nROOT=/srv/www/m\nSTATE=active\nCERT=none\n' "$T" \
  >"$(ST m.example.org)"
wh root m.example.org
rc_is 1 "unzulässiger Wert erkannt"
check_nofile "$T/pwned"

# ---------------------------------------------------------------- set, root, owner, cert

t "set, root, owner, cert"
fresh
wh add set.example.org --template spa-api --port 8080 --owner deploy --no-ssl
wh set set.example.org PORT=8090 "ALIASES=www.set.example.org alt.example.org"
rc_is 0 "set"
check_grep "$(ST set.example.org)" "PORT=8090"
check_grep "$(ST set.example.org)" 'ALIASES=www.set.example.org\ alt.example.org'
check_grep "$(VH set.example.org)" "server_name set.example.org www.set.example.org alt.example.org;"
wh set set.example.org TEMPLATE=static OWNER=www-data
rc_is 0 "set TEMPLATE/OWNER"
check_grep "$(ST set.example.org)" "TEMPLATE=static"
wh set set.example.org FOO=bar
rc_is 3 "set unbekannter Schlüssel"
wh root set.example.org
rc_is 0 "root"
check_eq "$OUT" "/srv/www/set.example.org/public_html" "root auf stdout"
wh owner set.example.org
check_eq "$OUT" "www-data" "owner auf stdout"
wh cert set.example.org
rc_is 2 "cert ohne Zertifikat"
mkdir -p "$ROOT/etc/webhost/certs/set.example.org"
cp "$T/cert.pem" "$ROOT/etc/webhost/certs/set.example.org/fullchain.pem"
cp "$T/key.pem" "$ROOT/etc/webhost/certs/set.example.org/privkey.pem"
wh cert set.example.org
rc_is 0 "cert importiert"
check_eq "$OUT" "/etc/webhost/certs/set.example.org" "cert importiert auf stdout"
wh ssl set.example.org
rc_is 0 "ssl"
wh cert set.example.org
check_eq "$OUT" "/etc/letsencrypt/live/set.example.org" "letsencrypt hat Vorrang"
check_grep "$(ST set.example.org)" "CERT=letsencrypt"
check_grep "$(VH set.example.org)" "/etc/letsencrypt/live/set.example.org/privkey.pem"
wh list
rc_is 0 "list"
case "$OUT" in *"set.example.org"*"static"*"active"*"letsencrypt 20"*) pass ;; *) bad "list: $OUT" ;; esac
wh root nix.example.org
rc_is 1 "root unbekannte Domain"

t "ssl fehlgeschlagen und staged"
fresh
wh add f.example.org --template static --staged
wh ssl f.example.org
rc_is 1 "ssl bei staged"
wh activate f.example.org
export FAKE_CERTBOT_FAIL=1
wh ssl f.example.org
rc_is 1 "certbot schlägt fehl"
check_grep "$(ST f.example.org)" "CERT=none"
unset FAKE_CERTBOT_FAIL

# ---------------------------------------------------------------- template put

t "template put rendert betroffene Domains"
fresh
wh add tp.example.org --template static --no-ssl
mkdir -p "$ROOT/etc/webhost/certs/tp.example.org"
cp "$T/cert.pem" "$ROOT/etc/webhost/certs/tp.example.org/fullchain.pem"
cp "$T/key.pem" "$ROOT/etc/webhost/certs/tp.example.org/privkey.pem"
wh render tp.example.org
{ cat "$TEMPLATES/static.conf"; echo "# eigene Vorlage"; } | sed 's/static/meine/' >"$T/meine.conf"
wh template put meine "$T/meine.conf"
rc_is 0 "template put"
wh set tp.example.org TEMPLATE=meine
check_grep "$(VH tp.example.org)" "# eigene Vorlage"
printf '%s\n' "$(cat "$T/meine.conf")" "# Version 2" >"$T/meine2.conf"
wh template put meine "$T/meine2.conf"
check_grep "$(VH tp.example.org)" "# Version 2"
export FAKE_NGINX_FAIL=1
printf '%s\n' "$(cat "$T/meine.conf")" "# Version 3" >"$T/meine3.conf"
wh template put meine "$T/meine3.conf"
rc_is 1 "template put mit nginx-Fehler"
check_nogrep "$(VH tp.example.org)" "# Version 3"
check_nogrep "$ROOT/etc/webhost/templates/meine.conf" "# Version 3"
unset FAKE_NGINX_FAIL
echo "server { }" >"$T/ohne.conf"
wh template put ohne "$T/ohne.conf"
rc_is 1 "Vorlage ohne %listen_ssl%"

# ---------------------------------------------------------------- Hestia: import, activate, deactivate

# hestia_tree <user> <domain> – nachgebauter Hestia-Baum
hestia_tree() {
  local u=$1 d=$2 c="$ROOT/home/$1/conf/web/$2"
  mkdir -p "$ROOT/home/$u/web/$d/public_html/assets" "$c/ssl" "$ROOT/usr/local/hestia/data/users/$u" \
    "$ROOT/etc/nginx/conf.d/domains"
  echo "<h1>$d</h1>" >"$ROOT/home/$u/web/$d/public_html/index.html"
  echo "app" >"$ROOT/home/$u/web/$d/public_html/assets/app.js"
  printf 'location /seo/ { proxy_pass http://127.0.0.1:8887; }\n' >"$c/nginx.ssl.conf_spot-seo"
  printf 'location /alt/ { alias /home/%s/web/%s/alt/; }\n' "$u" "$d" >"$c/nginx.ssl.conf_alt_pfad"
  printf 'location /x/ { return 204; }\n' >"$c/nginx.conf_redirect"
  printf 'add_header Strict-Transport-Security "max-age=31536000";\n' >"$c/nginx.hsts.conf"
  sed -n '/BEGIN CERT/,/END CERT/p' "$T/cert.pem" >"$c/ssl/$d.crt"
  printf 'NOT-A-REAL-CA\n' >"$c/ssl/$d.ca"
  cp "$T/key.pem" "$c/ssl/$d.key"
  {
    echo "DOMAIN='other.de' IP='88.198.39.62' ALIAS='www.other.de' TPL='default' SSL='yes'"
    echo "DOMAIN='$d' IP='88.198.39.62' IP6='' CUSTOM_DOCROOT='' ALIAS='www.$d,*.$d' TPL='default' PROXY='scriptpress' SSL='yes' SUSPENDED='no' TIME='12:00:00' DATE='2025-01-01'"
  } >"$ROOT/usr/local/hestia/data/users/$u/web.conf"
  echo "# hestia $d" >"$ROOT/etc/nginx/conf.d/domains/$d.conf"
  echo "# hestia ssl $d" >"$ROOT/etc/nginx/conf.d/domains/$d.ssl.conf"
}

t "import-hestia"
fresh
hestia_tree felixoben hp.example.org
wh import-hestia felixoben hp.example.org --template spa-api --port 8100 --dry-run
rc_is 0 "import --dry-run"
check_nofile "$(ST hp.example.org)"
check_nofile "$ROOT/srv/www/hp.example.org/public_html/index.html"
wh import-hestia felixoben hp.example.org --template spa-api --port 8100
rc_is 0 "import"
check_grep "$(ST hp.example.org)" "STATE=staged"
check_grep "$(ST hp.example.org)" "ALIASES=www.hp.example.org"
check_grep "$(ST hp.example.org)" "CERT=imported"
check_grep "$(ST hp.example.org)" "OWNER=felixoben"
check_grep "$(ST hp.example.org)" "PORT=8100"
check_file "$ROOT/srv/www/hp.example.org/public_html/assets/app.js"
check_file "$ROOT/etc/webhost/domains/hp.example.org/ssl.d/spot-seo.conf"
check_file "$ROOT/etc/webhost/domains/hp.example.org/ssl.d/alt_pfad.conf"
check_file "$ROOT/etc/webhost/domains/hp.example.org/http.d/redirect.conf"
check_nofile "$ROOT/etc/webhost/domains/hp.example.org/ssl.d/nginx.hsts.conf"
check_grep "$ROOT/etc/webhost/certs/hp.example.org/fullchain.pem" "BEGIN CERTIFICATE"
check_grep "$ROOT/etc/webhost/certs/hp.example.org/fullchain.pem" "NOT-A-REAL-CA"
check_file "$ROOT/etc/webhost/certs/hp.example.org/privkey.pem"
case "$(ls -l "$ROOT/etc/webhost/certs/hp.example.org/privkey.pem")" in -rw-------*) pass ;; *) bad "privkey nicht 0600" ;; esac
case "$ERR" in *"*.hp.example.org"*"übersprungen"*) pass ;; *) bad "Wildcard-Alias nicht gemeldet" ;; esac
case "$ERR" in *"alt_pfad"*"/home/felixoben/"*) pass ;; *) bad "Hestia-Pfad im Snippet nicht gemeldet" ;; esac
check_nofile "$(VH hp.example.org)"
check_file "$ROOT/etc/nginx/conf.d/domains/hp.example.org.conf"
FAKE_UID=0 wh import-hestia felixoben hp.example.org --template spa-api --port 8100
rc_is 0 "import erneut (staged)"
check_grep "$LOG" "chown felixoben: $ROOT/srv/www/hp.example.org"
wh import-hestia felixoben gibtsnicht.example.org --template static
rc_is 1 "Domain nicht in web.conf"
wh import-hestia '../x' hp.example.org --template static
rc_is 3 "ungültiger Hestia-Benutzer"

t "activate/deactivate"
wh activate hp.example.org
rc_is 0 "activate"
check_grep "$(ST hp.example.org)" "STATE=active"
check_grep "$(VH hp.example.org)" "ssl_certificate     /etc/webhost/certs/hp.example.org/fullchain.pem;"
check_grep "$(VH hp.example.org)" "proxy_pass         http://127.0.0.1:8100;"
check_nofile "$ROOT/etc/nginx/conf.d/domains/hp.example.org.conf"
check_nofile "$ROOT/etc/nginx/conf.d/domains/hp.example.org.ssl.conf"
check_grep "$ROOT/var/backups/webhost/hestia-nginx/hp.example.org.conf" "# hestia hp.example.org"
check_grep "$ROOT/var/backups/webhost/hestia-nginx/hp.example.org.ssl.conf" "# hestia ssl"
wh activate hp.example.org
rc_is 0 "activate erneut"
wh import-hestia felixoben hp.example.org --template spa-api --port 8100
rc_is 1 "import bei aktiver Domain"
wh deactivate hp.example.org
rc_is 0 "deactivate"
check_grep "$(ST hp.example.org)" "STATE=staged"
check_nofile "$(VH hp.example.org)"
check_grep "$ROOT/etc/nginx/conf.d/domains/hp.example.org.conf" "# hestia hp.example.org"
check_grep "$ROOT/etc/nginx/conf.d/domains/hp.example.org.ssl.conf" "# hestia ssl"
check_nofile "$ROOT/var/backups/webhost/hestia-nginx/hp.example.org.conf"
export FAKE_NGINX_FAIL=1
wh activate hp.example.org
rc_is 1 "activate mit nginx-Fehler"
check_grep "$(ST hp.example.org)" "STATE=staged"
check_nofile "$(VH hp.example.org)"
check_file "$ROOT/etc/nginx/conf.d/domains/hp.example.org.conf"
check_file "$ROOT/etc/nginx/conf.d/domains/hp.example.org.ssl.conf"
check_nofile "$ROOT/var/backups/webhost/hestia-nginx/hp.example.org.ssl.conf"
unset FAKE_NGINX_FAIL

# ---------------------------------------------------------------- rm

t "rm"
fresh
wh add rm.example.org --template static
printf 'location /a/ { return 204; }\n' >"$T/a.conf"
wh snippet put rm.example.org a "$T/a.conf"
wh rm rm.example.org --keep-files
rc_is 0 "rm --keep-files"
check_nofile "$(ST rm.example.org)"
check_nofile "$(VH rm.example.org)"
check_nofile "$ROOT/etc/webhost/domains/rm.example.org/ssl.d/a.conf"
if [ -d "$ROOT/srv/www/rm.example.org/public_html" ]; then pass; else bad "--keep-files löscht Webroot"; fi
wh add rm.example.org --template static
wh rm rm.example.org
rc_is 0 "rm"
if [ -d "$ROOT/srv/www/rm.example.org" ]; then bad "Webroot nicht gelöscht"; else pass; fi

# ---------------------------------------------------------------- db

t "db add/exists"
fresh
wh db add felixoben_shop
rc_is 0 "db add"
case "$OUT" in
  "DB_NAME=felixoben_shop"$'\n'"DB_USER=felixoben_shop"$'\n'"DB_PASSWORD="*) pass ;;
  *) bad "db add Ausgabe: $OUT" ;;
esac
pw=${OUT##*DB_PASSWORD=}
check_eq "${#pw}" 48 "Passwortlänge"
check_grep "$LOG" 'CREATE DATABASE IF NOT EXISTS `felixoben_shop` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;'
check_grep "$LOG" "CREATE USER IF NOT EXISTS 'felixoben_shop'@'localhost' IDENTIFIED BY '$pw';"
check_grep "$LOG" "GRANT ALL PRIVILEGES ON \`felixoben\\_shop\`.* TO 'felixoben_shop'@'localhost';"
check_grep "$LOG" "mysql --protocol=socket -u root"
check_nogrep "$LOG" "mysql --protocol=socket -u root -N -B -e CREATE"
wh db add shop2 --user shopuser
check_grep "$LOG" "'shopuser'@'localhost'"
export FAKE_MYSQL_DBS="felixoben_shop"
wh db add felixoben_shop
rc_is 2 "db add bei bestehender DB"
check_eq "$OUT" "" "kein Passwort bei bestehender DB"
wh db exists felixoben_shop
rc_is 0 "db exists"
wh db exists gibtsnicht
rc_is 2 "db exists fehlt"
export FAKE_MYSQL_USERS="altuser"
wh db add neu --user altuser
rc_is 2 "db add bei bestehendem Benutzer"
wh db add "x;drop"
rc_is 3 "DB-Name mit ;"
wh db add "$(printf 'a%.0s' $(seq 1 65))"
rc_is 3 "DB-Name über 64 Zeichen"
wh db add "$(printf 'b%.0s' $(seq 1 40))"
rc_is 3 "Benutzer über 32 Zeichen ohne --user"
wh db add Groß
rc_is 3 "DB-Name mit Großbuchstaben"

# ---------------------------------------------------------------- doctor, mail, Benutzung

t "doctor"
fresh
wh add d1.example.org --template spa-api --port 8080
export FAKE_PORTS="8080"
wh doctor
rc_is 0 "doctor ohne Befunde"
cp "$T/cert-short.pem" "$ROOT/etc/letsencrypt/live/d1.example.org/fullchain.pem"
wh doctor
rc_is 2 "doctor: Zertifikat läuft ab"
case "$ERR" in *"weniger als 14 Tagen"*) pass ;; *) bad "doctor meldet Ablauf nicht: $ERR" ;; esac
cp "$T/cert.pem" "$ROOT/etc/letsencrypt/live/d1.example.org/fullchain.pem"
export FAKE_PORTS=""
wh doctor
rc_is 2 "doctor: Port tot"
export FAKE_NGINX_FAIL=1 FAKE_PORTS="8080"
wh doctor
rc_is 1 "doctor: nginx -t"
unset FAKE_NGINX_FAIL FAKE_PORTS

t "mail und Benutzung"
fresh
MAILDIR="$T/maildir"
mkdir -p "$MAILDIR"
cp "$WEBHOST" "$MAILDIR/webhost"
printf '#!/bin/bash\necho "webhost-mail $*"\n' >"$MAILDIR/webhost-mail"
chmod +x "$MAILDIR/webhost" "$MAILDIR/webhost-mail"
out=$(WEBHOST_ROOT=$ROOT "$MAILDIR/webhost" mail exists a@b.de 2>&1)
check_eq "$out" "webhost-mail exists a@b.de" "mail → webhost-mail"
wh
rc_is 3 "ohne Befehl"
wh gibtsnicht
rc_is 3 "unbekannter Befehl"
wh help
rc_is 0 "help"
wh add a.example.org --template static --unbekannt
rc_is 3 "unbekannte Option"

# ---------------------------------------------------------------- Ergebnis

echo
if [ "$FAILED" -eq 0 ]; then
  echo "webhost: alle $PASS Prüfungen bestanden."
  exit 0
fi
echo "webhost: $FAILED von $((PASS + FAILED)) Prüfungen fehlgeschlagen."
exit 1
