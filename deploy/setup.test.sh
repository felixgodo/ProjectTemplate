#!/usr/bin/env bash
# Test für setup.sh, webhost-Weg: install, update, migrate-webhost, migrate-hestia, status mit
# alter install.conf. Läuft ohne root in einem tmp-Verzeichnis (SETUP_ROOT); webhost, systemctl,
# curl, java, id, chown, ss und journalctl sind Attrappen in PATH, webhost protokolliert jeden Aufruf.
#
#   deploy/setup.test.sh            Exit 0 = alles ok
#
# Nicht abgedeckt: Hestia-Weg (grep -P, v-*-Befehle) und plain-Weg (echtes nginx).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
APP=projecttemplate
DOMAIN=app.example.org
T="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/setup-test.XXXXXX")" && pwd -P)"
trap 'rm -rf "$T"' EXIT
FAILS=0

ok()   { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; FAILS=$((FAILS + 1)); }
check() { local msg="$1"; shift; if "$@"; then ok "$msg"; else fail "$msg"; fi; }
called() { grep -qxF -- "$*" "$T/webhost.log"; }
not_called() { ! grep -qF -- "$*" "$T/webhost.log"; }
conf_has() { grep -qx -- "$1" "$SETUP_ROOT/etc/$APP/install.conf"; }

# ---------------------------------------------------------------- Attrappen
mkdir -p "$T/bin" "$T/wh/domains" "$T/wh/templates" "$T/wh/www"
REAL_INSTALL="$(command -v install)"
REAL_MV="$(command -v mv)"

fake() { cat >"$T/bin/$1"; chmod +x "$T/bin/$1"; }

fake id <<'EOF'
#!/usr/bin/env bash
# id -u → 0 (root), id <user> → existiert
[ "${1:-}" = -u ] && { echo 0; exit 0; }
exit 0
EOF
fake systemctl <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$TEST_DIR/systemctl.log"
case "$1" in is-failed) exit 1 ;; esac
exit 0
EOF
fake journalctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
fake ss <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
fake chown <<'EOF'
#!/usr/bin/env bash
echo "chown $*" >>"$TEST_DIR/chown.log"
EOF
fake java <<'EOF'
#!/usr/bin/env bash
echo 'openjdk version "17.0.9" 2023-10-17' >&2
EOF
# Health-Check: antwortet mit der Version des aktiven Release
fake curl <<'EOF'
#!/usr/bin/env bash
v="$(sed -n 's/^version=//p' "$SETUP_ROOT/opt/projecttemplate/current/VERSION" 2>/dev/null)"
printf '{"version":"%s"}' "$v"
EOF
# install -o/-g geht ohne root nicht – Besitz weglassen
fake install <<EOF
#!/usr/bin/env bash
args=()
while [ \$# -gt 0 ]; do
  case "\$1" in -o|-g) shift 2 ;; *) args+=("\$1"); shift ;; esac
done
exec "$REAL_INSTALL" "\${args[@]}"
EOF
# macOS-mv kennt -T nicht: -h ersetzt den Symlink ebenso, statt in sein Ziel zu verschieben
if ! "$REAL_MV" --help 2>&1 | grep -q -- '-T'; then
  fake mv <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = -Tf ]; then
  shift
  if command -v gmv >/dev/null 2>&1; then exec gmv -Tf "\$@"; fi
  exec "$REAL_MV" -hf "\$@"
fi
exec "$REAL_MV" "\$@"
EOF
fi

