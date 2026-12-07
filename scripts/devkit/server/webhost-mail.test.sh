#!/usr/bin/env bash
# Tests für webhost-mail: DockPanel-API, docker/psql, rsync und chown als Attrappen,
# Hestia-Baum unter WEBHOST_ROOT. Läuft mit /bin/bash 3.2 (macOS) und bash 5 (Debian).
#
#   ./scripts/devkit/server/webhost-mail.test.sh        (TEST_BASH=/pfad/bash für eine andere Shell)
#
# Die curl-Attrappe antwortet je Methode+Pfad aus Fixture-Dateien in $FIX:
#   <METHODE><pfad mit / → _>      z. B. GET_api_mail_domains
#   <key>.<n>                      Antwort für den n-ten Aufruf (sonst die Datei ohne Nummer)
# Erste Zeile: HTTP-Status, Rest: Body. Ohne Fixture: 404.

# Viele Prüfwerte enthalten absichtlich ein wörtliches $ (Hashes, Passwörter).
# shellcheck disable=SC2016
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SUT="$HERE/webhost-mail"
BASE=$(mktemp -d "${TMPDIR:-/tmp}/webhost-mail-test.XXXXXX")
trap 'rm -rf "$BASE"' EXIT

TOKEN="dp_TestKeyGeheim_123"
FAILS=0
PASSES=0
CURRENT=""

ok() { PASSES=$((PASSES + 1)); }
fail() { FAILS=$((FAILS + 1)); printf 'FEHLER [%s]: %s\n' "$CURRENT" "$*" >&2; }
check() { # beschreibung befehl…
  local d=$1; shift
  if "$@"; then ok; else fail "$d"; fi
}
contains() { grep -qF -- "$2" "$1" 2>/dev/null; }
not_contains() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
empty_or_missing() { [ ! -s "$1" ]; }

# ── Attrappen ────────────────────────────────────────────────────────────

MOCK="$BASE/mock"
mkdir -p "$MOCK"

cat > "$MOCK/curl" <<'EOF'
#!/bin/bash
# curl-Attrappe: protokolliert argv, stdin (--config -) und Body; antwortet aus $FIX.
set -u
printf '%s\n' "$*" >> "$LOG/curl.argv"
method=GET out="" wfmt="" url="" body="" cfg=0
while [ $# -gt 0 ]; do
  case $1 in
    -X) method=$2; shift ;;
    -o) out=$2; shift ;;
    -w) wfmt=$2; shift ;;
    -H|--max-time) shift ;;
    --data-binary) body=$2; shift ;;
    --config) [ "$2" = - ] && cfg=1; shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
