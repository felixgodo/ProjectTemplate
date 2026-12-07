# webhost – Server-Werkzeug für Web-Domains

`webhost` ersetzt auf dem Server die Hestia-Befehle (`v-*`), die die Deploy-Skripte bisher aufrufen:
Web-Domain mit Vorlage anlegen, Zertifikat (certbot), nginx-Snippets, Webroot, MySQL-Datenbank. Postfächer
laufen über `webhost mail …` (→ `webhost-mail`, DockPanel-API). Spezifikation und Umzugsplan:
[`docs/dockpanel-migration.md`](../../../docs/dockpanel-migration.md).

Eigenständiges Bash-Skript ohne devkit-Bibliotheken, läuft auf Debian 12 als root.

## Installation

Voraussetzung: nginx ≥ 1.25.1 (die Vorlagen nutzen `http2 on;`), auf Debian 12 also nginx.org mainline statt des
Debian-Pakets (1.22). Details zum Wechsel: `docs/dockpanel-migration.md`, Abschnitt „Ergebnisse des Tests auf workbench“.

```bash
install -m 755 webhost webhost-mail /usr/local/sbin/
install -d -m 755 /etc/webhost/templates /etc/webhost/domains /var/www/acme
install -m 644 templates/*.conf /etc/webhost/templates/
```

`/etc/webhost/webhost.conf` (Zuweisungen `KEY=wert`, wird gelesen, nicht gesourct):

```bash
LISTEN_IP=88.198.39.62      # solange Hestia läuft; danach leer = alle Adressen
LISTEN_IP6=                 # leer = [::], "none" = keine IPv6-listen-Zeile
WEB_BASE=/srv/www
ACME_ROOT=/var/www/acme
ACME_EMAIL=admin@example.org
NGINX_CONF_DIR=/etc/nginx/conf.d
PHP_SOCKET=/run/php/php-fpm.sock
DOCKPANEL_URL=https://127.0.0.1:8444
DOCKPANEL_TOKEN_FILE=/etc/webhost/dockpanel.token
DOCKPANEL_INSECURE=1
```

## Bedienung

```bash
webhost add app.example.org --template spa-api --port 8081 --alias www.app.example.org
webhost snippet put app.example.org seo ./seo.conf      # landet in ssl.d/seo.conf (mit --http in http.d)
webhost root app.example.org                            # Webroot für das Deploy (stdout)
webhost db add felixoben_app                            # DB_NAME/DB_USER/DB_PASSWORD auf stdout
webhost list                                            # Übersicht mit Zertifikatsablauf
webhost doctor                                          # nginx -t, Zertifikate, tote Ports

# Umzug einer Hestia-Domain
webhost import-hestia felixoben app.example.org --template spa-api --port 8081   # staged
webhost show app.example.org                            # erzeugten vhost lesen und mit Hestia vergleichen
webhost activate app.example.org                        # Hestias vhost-Dateien ins Backup, eigener vhost aktiv
webhost ssl app.example.org                             # ab jetzt certbot statt übernommenem Zertifikat
webhost deactivate app.example.org                      # Rückweg
```

Alle Befehle: `webhost help`. Ausgabe für Skripte (`root`, `cert`, `owner`, `db add`, `list`, `snippet list`, Zustand aus `show`) auf stdout, alles
andere auf stderr. Exit-Codes: 0 ok, 1 Fehler, 2 Abweichung/fehlt, 3 Benutzung.

Jede schreibende Aktion schreibt atomar, sichert den alten Stand (`/var/backups/webhost/txn/`, die letzten 30),
prüft mit `nginx -t` und legt bei Fehler alles zurück; sonst `systemctl reload nginx`. Ohne Änderung wird
nichts neu geladen. Die erzeugten vhosts `$NGINX_CONF_DIR/wh-<domain>.conf` nie von Hand ändern.

## Vorlagen

`static`, `spa`, `spa-api` (wie `deploy/conf/hestia/projecttemplate.stpl`), `proxy`, `php`. Platzhalter:
`%domain%`, `%server_names%`, `%root%`, `%port%`, `%cert%`, `%key%`, `%listen_ssl%`, `%snippets_ssl%`, `%owner%`,
`%php_socket%`. Eigene Vorlagen: `webhost template put <name> <datei>`; betroffene Domains werden neu erzeugt.

## Tests

```bash
bash scripts/devkit/server/webhost.test.sh
```

Alle Pfade liegen dabei unter `WEBHOST_ROOT=<tmp>`, nginx, certbot, systemctl, mysql und ss sind Attrappen.