# webhost: Zustand je Domain als KEY=VALUE-Datei, Aufrufe in webhost.log
fake webhost <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "webhost $*" >>"$TEST_DIR/webhost.log"
W="$TEST_DIR/wh"
st() { echo "$W/domains/$1.conf"; }
setkv() { local f; f="$(st "$1")"; grep -v "^$2=" "$f" >"$f.tmp" || true; echo "$2=$3" >>"$f.tmp"; mv "$f.tmp" "$f"; }
getkv() { sed -n "s/^$2=//p" "$(st "$1")"; }
case "$1" in
  show)   [ -f "$(st "$2")" ] || exit 2; cat "$(st "$2")" ;;
  template) cp "$4" "$W/templates/$3.conf" ;;
  add)
    d="$2"; shift 2; port=""; owner=""; tpl=""
    while [ $# -gt 0 ]; do case "$1" in --port) port="$2"; shift 2 ;; --owner) owner="$2"; shift 2 ;;
      --template) tpl="$2"; shift 2 ;; *) shift ;; esac; done
    mkdir -p "$W/www/$d"
    printf 'TEMPLATE=%s\nPORT=%s\nOWNER=%s\nROOT=%s\nSTATE=active\nCERT=none\n' "$tpl" "$port" "$owner" "$W/www/$d" >"$(st "$d")" ;;
  set)    setkv "$2" "${3%%=*}" "${3#*=}" ;;
  ssl)    setkv "$2" CERT letsencrypt ;;
  render) ;;
  root)   getkv "$2" ROOT ;;
  owner)  getkv "$2" OWNER ;;
  activate)   setkv "$2" STATE active ;;
  deactivate) setkv "$2" STATE staged ;;
  import-hestia)
    u="$2" d="$3"; shift 3; port=""
    while [ $# -gt 0 ]; do case "$1" in --port) port="$2"; shift 2 ;; *) shift ;; esac; done
    mkdir -p "$W/www/$d"
    cp -R "$SETUP_ROOT/home/$u/web/$d/public_html/." "$W/www/$d/"
    printf 'TEMPLATE=projecttemplate\nPORT=%s\nOWNER=%s\nROOT=%s\nSTATE=staged\nCERT=imported\n' "$port" "$u" "$W/www/$d" >"$(st "$d")" ;;
  db)
    [ ! -f "$SETUP_ROOT/.db-$3" ] || exit 2
    touch "$SETUP_ROOT/.db-$3"
    printf "DB_NAME=%s\nDB_USER=%s\nDB_PASSWORD='geh eim'\n" "$3" "$3" ;;
  *) echo "unbekannt: $*" >&2; exit 3 ;;
esac
EOF

export PATH="$T/bin:$PATH" TEST_DIR="$T" HEALTH_TIMEOUT=5
touch "$T/webhost.log"

# Paket wie aus ./dev.sh release
make_bundle() {
  local v="$1" b="$T/bundle-$1/$APP-$1"
  mkdir -p "$b/public_html/assets"
  cp "$HERE/setup.sh" "$b/"
  cp -R "$HERE/conf" "$b/conf"
  echo "version=$v" >"$b/VERSION"
  echo jar >"$b/$APP.jar"
  echo "<html>$v</html>" >"$b/public_html/index.html"
  echo "js $v" >"$b/public_html/assets/app-$v.js"
  echo "$b"
}

# ---------------------------------------------------------------- 1. Neuinstallation über webhost
export SETUP_ROOT="$T/root1"
mkdir -p "$SETUP_ROOT/etc/systemd/system"
B="$(make_bundle 1.0.0)"
out="$("$B/setup.sh" install --domain "$DOMAIN" 2>&1)" || { rc=$?; echo "$out" >&2; fail "install (webhost) Exit $rc"; }
PORT="$(sed -n 's/^SERVER_PORT=//p' "$SETUP_ROOT/etc/$APP/$APP.env")"
check "install: Vorlage abgelegt" called "webhost template put $APP $B/conf/webhost/$APP.conf"
check "install: Domain angelegt" called "webhost add $DOMAIN --template $APP --port $PORT --owner $APP"
check "install: Zertifikat angefordert" called "webhost ssl $DOMAIN"
check "install: Datenbank über webhost" called "webhost db add $APP"
check "install: DB_PASSWORD aus webhost" grep -qx "DB_PASSWORD=geh eim" "$SETUP_ROOT/etc/$APP/$APP.env"
check "install: HOSTING=webhost gemerkt" conf_has "HOSTING=webhost"
check "install: Oberfläche im webhost-Webroot" grep -q "1.0.0" "$T/wh/www/$DOMAIN/index.html"
check "install: Besitzer aus webhost owner" grep -qx "chown -R $APP: $T/wh/www/$DOMAIN" "$T/chown.log"
check "install: Vorlage nach bin/conf" test -f "$SETUP_ROOT/opt/$APP/bin/conf/webhost/$APP.conf"
check "install: kein Hestia-Aufruf" not_called "import-hestia"

# ---------------------------------------------------------------- 2. Update
: >"$T/webhost.log"
B2="$(make_bundle 1.0.1)"
out="$("$B2/setup.sh" update 2>&1)" || { rc=$?; echo "$out" >&2; fail "update Exit $rc"; }
check "update: Vorlage erneut abgelegt" called "webhost template put $APP $B2/conf/webhost/$APP.conf"
check "update: vhost neu erzeugt" called "webhost render $DOMAIN"
check "update: Port unverändert → kein set" not_called "webhost set"
check "update: kein neues Zertifikat" not_called "webhost ssl"
check "update: neue Oberfläche" grep -q "1.0.1" "$T/wh/www/$DOMAIN/index.html"
check "update: alte Assets bleiben" test -f "$T/wh/www/$DOMAIN/assets/app-1.0.0.js"
check "update: vorheriges Release gemerkt" grep -qx "1.0.0" "$SETUP_ROOT/opt/$APP/previous"