if [ "$cfg" = 1 ]; then cat >> "$LOG/curl.stdin"; fi
path=${url#*://}
path=/${path#*/}
key="$method$(printf '%s' "$path" | tr '/' '_')"
n=$(( $(cat "$LOG/count.$key" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$LOG/count.$key"
{
  printf '%s %s' "$method" "$path"
  if [ -n "$body" ]; then printf ' '; cat "${body#@}"; fi
  printf '\n'
} >> "$LOG/curl.calls"
printf 'curl %s %s\n' "$method" "$path" >> "$LOG/order"
if [ -f "$FIX/$key.$n" ]; then f="$FIX/$key.$n"; elif [ -f "$FIX/$key" ]; then f="$FIX/$key"; else f=""; fi
if [ -n "$f" ]; then status=$(head -n 1 "$f"); tail -n +2 "$f" > "$out"
else status=404; printf '{"error":"Not found"}' > "$out"; fi
[ -z "$wfmt" ] || printf '%s' "$status"
exit 0
EOF

cat > "$MOCK/docker" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$LOG/docker.argv"
cat >> "$LOG/docker.stdin"
echo docker >> "$LOG/order"
printf '%s\n' "${DOCKER_OUT-1}"
EOF

cat > "$MOCK/rsync" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$LOG/rsync.argv"
EOF

cat > "$MOCK/chown" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$LOG/chown.argv"
EOF
chmod +x "$MOCK"/*

# ── Umgebung je Fall ─────────────────────────────────────────────────────

ROOT="" FIX="" LOG="" OUT="" ERR="" RC=0

setup() { # name
  CURRENT=$1
  local dir="$BASE/case-$1"
  ROOT="$dir/root" FIX="$dir/fix" LOG="$dir/log" OUT="$dir/out" ERR="$dir/err"
  mkdir -p "$ROOT/etc/webhost" "$FIX" "$LOG"
  printf '%s\n' "$TOKEN" > "$ROOT/etc/webhost/dockpanel.token"
  chmod 600 "$ROOT/etc/webhost/dockpanel.token"
  cat > "$ROOT/etc/webhost/webhost.conf" <<EOF
# webhost
LISTEN_IP=88.198.39.62
DOCKPANEL_URL="https://127.0.0.1:8444"
DOCKPANEL_TOKEN_FILE=$ROOT/etc/webhost/dockpanel.token
DOCKPANEL_INSECURE=1
EOF
}

fixture() { # key status [body]
  { printf '%s\n' "$2"; printf '%s' "${3-}"; } > "$FIX/$1"
}

run() { # [stdin-text via RUN_STDIN] args…
  RC=0
  env -i HOME="$BASE" PATH="$MOCK:/usr/bin:/bin" WEBHOST_ROOT="$ROOT" FIX="$FIX" LOG="$LOG" \
    TMPDIR="$BASE" ${DOCKER_OUT+DOCKER_OUT="$DOCKER_OUT"} \
    "${TEST_BASH:-/bin/bash}" "$SUT" "$@" < "${RUN_STDIN:-/dev/null}" > "$OUT" 2> "$ERR" || RC=$?
}

secrets_not_in_argv() { # wert…
  local v f
  for v in "$@"; do
    for f in "$LOG"/*.argv; do
      [ -f "$f" ] || continue
      if grep -qF -- "$v" "$f"; then fail "geheimer Wert in $(basename "$f")"; return; fi
    done
  done
  ok
}

hestia_tree() { # baut Hestia-Daten für Benutzer felixoben, Domain example.com
  local h="$ROOT/home/felixoben" c="$ROOT/usr/local/hestia/data/users/felixoben"
  mkdir -p "$h/conf/mail/example.com" "$c/mail"
  # Hash mit $ und / (SHA512-CRYPT)
  cat > "$h/conf/mail/example.com/passwd" <<'EOF'
info:{SHA512-CRYPT}$6$ab/Cd$x/Y.z$Q1w2/e3:felixoben:mail::/home/felixoben:0:userdb_quota_rule=*:storage=0M
bob:{MD5}$1$salt$hashhashhash/:felixoben:mail::/home/felixoben:500:userdb_quota_rule=*:storage=500M
carol:SUSPENDED:felixoben:mail::/home/felixoben:0
dave:{SHA512-CRYPT}$6$dd$dave/hash:felixoben:mail::/home/felixoben:0
eve::felixoben:mail::/home/felixoben:0
EOF
  cat > "$c/mail/example.com.conf" <<'EOF'
ACCOUNT='info' ALIAS='kontakt,hallo' AUTOREPLY='no' FWD='' FWD_ONLY='' MD5='{SHA512-CRYPT}$6$ab/Cd$x/Y.z$Q1w2/e3' QUOTA='unlimited' U_DISK='1' SUSPENDED='no' TIME='10:00:00' DATE='2024-01-01'
ACCOUNT='bob' ALIAS='' AUTOREPLY='no' FWD='Bob@Extern.de' FWD_ONLY='yes' MD5='{MD5}$1$salt$hashhashhash/' QUOTA='500' U_DISK='0' SUSPENDED='no' TIME='10:00:00' DATE='2024-01-01'
ACCOUNT='carol' ALIAS='' AUTOREPLY='yes' FWD='' FWD_ONLY='' MD5='{SHA512-CRYPT}$6$cc$carol/old' QUOTA='unlimited' U_DISK='0' SUSPENDED='yes' TIME='10:00:00' DATE='2024-01-01'
ACCOUNT='dave' ALIAS='' AUTOREPLY='no' FWD='a@x.de, b@y.de' FWD_ONLY='' MD5='{SHA512-CRYPT}$6$dd$dave/hash' QUOTA='unlimited' U_DISK='0' SUSPENDED='no' TIME='10:00:00' DATE='2024-01-01'
ACCOUNT='eve' ALIAS='' AUTOREPLY='no' FWD='' FWD_ONLY='' MD5='' QUOTA='unlimited' U_DISK='0' SUSPENDED='no' TIME='10:00:00' DATE='2024-01-01'
EOF
  printf "DOMAIN='example.com' ANTIVIRUS='no' ANTISPAM='no' DKIM='yes' CATCHALL='' ACCOUNTS='5' SUSPENDED='no'\n" > "$c/mail.conf"
  mkdir -p "$h/mail/example.com/info/cur" "$h/mail/example.com/info/new" "$h/mail/example.com/info/tmp" \
    "$h/mail/example.com/bob/cur"
  echo "Nachricht" > "$h/mail/example.com/info/cur/1.msg"
}

# ── Fälle ────────────────────────────────────────────────────────────────

setup ungueltig
run add 'kein mail'
check "ungültige E-Mail → Exit 3" [ "$RC" = 3 ]
run add 'a@b@example.com'
check "zwei @ → Exit 3" [ "$RC" = 3 ]
run add '..@example.com'
check "nur Punkte → Exit 3" [ "$RC" = 3 ]
run domain-add 'exa mple.com'
check "Domain mit Leerzeichen → Exit 3" [ "$RC" = 3 ]
run domain-add '-bad.com'
check "Domain mit führendem - → Exit 3" [ "$RC" = 3 ]
run domain-add 'a..b.de'
check "Domain mit leerem Label → Exit 3" [ "$RC" = 3 ]
run domain-add 'localhost'
check "Domain ohne Punkt → Exit 3" [ "$RC" = 3 ]
run import-hestia '../etc'
check "ungültiger Hestia-Benutzer → Exit 3" [ "$RC" = 3 ]
run frobnicate
check "unbekannter Befehl → Exit 3" [ "$RC" = 3 ]
check "keine API-Aufrufe bei ungültiger Eingabe" empty_or_missing "$LOG/curl.argv"

setup domain-neu
fixture GET_api_mail_domains 200 '[]'
fixture POST_api_mail_domains 201 '{"id":"d1","domain":"example.com"}'
run domain-add Example.COM
check "domain-add Exit 0" [ "$RC" = 0 ]
check "POST mit kleingeschriebener Domain" contains "$LOG/curl.calls" 'POST /api/mail/domains {"domain":"example.com"}'
check "Token per stdin an curl" contains "$LOG/curl.stdin" "Authorization: Bearer $TOKEN"
check "-k bei DOCKPANEL_INSECURE=1" contains "$LOG/curl.argv" ' -k '
check "kein X-Server-Id" not_contains "$LOG/curl.argv" 'X-Server-Id'
secrets_not_in_argv "$TOKEN"

setup domain-vorhanden
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
run domain-add example.com
check "domain-add vorhanden Exit 0" [ "$RC" = 0 ]
check "kein POST bei vorhandener Domain" not_contains "$LOG/curl.calls" 'POST'

setup domain-409-sync
fixture GET_api_mail_domains 200 '[]'
fixture POST_api_mail_domains 409 '{"error":"1 mail domain(s) are not assigned to a server"}'
run domain-add example.com
check "409 ohne already-exists-Text → Exit 1" [ "$RC" = 1 ]
check "Fehlertext ausgegeben" contains "$ERR" 'not assigned to a server'

setup add-stdin
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture POST_api_mail_domains_d1_accounts 201 '{"id":"a1","email":"neu@example.com"}'
printf 'Geh$im/Pass "x"\n' > "$BASE/pw-stdin"
RUN_STDIN="$BASE/pw-stdin" run add neu@example.com --password-stdin
unset RUN_STDIN
check "add Exit 0" [ "$RC" = 0 ]
check "kein Passwort auf stdout" empty_or_missing "$OUT"
check "Body enthält Passwort JSON-escaped" contains "$LOG/curl.calls" '{"email":"neu@example.com","password":"Geh$im/Pass \"x\""}'
secrets_not_in_argv "$TOKEN" 'Geh$im/Pass'
check "Passwort nicht in stderr" not_contains "$ERR" 'Geh$im'

setup add-zufall
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture POST_api_mail_domains_d1_accounts 201 '{"id":"a1","email":"neu@example.com"}'
run add neu@example.com
check "add Exit 0" [ "$RC" = 0 ]
pw=$(cat "$OUT")
check "Zufallspasswort auf stdout (24 Zeichen)" [ ${#pw} = 24 ]
check "Zufallspasswort im Body" contains "$LOG/curl.calls" "\"password\":\"$pw\""
secrets_not_in_argv "$pw"

setup add-kurz
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
printf 'kurz\n' > "$BASE/pw-kurz"
RUN_STDIN="$BASE/pw-kurz" run add neu@example.com --password-stdin
unset RUN_STDIN
check "zu kurzes Passwort → Exit 1" [ "$RC" = 1 ]
check "kein POST bei zu kurzem Passwort" not_contains "$LOG/curl.calls" 'POST'

setup add-vorhanden
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture POST_api_mail_domains_d1_accounts 409 '{"error":"Email account already exists"}'
run add neu@example.com
check "add vorhanden → Exit 1" [ "$RC" = 1 ]
check "kein Passwort ausgegeben" empty_or_missing "$OUT"

setup add-ohne-domain
fixture GET_api_mail_domains 200 '[]'
run add neu@example.com
check "add ohne Mail-Domain → Exit 1" [ "$RC" = 1 ]
check "Hinweis auf domain-add" contains "$ERR" 'domain-add example.com'

setup exists
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture GET_api_mail_domains_d1_accounts 200 '[{"id":"a1","email":"info@example.com"}]'
run exists Info@Example.com
check "exists vorhanden → 0" [ "$RC" = 0 ]
run exists fehlt@example.com
check "exists fehlt → 2" [ "$RC" = 2 ]
run exists x@andere.de
check "exists ohne Domain → 2" [ "$RC" = 2 ]

setup passwd-suspend-rm
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture GET_api_mail_domains_d1_accounts 200 '[{"id":"a1","email":"info@example.com"}]'
fixture PUT_api_mail_domains_d1_accounts_a1 200 '{"ok":true}'
fixture DELETE_api_mail_domains_d1_accounts_a1 200 '{"ok":true}'
printf 'NeuesPasswort1\n' > "$BASE/pw-neu"
RUN_STDIN="$BASE/pw-neu" run passwd info@example.com --password-stdin
unset RUN_STDIN
check "passwd Exit 0" [ "$RC" = 0 ]
check "passwd PUT" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a1 {"password":"NeuesPasswort1"}'
secrets_not_in_argv 'NeuesPasswort1'
run passwd info@example.com
check "passwd ohne --password-stdin → Exit 3" [ "$RC" = 3 ]
run suspend info@example.com
check "suspend PUT enabled=false" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a1 {"enabled":false}'
run unsuspend info@example.com
check "unsuspend PUT enabled=true" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a1 {"enabled":true}'
run rm info@example.com
check "rm DELETE" contains "$LOG/curl.calls" 'DELETE /api/mail/domains/d1/accounts/a1'
run rm fehlt@example.com
check "rm fehlendes Postfach → Exit 0" [ "$RC" = 0 ]
run suspend fehlt@example.com
check "suspend fehlendes Postfach → Exit 1" [ "$RC" = 1 ]

setup dkim
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture GET_api_mail_domains_d1_dns 200 '{"domain":"example.com","records":[{"type":"TXT","name":"dockpanel._domainkey.example.com","content":"v=DKIM1; k=rsa; p=ABC","description":"DKIM"},{"type":"MX","name":"example.com","content":"mail.example.com","description":""}]}'
run dkim example.com
check "dkim Exit 0" [ "$RC" = 0 ]
check "dkim TXT-Zeile" contains "$OUT" "$(printf 'TXT\tdockpanel._domainkey.example.com\tv=DKIM1; k=rsa; p=ABC')"
check "dkim MX-Zeile" contains "$OUT" "$(printf 'MX\texample.com\tmail.example.com')"

setup token-fehlt
rm "$ROOT/etc/webhost/dockpanel.token"
run exists info@example.com
check "fehlende Key-Datei → Exit 1" [ "$RC" = 1 ]
check "Meldung nennt Key-Datei" contains "$ERR" 'API-Key-Datei'

setup token-falsch
printf 'kaputt" -H x\n' > "$ROOT/etc/webhost/dockpanel.token"
run exists info@example.com
check "Key ohne dp_-Form → Exit 1" [ "$RC" = 1 ]
check "kein curl-Aufruf mit kaputtem Key" empty_or_missing "$LOG/curl.argv"

setup jq-fehlt
mkdir -p "$BASE/nojq"
for t in bash env tr head base64 grep sed awk mktemp rm cat ls cut dirname; do
  p=$(command -v "$t") && ln -sf "$p" "$BASE/nojq/$t"
done
RC=0
env -i HOME="$BASE" PATH="$MOCK:$BASE/nojq" WEBHOST_ROOT="$ROOT" FIX="$FIX" LOG="$LOG" TMPDIR="$BASE" \
  "${TEST_BASH:-/bin/bash}" "$SUT" exists info@example.com > "$OUT" 2> "$ERR" || RC=$?
check "jq fehlt → Exit 1" [ "$RC" = 1 ]
check "Meldung nennt jq" contains "$ERR" 'jq fehlt'

# ── import-hestia ────────────────────────────────────────────────────────

import_fixtures_new() {
  fixture GET_api_mail_domains 200 '[]'
  fixture POST_api_mail_domains 201 '{"id":"d1","domain":"example.com"}'
  fixture GET_api_mail_domains_d1_accounts 200 '[]'
  fixture GET_api_mail_domains_d1_aliases 200 '[]'
  fixture POST_api_mail_domains_d1_accounts.1 201 '{"id":"a1","email":"info@example.com"}'
  fixture POST_api_mail_domains_d1_accounts.2 201 '{"id":"a2","email":"bob@example.com"}'
  fixture POST_api_mail_domains_d1_accounts.3 201 '{"id":"a3","email":"carol@example.com"}'
  fixture POST_api_mail_domains_d1_accounts.4 201 '{"id":"a4","email":"dave@example.com"}'
  fixture POST_api_mail_domains_d1_accounts.5 201 '{"id":"a5","email":"eve@example.com"}'
  local i
  for i in 1 2 3 4 5; do fixture "PUT_api_mail_domains_d1_accounts_a$i" 200 '{"ok":true}'; done
  fixture POST_api_mail_domains_d1_aliases 201 '{"id":"al"}'
}

setup import-dry
hestia_tree
import_fixtures_new
run import-hestia felixoben --dry-run
check "dry-run Exit 0" [ "$RC" = 0 ]
check "dry-run: keine API-Aufrufe" empty_or_missing "$LOG/curl.argv"
check "dry-run: kein docker" empty_or_missing "$LOG/docker.argv"
check "dry-run: kein rsync" empty_or_missing "$LOG/rsync.argv"
check "dry-run: kein chown" empty_or_missing "$LOG/chown.argv"
check "dry-run: kein /var/vmail" [ ! -d "$ROOT/var/vmail" ]
check "dry-run nennt Postfach" contains "$OUT" 'Postfach info@example.com'
check "dry-run nennt Alias" contains "$OUT" 'Alias kontakt@example.com → info@example.com'
check "dry-run nennt Weiterleitung" contains "$OUT" 'forward_to bob@extern.de'
check "dry-run: eve ohne Hash" contains "$OUT" 'KEIN gültiger Hash'
check "dry-run: Schema" contains "$OUT" '{SHA512-CRYPT}'

setup import-neu
hestia_tree
import_fixtures_new
run import-hestia felixoben
check "import Exit 0" [ "$RC" = 0 ]
[ "$RC" = 0 ] || cat "$ERR" >&2
check "Domain angelegt" contains "$LOG/curl.calls" 'POST /api/mail/domains {"domain":"example.com"}'
check "Konto info angelegt (Quota unlimited weggelassen)" \
  grep -qE '^POST /api/mail/domains/d1/accounts \{"email":"info@example.com","password":"[A-Za-z0-9]{24}"\}$' "$LOG/curl.calls"
check "Konto bob mit Quota 500" \
  grep -qE '^POST /api/mail/domains/d1/accounts \{"email":"bob@example.com","password":"[A-Za-z0-9]{24}","quota_mb":500\}$' "$LOG/curl.calls"
check "Hash info unverändert an psql" contains "$LOG/docker.stdin" "\\set hash '{SHA512-CRYPT}\$6\$ab/Cd\$x/Y.z\$Q1w2/e3'"
check "Hash bob unverändert" contains "$LOG/docker.stdin" "\\set hash '{MD5}\$1\$salt\$hashhashhash/'"
check "carol: Hash aus MD5= der Kontodaten" contains "$LOG/docker.stdin" "\\set hash '{SHA512-CRYPT}\$6\$cc\$carol/old'"
check "SQL mit psql-Variablen" contains "$LOG/docker.stdin" "SET password_hash = :'hash', updated_at = NOW() WHERE email = :'email'"
check "docker exec -i dockpanel-postgres psql" contains "$LOG/docker.argv" 'exec -i dockpanel-postgres psql -X -q -A -t -U dockpanel -d dockpanel -v ON_ERROR_STOP=1'
check "Hash nicht in argv" not_contains "$LOG/docker.argv" 'SHA512'
check "eve: kein Hash gesetzt" not_contains "$LOG/docker.stdin" "eve@example.com"
check "eve: Warnung" contains "$ERR" 'eve@example.com: kein gültiger Hash'
check "PUT info synchronisiert" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a1 {"enabled":true,"forward_to":""}'
check "PUT bob forward_to + Quota" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a2 {"enabled":true,"forward_to":"bob@extern.de","quota_mb":500}'
check "PUT carol gesperrt" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a3 {"enabled":false,"forward_to":""}'
check "Alias kontakt" contains "$LOG/curl.calls" 'POST /api/mail/domains/d1/aliases {"source_email":"kontakt@example.com","destination_email":"info@example.com"}'
check "Alias hallo" contains "$LOG/curl.calls" 'POST /api/mail/domains/d1/aliases {"source_email":"hallo@example.com","destination_email":"info@example.com"}'
check "dave: mehrere Ziele mit Kopie als Alias" contains "$LOG/curl.calls" 'POST /api/mail/domains/d1/aliases {"source_email":"dave@example.com","destination_email":"dave@example.com,a@x.de,b@y.de"}'
check "rsync info" contains "$LOG/rsync.argv" "-a $ROOT/home/felixoben/mail/example.com/info/ $ROOT/var/vmail/example.com/info/"
check "rsync bob" contains "$LOG/rsync.argv" "/mail/example.com/bob/"
check "chown -R 5000:5000" contains "$LOG/chown.argv" "-R 5000:5000 $ROOT/var/vmail/example.com/info"
check "kein Maildir für carol → kein rsync" not_contains "$LOG/rsync.argv" '/carol/'
check "Autoreply-Warnung carol" contains "$ERR" 'carol@example.com: Autoreply'
order_ok() { # psql vor dem PUT auf a1
  local seq
  seq=$(grep -nE '^(docker|curl PUT /api/mail/domains/d1/accounts/a1)$' "$LOG/order" | head -n 2 | cut -d: -f2- | tr '\n' '|')
  [ "$seq" = "docker|curl PUT /api/mail/domains/d1/accounts/a1|" ]
}
check "Hash per psql vor dem Sync-PUT" order_ok
secrets_not_in_argv "$TOKEN" '$6$ab/Cd'

setup import-zweiter-lauf
hestia_tree
fixture GET_api_mail_domains 200 '[{"id":"d1","domain":"example.com"}]'
fixture GET_api_mail_domains_d1_accounts 200 '[{"id":"a1","email":"info@example.com"},{"id":"a2","email":"bob@example.com"},{"id":"a3","email":"carol@example.com"},{"id":"a4","email":"dave@example.com"},{"id":"a5","email":"eve@example.com"}]'
fixture GET_api_mail_domains_d1_aliases 200 '[{"id":"x1","source_email":"kontakt@example.com","destination_email":"info@example.com"},{"id":"x2","source_email":"hallo@example.com","destination_email":"info@example.com"},{"id":"x3","source_email":"dave@example.com","destination_email":"dave@example.com,a@x.de,b@y.de"}]'
for i in 1 2 3 4 5; do fixture "PUT_api_mail_domains_d1_accounts_a$i" 200 '{"ok":true}'; done
run import-hestia felixoben example.com
check "zweiter Lauf Exit 0" [ "$RC" = 0 ]
[ "$RC" = 0 ] || cat "$ERR" >&2
check "zweiter Lauf: kein POST" not_contains "$LOG/curl.calls" 'POST'
check "zweiter Lauf: Hashes abgeglichen" contains "$LOG/docker.stdin" "\\set email 'info@example.com'"
check "zweiter Lauf: PUT abgeglichen" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d1/accounts/a2'

setup import-409
mkdir -p "$ROOT/home/u1/conf/mail/ex.de" "$ROOT/usr/local/hestia/data/users/u1/mail"
printf 'bob:{SHA512-CRYPT}$6$x$y:u1:mail::/home/u1:0\n' > "$ROOT/home/u1/conf/mail/ex.de/passwd"
fixture GET_api_mail_domains 200 '[{"id":"d9","domain":"ex.de"}]'
fixture GET_api_mail_domains_d9_accounts.1 200 '[]'
fixture GET_api_mail_domains_d9_accounts.2 200 '[{"id":"a9","email":"bob@ex.de"}]'
fixture GET_api_mail_domains_d9_aliases 200 '[]'
fixture POST_api_mail_domains_d9_accounts 409 '{"error":"Email account already exists"}'
fixture PUT_api_mail_domains_d9_accounts_a9 200 '{"ok":true}'
run import-hestia u1
check "409 vorhanden → Exit 0" [ "$RC" = 0 ]
[ "$RC" = 0 ] || cat "$ERR" >&2
check "409: Hash gesetzt" contains "$LOG/docker.stdin" "\\set hash '{SHA512-CRYPT}\$6\$x\$y'"
check "409: PUT auf vorhandene ID" contains "$LOG/curl.calls" 'PUT /api/mail/domains/d9/accounts/a9'

setup import-psql-0
mkdir -p "$ROOT/home/u1/conf/mail/ex.de"
printf 'bob:{SHA512-CRYPT}$6$x$y:u1:mail::/home/u1:0\n' > "$ROOT/home/u1/conf/mail/ex.de/passwd"
fixture GET_api_mail_domains 200 '[{"id":"d9","domain":"ex.de"}]'
fixture GET_api_mail_domains_d9_accounts 200 '[{"id":"a9","email":"bob@ex.de"}]'
fixture GET_api_mail_domains_d9_aliases 200 '[]'
DOCKER_OUT="" run import-hestia u1
check "psql ändert keine Zeile → Exit 1" [ "$RC" = 1 ]
check "kein PUT ohne gesetzten Hash" not_contains "$LOG/curl.calls" 'PUT'

setup import-sync-only
hestia_tree
run import-hestia felixoben --sync-only
check "sync-only Exit 0" [ "$RC" = 0 ]
check "sync-only: keine API-Aufrufe" empty_or_missing "$LOG/curl.argv"
check "sync-only: kein docker" empty_or_missing "$LOG/docker.argv"
check "sync-only: rsync" contains "$LOG/rsync.argv" '/mail/example.com/info/'
check "sync-only: chown" contains "$LOG/chown.argv" '-R 5000:5000'

setup import-boese
mkdir -p "$ROOT/home/u1/conf/mail/ex.de"
printf "x'y:{SHA512-CRYPT}\$6\$a:u1\nok:{PLAIN}a'b:u1\n" > "$ROOT/home/u1/conf/mail/ex.de/passwd"
fixture GET_api_mail_domains 200 '[{"id":"d9","domain":"ex.de"}]'
fixture GET_api_mail_domains_d9_accounts 200 '[{"id":"a9","email":"ok@ex.de"}]'
fixture GET_api_mail_domains_d9_aliases 200 '[]'
fixture PUT_api_mail_domains_d9_accounts_a9 200 '{"ok":true}'
run import-hestia u1
check "böse Eingaben → Exit 0 mit Warnungen" [ "$RC" = 0 ]
check "Konto mit ' übersprungen" contains "$ERR" "Konto 'x'y' ungültig"
check "Hash mit ' nicht an psql" empty_or_missing "$LOG/docker.stdin"

printf '%d Prüfungen ok, %d Fehler\n' "$PASSES" "$FAILS"
[ "$FAILS" = 0 ]