# ---------------------------------------------------------------- 3. Bestehende Hestia-Installation umstellen
# Stand wie nach einer Hestia-Installation: install.conf ohne HOSTING, Oberfläche im public_html
export SETUP_ROOT="$T/root2"
mkdir -p "$SETUP_ROOT/etc/systemd/system"
out="$("$B/setup.sh" install --domain "$DOMAIN" --hosting webhost 2>&1)" || { rc=$?; echo "$out" >&2; fail "install root2 Exit $rc"; }
PORT="$(sed -n 's/^SERVER_PORT=//p' "$SETUP_ROOT/etc/$APP/$APP.env")"
rm -f "$T/wh/domains/$DOMAIN.conf"
printf 'DOMAIN=%s\nHESTIA_USER=felixoben\n' "$DOMAIN" >"$SETUP_ROOT/etc/$APP/install.conf"
mkdir -p "$SETUP_ROOT/home/felixoben/web/$DOMAIN/public_html" "$SETUP_ROOT/usr/local/hestia/bin"
echo "<html>alt</html>" >"$SETUP_ROOT/home/felixoben/web/$DOMAIN/public_html/index.html"
printf '#!/bin/sh\nexit 0\n' >"$SETUP_ROOT/usr/local/hestia/bin/v-list-web-domain"
chmod +x "$SETUP_ROOT/usr/local/hestia/bin/v-list-web-domain"

out="$("$SETUP_ROOT/opt/$APP/bin/setup.sh" status 2>&1)" || true
check "status: alte install.conf mit HESTIA_USER = Hestia" grep -q "HestiaCP-Benutzer felixoben" <<<"$out"

: >"$T/webhost.log"
out="$("$SETUP_ROOT/opt/$APP/bin/setup.sh" migrate-webhost 2>&1)" || { rc=$?; echo "$out" >&2; fail "migrate-webhost Exit $rc"; }
check "migrate: Vorlage aus bin/conf" called "webhost template put $APP $SETUP_ROOT/opt/$APP/bin/conf/webhost/$APP.conf"
check "migrate: import-hestia" called "webhost import-hestia felixoben $DOMAIN --template $APP --port $PORT"
check "migrate: activate" called "webhost activate $DOMAIN"
check "migrate: ssl" called "webhost ssl $DOMAIN"
check "migrate: HOSTING=webhost" conf_has "HOSTING=webhost"
check "migrate: HESTIA_USER bleibt" conf_has "HESTIA_USER=felixoben"
check "migrate: aktuelles Release im neuen Webroot" grep -q "1.0.0" "$T/wh/www/$DOMAIN/index.html"

: >"$T/webhost.log"
out="$("$SETUP_ROOT/opt/$APP/bin/setup.sh" migrate-webhost 2>&1)" || { rc=$?; echo "$out" >&2; fail "migrate-webhost (2. Lauf) Exit $rc"; }
check "migrate 2. Lauf: kein erneuter Import" not_called "import-hestia"

: >"$T/webhost.log"
out="$("$SETUP_ROOT/opt/$APP/bin/setup.sh" migrate-hestia 2>&1)" || { rc=$?; echo "$out" >&2; fail "migrate-hestia Exit $rc"; }
check "migrate-hestia: deactivate" called "webhost deactivate $DOMAIN"
check "migrate-hestia: HOSTING=hestia" conf_has "HOSTING=hestia"
check "migrate-hestia: Oberfläche zurück im public_html" \
  grep -q "1.0.0" "$SETUP_ROOT/home/felixoben/web/$DOMAIN/public_html/index.html"

# ---------------------------------------------------------------- 4. Optionen
out="$("$B/setup.sh" install --domain "$DOMAIN" --hosting webhost --hestia-user x 2>&1)" && rc=0 || rc=$?
check "install: --hestia-user mit --hosting webhost abgelehnt" test "$rc" = 1
out="$("$B/setup.sh" install --domain "$DOMAIN" --hosting foo 2>&1)" && rc=0 || rc=$?
check "install: unbekanntes --hosting abgelehnt" test "$rc" = 1

if [ "$FAILS" -gt 0 ]; then echo "$FAILS Prüfung(en) fehlgeschlagen" >&2; exit 1; fi
echo "alle Prüfungen ok"
