# Umzug von HestiaCP auf DockPanel

Stand 2026-12-01. Gilt für `server.felix-go.de` (Debian 12, 88.198.39.62 / 2a01:4f8:a0:141c::2) und für alle
Projekte, die dort deployen: spot-mm, ScriptPress (alle Instanzen), ProjectTemplate-Projekte (LicenseHub,
DocHub, BrightHub, …), Leitstand. Nichts davon ist ausgeführt. Jede Phase auf Prod braucht ein eigenes Ok.

## Ausgangslage (gelesen am 2026-12-01)

| Bereich | Heute (Hestia) |
|---|---|
| Web | 31 Web-Domains unter Benutzer `felixoben`, nginx (88.198.39.62:80/443) → Apache 8080/8443 bzw. eigene Proxy-Templates (`scriptpress`, `projecttemplate`, `leitstand`, spot-Snippets `nginx.ssl.conf_spot-*`) |
| Zertifikate | Let's Encrypt über Hestia je Domain; Wildcard `*.spot-event.eu` über certbot/Cloudflare (`/etc/letsencrypt/live/spot-event.eu-wildcard`) |
| Datenbanken | 12 MySQL-DBs `felixoben_*` auf dem Host-MySQL (127.0.0.1:3306) |
| Mail | exim4 + dovecot + Roundcube (Apache), 8 Mail-Domains, ~35 Postfächer, 24 MB Maildirs; ScriptPress-Plugin `webmail-hestia` legt Postfächer über die Hestia-API an |
| DNS | Cloudflare bzw. rzone. bind9 auf dem Server ist für nichts zuständig |
| Firewall | Hestia-iptables (INPUT DROP + Regeln) und eigene `ip6-firewall.service`, fail2ban |
| Außerdem | spot.service, scriptpress@*.service, licensehub, doclif-backend, shitheadstar, asa-*, ocr-service, ollama (GPU), minio, Docker (Umami, CI-Datenbanken), beadskit-runner-pool, backup-agent, Cron `spot-ssl-sync` |

## Was DockPanel leisten kann und was nicht

Geprüft am Quelltext von DockPanel v2.243.0 (github.com/ovexro/dockpanel, Commit 0382304), nicht nur an der Doku.

- **Sites:** vhosts nach festen Vorlagen (static, php, proxy, node, python). Eigene Direktiven
  (`custom_nginx`) sind auf eine Whitelist beschränkt. Verboten sind `{`/`}` (also kein `location`), `include`,
  `return`, `rewrite`, `proxy_pass` und `alias`. spot (SEO-, Link- und API-Snippets, Wildcard), ScriptPress (SPA,
  `/api`, Uploads), ProjectTemplate (SPA + `/api`) und Leitstand (Basic-Auth, Rate-Limit) **passen nicht** in
  dieses Modell.
- **Mail:** Postfix, Dovecot (Maildir `/var/vmail/<domain>/<user>`, uid/gid 5000), OpenDKIM (Selector
  `dockpanel`), Rspamd, Roundcube als Container `roundcube/roundcubemail:1.7.x-apache`. REST-API unter
  `/api/mail/...`. Postfächer werden mit Klartext-Passwort angelegt. Das Panel speichert `password_hash` in seiner
  Postgres-DB und schreibt ihn **unverändert** nach `/etc/dovecot/users`. Alte Hestia-Hashes (`{SHA512-CRYPT}`, `{MD5}`) lassen
  sich deshalb übernehmen: Konto anlegen, Hash in `mail_accounts` setzen, dann ein `PUT` auf das Konto, das die
  Synchronisierung auslöst.
- **Datenbanken:** Jede DB in einem eigenen Container mit eigenem Port. Das brauchen wir nicht: Das Host-MySQL
  bleibt.
- **API:** `Authorization: Bearer dp_…` (API-Key). Der Key hat **alle Rechte seines Benutzers**, Scopes gibt es nicht.
- **Installer:** Er nutzt das vorhandene nginx, schreibt `conf.d/dockpanel-panel.conf` und einen Catch-all
  (wird übersprungen, solange Hestia einen `default_server` hat), installiert certbot und PHP-FPM und **aktiviert
  UFW mit „default deny“**, wenn weder firewalld noch UFW aktiv ist. Ein Schalter zum Abschalten fehlt. Das Panel
  liegt standardmäßig auf 8443, den Port belegt heute Apache (Hestia).
- **Hestia-Import** übernimmt nur Sites und DBs in DockPanel-Container, keine Mail. Wir nutzen ihn nicht.

## Zielbild

```
nginx (System)                       ← ein nginx für alles
 ├─ conf.d/wh-<domain>.conf          ← webhost: alle bisherigen Hestia-Web-Domains
 ├─ conf.d/spot-links-wildcard.conf  ← wie heute (certbot DNS-01)
 └─ conf.d/dockpanel-*.conf          ← DockPanel-Panel, Webmail, ggf. einfache DockPanel-Sites
certbot (webroot /var/www/acme)      ← Zertifikate der webhost-Domains, Hook lädt nginx neu
MySQL (Host, 127.0.0.1)              ← bleibt, Benutzer/DBs unverändert
DockPanel                            ← Panel, Mail (Postfix/Dovecot/Rspamd/Roundcube), UFW, Docker, Monitoring, Backups
```

**webhost** ist ein kleines Server-Werkzeug (Bash, liegt im devkit unter `scripts/devkit/server/`). Es
übernimmt genau das, wofür die Skripte heute `v-*`-Befehle aufrufen: Web-Domain mit Vorlage anlegen,
Zertifikat, Snippets, Webroot, Datenbank und Postfach. Die Deploy-Skripte fragen den Server nur noch über
`webhost`. Sie laufen damit auch während des Umzugs: Ist `webhost` nicht installiert, gilt wie bisher der Hestia-Weg.

## webhost: Schnittstelle (verbindlich für alle Projekte)

Installiert nach `/usr/local/sbin/webhost` (+ `webhost-mail`, Vorlagen nach `/etc/webhost/templates/`).

### Dateien

| Pfad | Inhalt |
|---|---|
| `/etc/webhost/webhost.conf` | `LISTEN_IP` (z. B. `88.198.39.62`, leer = alle), `LISTEN_IP6` (leer = `[::]`), `WEB_BASE` (Standard `/srv/www`), `ACME_ROOT` (`/var/www/acme`), `ACME_EMAIL`, `NGINX_CONF_DIR` (`/etc/nginx/conf.d`), `DOCKPANEL_URL` (`https://127.0.0.1:8444`), `DOCKPANEL_TOKEN_FILE` (`/etc/webhost/dockpanel.token`, 0600), `DOCKPANEL_INSECURE` (`1` für das selbstsignierte Panel-Zertifikat auf localhost), `CERT_KEY_TYPE` (`rsa` Standard; der spot-WebSocket kann kein ECDSA) |
| `/etc/webhost/domains/<domain>.conf` | Zustand je Domain, Shell-Zuweisungen: `TEMPLATE`, `ALIASES` (Leerzeichen-getrennt), `PORT`, `OWNER`, `ROOT`, `STATE` (`staged`/`active`), `CERT` (`letsencrypt`/`imported`/`none`) |
| `/etc/webhost/domains/<domain>/ssl.d/*.conf` | Snippets im HTTPS-Server (Ersatz für Hestias `nginx.ssl.conf_*`) |
| `/etc/webhost/domains/<domain>/http.d/*.conf` | Snippets im HTTP-Server (Ersatz für `nginx.conf_*`) |
| `/etc/webhost/templates/<name>.conf` | Vorlage für den HTTPS-Server-Block |
| `/etc/webhost/certs/<domain>/{fullchain,privkey}.pem` | aus Hestia übernommene Zertifikate, bis certbot ein eigenes ausstellt |
| `$NGINX_CONF_DIR/wh-<domain>.conf` | erzeugter vhost (nur bei `STATE=active`). Nie von Hand ändern |

Alle Pfade lassen sich für Tests mit `WEBHOST_ROOT=<dir>` unter ein Verzeichnis legen. Externe Befehle
(`nginx`, `certbot`, `systemctl`, `mysql`, `curl`, `docker`) werden über `PATH` gefunden, Tests legen Attrappen davor.

### Vorlagen

Platzhalter: `%domain%`, `%server_names%` (Domain + Aliase), `%root%`, `%port%`, `%cert%`, `%key%`, `%listen_ssl%`
(eine oder zwei `listen`-Zeilen inkl. `ssl`, mit `LISTEN_IP`/`LISTEN_IP6`), `%snippets_ssl%` (`include …/ssl.d/*.conf;`),
`%owner%`, `%php_socket%`. Mitgeliefert: `static`, `spa` (try_files → index.html, `/assets/` lange cachen),
`spa-api` (wie `spa` + `/api/` → `127.0.0.1:%port%`, entspricht `projecttemplate.stpl`), `proxy` (alles →
`127.0.0.1:%port%`), `php` (PHP-FPM). Projekte bringen eigene mit (`scriptpress`, `leitstand`) und legen sie mit
`webhost template put` ab.

Der HTTP-Server-Block wird immer von webhost selbst erzeugt: `/.well-known/acme-challenge/` aus `ACME_ROOT`,
`http.d`-Snippets, sonst 301 auf https. Solange kein Zertifikat da ist, fehlt der HTTPS-Block.

**listen mit IP:** Solange Hestia läuft, bindet es jede Domain an `88.198.39.62:443`. nginx sucht den Server-Block
zuerst nach Adresse, ein `listen 443` ohne IP käme dort nie zum Zug. Deshalb `LISTEN_IP=88.198.39.62`, bis
Hestia weg ist.

### Befehle

Ausgabe für Skripte (`root`, `cert`, `owner`, `db add`, `list`, `snippet list` und der Zustand aus `show` als KEY=VALUE) auf stdout, alles andere auf stderr.
Exit-Codes: 0 ok, 1 Fehler, 2 „Abweichung/fehlt“ (bei `--check`, `exists`), 3 Benutzung.

```
webhost add <domain> --template <name> [--alias <a>]… [--port <n>] [--owner <user>] [--root <dir>] [--staged] [--no-ssl]
webhost set <domain> <key>=<value>…           TEMPLATE, PORT, OWNER, ALIASES; danach neu erzeugen
webhost ssl <domain>                          certbot certonly --webroot für Domain + Aliase, Deploy-Hook lädt nginx
webhost snippet put <domain> <name> <file|-> [--http]
webhost snippet rm <domain> <name> [--http]
webhost snippet list <domain>
webhost template put <name> <file|->
webhost root|owner|cert <domain>               Webroot / Dateibesitzer / Zertifikatsverzeichnis (fullchain.pem, privkey.pem)
webhost list                                   Domain, Vorlage, Port, Zustand, Zertifikat (Ablauf)
webhost show <domain>
webhost render [<domain>…] [--check]           vhosts neu erzeugen; --check: nichts schreiben, Exit 2 bei Abweichung
webhost activate <domain>                      staged → active (bei Hestia-Domains: Hestias nginx-Dateien der Domain
                                               nach /var/backups/webhost/hestia-nginx/ verschieben)
webhost deactivate <domain>                    Rückweg: eigenen vhost entfernen, Hestias Dateien zurücklegen
webhost rm <domain> [--keep-files]
webhost import-hestia <hestia-user> <domain> --template <name> [--port <n>] [--dry-run]
                                               Webroot kopieren (rsync), Aliase aus web.conf, nginx.ssl.conf_*/nginx.conf_*
                                               als Snippets, Zertifikat nach /etc/webhost/certs; Ergebnis STATE=staged
webhost db add <name> [--user <user>]          Host-MySQL über den root-Socket; gibt DB_NAME/DB_USER/DB_PASSWORD aus
webhost db exists <name>
webhost mail …                                 → webhost-mail (siehe unten)
webhost doctor                                 nginx -t, Zertifikate < 14 Tage, Domains ohne Zertifikat, Snippets, die
                                               auf nicht vorhandene Ports zeigen
```

Jede schreibende Aktion: Dateien schreiben, `nginx -t`, bei Fehler den vorherigen Stand zurücklegen und mit 1
abbrechen, sonst `systemctl reload nginx`. Zweimal hintereinander ausgeführt ändert sich nichts (idempotent).

### webhost-mail (DockPanel-API)

```
webhost mail domain-add <domain>
webhost mail exists <email>                    Exit 0/2
webhost mail add <email> [--password-stdin]    ohne --password-stdin: zufälliges Passwort, wird auf stdout ausgegeben
webhost mail passwd <email> --password-stdin
webhost mail suspend|unsuspend <email>
webhost mail rm <email>
webhost mail dkim <domain>                     DNS-Einträge (DKIM/SPF/DMARC) aus /api/mail/domains/<id>/dns
webhost mail import-hestia <hestia-user> [<domain>…] [--dry-run] [--sync-only]
```

`import-hestia` je Mail-Domain: Domain anlegen; je Konto aus `/home/<u>/conf/mail/<d>/passwd` mit Zufallspasswort
anlegen, dann den alten Hash per `docker exec dockpanel-postgres psql` in `mail_accounts.password_hash` setzen und mit
`PUT …/accounts/<id>` `{}` die Synchronisierung auslösen. Weiterleitungen (`FWD` in `accounts.conf`) → `forward_to`,
Aliase → `/aliases`. Maildirs per `rsync -a` von `/home/<u>/mail/<d>/<konto>/` nach `/var/vmail/<d>/<konto>/`,
`chown -R 5000:5000`. `--sync-only` kopiert nur die Maildirs erneut (Delta direkt vor dem Umschalten).

## Phasen

Jede Phase endet mit einer Prüfung und hat einen Rückweg. Zwischen den Phasen läuft Prod normal weiter.

### Phase 0: Vorbereitung (ohne Eingriff)

1. Code dieser Änderung mergen: webhost im devkit, ScriptPress, spot-mm und ProjectTemplate-Deploys mit
   webhost-Weg. Alle Deploys funktionieren weiter über Hestia, solange webhost fehlt.
2. Komplettsicherung: `backup-agent`-Lauf aller Ziele, zusätzlich `mysqldump --all-databases`,
   `tar` von `/home/felixoben/{web,mail,conf}`, `/etc/nginx`, `/usr/local/hestia/data`, `/etc/letsencrypt` auf die Storage Box.
3. Platz: Die Platte ist zu 89 % voll (50 GB frei). Webroots werden einmal kopiert (Größe vorher mit `du` prüfen),
   alte Releases und Docker-Images aufräumen.
4. Test auf `workbench.felix-go.de` (Scaleway, Debian 12, seit 2026-12-07, ohne Hestia, siehe „Ergebnisse des Tests auf
   workbench“). Hestia-Daten für den Mail-Import dort nur nachgebaut. Danach erst Prod.

### Phase 1: DockPanel neben Hestia installieren

1. UFW vorbelegen, **bevor** der Installer es aktiviert (sonst sperrt „default deny“ Mail, CI und Spieleserver aus):
   `apt install ufw`, dann `ufw allow` für 22, 80, 443, 25, 465, 587, 110, 995, 143, 993, 8444, 8887 (spot-WebSocket),
   7777/udp (ASA), 53 (solange bind9 läuft), und die 8083-Regeln für die beiden Admin-Netze. Hestias iptables-Regeln
   bleiben bis Phase 6 parallel.
2. `git clone --depth 1 --branch v2.243.0 https://github.com/ovexro/dockpanel.git /opt/dockpanel`, dann
   `INSTALL_FROM_RELEASE=1 DOCKPANEL_VERSION=v2.243.0 PANEL_PORT=8444 bash scripts/setup.sh </dev/null` (Version
   festhalten, nicht `curl | bash` von main).
3. **Sofort danach** den ersten Admin anlegen: Bis dahin legt jeder, der das Panel zuerst aufruft, den Admin an.
   Ohne Browser: `POST http://127.0.0.1:3080/api/auth/setup` mit `{email,password}`, nur solange
   `GET /api/auth/setup-status` `needs_setup:true` meldet. Den API-Key danach per Login-Cookie:
   `POST /api/auth/login`, dann `POST /api/api-keys` mit `{"name":…}`. Antwort `key` = `dp_…`.
   Admin-Konto mit 2FA anlegen und einen eigenen Admin-Benutzer `webhost` nur für API-Keys. Dessen Key kommt nach
   `/etc/webhost/dockpanel.token` (0600). Ein Benutzer ohne Admin-Rolle reicht nicht: `create_domain` verlangt
   `AdminUser`, und Konten darf ein Nicht-Admin nur auf Domains anlegen, zu denen ihm eine DockPanel-Site gehört
   (`MAIL_DOMAIN_CALLER_PREDICATE`). webhost legt keine DockPanel-Sites an.
4. webhost installieren (`./dev.sh server webhost-install` aus ProjectTemplate bzw. `scp` + `install`), `webhost.conf` mit
   `LISTEN_IP=88.198.39.62`, `WEB_BASE=/srv/www`.
5. Prüfung: Alle 31 Domains antworten wie vorher (`curl -sI` Liste), `nginx -t`, Panel auf 8444 erreichbar.
   Rückweg: `bash /opt/dockpanel/scripts/uninstall.sh`, `ufw disable`.

### Phase 2: Web-Domains umziehen, Domain für Domain

Reihenfolge nach Risiko: zuerst `stats.felix-go.de`, `gta.felix-go.de`, `felix.chickenontour.de`, dann die
ScriptPress-Seiten, LicenseHub, Leitstand, CalmGuide/DocLif, zuletzt spot (`spot-event.eu`, `admin.`, `app.`,
`tickets.`, Städte-Subdomains).

Je Domain:
1. `webhost import-hestia felixoben <domain> --template <vorlage> [--port <n>]` (staged, Hestia bedient weiter).
2. `webhost render <domain> --check` und Diff gegen Hestias Konfiguration lesen.
3. `webhost activate <domain>`, Funktionstest (Startseite, API, Login, Upload, für spot SEO-Seiten/Linkseiten).
4. `webhost ssl <domain>`: Ab dann erneuert certbot das Zertifikat, das übernommene wird nicht mehr gebraucht.
5. Deploy-Konfiguration des Projekts umstellen (z. B. ScriptPress `deploy/sites/<name>.conf`: `HOSTING=webhost`),
   einmal deployen.
Rückweg je Domain: `webhost deactivate <domain>`.

Während Phase 2 in Hestia **keine** Web-Domain ändern oder neu bauen (`v-rebuild-*`), sonst schreibt Hestia seine
nginx-Dateien zurück.

### Phase 3: Datenbanken

Nichts zu verschieben: Das Host-MySQL bleibt. Neue DBs legt `webhost db add` an. Die Hestia-Datenbankliste wird mit
Phase 6 bedeutungslos. Benutzer und Namen (`felixoben_*`) bleiben.

### Phase 4: Mail

1. `POST /api/mail/install` lässt sich nicht neben exim4/dovecot von Hestia ausführen (Ports 25/587/993). Deshalb in
   einem Wartungsfenster (~30 min, eingehende Mail wartet beim Absender):
   1. Vorab: `webhost mail import-hestia felixoben --dry-run`, Maildirs vorab kopieren (`--sync-only` geht erst nach
      Installation, davor `rsync` in ein Staging-Verzeichnis).
   2. `systemctl stop exim4 dovecot`, Hestia-Mail-Cron aussetzen.
   3. DockPanel-Mail installieren (`/api/mail/install`, dann `/api/mail/rspamd/install`, `/api/mail/webmail/install`).
   4. `webhost mail import-hestia felixoben`: Domains, Konten mit alten Hashes, Weiterleitungen, Maildirs.
   5. TLS: DockPanel setzt ein echtes Zertifikat nur, wenn das Panel eine Domain hat, sonst bleiben Postfix und
      Dovecot auf Snakeoil (Clients und Roundcube lehnen ab). Deshalb das Zertifikat des Mail-Hostnamens per
      `postconf -e smtpd_tls_cert_file=…/fullchain.pem smtpd_tls_key_file=…/privkey.pem`, Dovecot per
      `conf.d/99-letsencrypt.conf` (`ssl_cert = <…`) und ein certbot-Deploy-Hook `systemctl reload postfix dovecot`.
      Dazu den Port **465** (smtps) in `master.cf` freischalten: Hestia bietet ihn heute an, DockPanel nicht, und
      Clients, die 465 nutzen, könnten sonst nicht mehr senden. Postfix bietet nur `AUTH PLAIN` an (über TLS), keinen
      `LOGIN`-Mechanismus: alte Clients mit fest eingestelltem LOGIN prüfen.
   5a. `/etc/postfix/main.cf` hat nach der Installation zwei `mydestination`-Zeilen (gilt die letzte: `localhost`).
      Die erste entfernen, sonst warnt jeder `postconf`-Aufruf.
   6. Test je Domain: IMAP-Login mit altem Passwort, Senden/Empfangen extern, `webhost mail dkim <domain>`.
2. DNS (Cloudflare/rzone): neuen DKIM-Eintrag `dockpanel._domainkey` **vorher** anlegen (beide Selector dürfen
   parallel stehen), SPF/DMARC unverändert (gleiche IP). MX bleiben.
3. ScriptPress-Instanzen mit Webmail: `MAIL_PROVISIONER=dockpanel`, `DOCKPANEL_URL`, `DOCKPANEL_TOKEN`,
   `DKIM_SELECTOR=dockpanel`, Roundcube-URL auf das DockPanel-Webmail, SSO-Plugin in den Roundcube-Container.
Rückweg (solange Hestia noch installiert ist): DockPanel-Mail deinstallieren (`/api/mail/uninstall`, lässt
`/var/vmail`), `apt install exim4-daemon-heavy`, Hestia-Konfiguration aus der Sicherung, `systemctl start exim4 dovecot`.
Mail, die in der Zwischenzeit bei DockPanel ankam, liegt in `/var/vmail` und muss zurückkopiert werden.

### Phase 5: Restliche Hestia-Abhängigkeiten

- `spot-ssl-sync`: liest aus `webhost cert spot-event.eu` statt `/home/<u>/conf/web/<d>/ssl`, als certbot-Deploy-Hook
  statt Cron.
- `ip6-firewall.service` durch UFW-Regeln ersetzen (UFW kann IPv6). MySQL bleibt auf 127.0.0.1.
- Hestia-Backups abschalten, backup-agent-Ziele auf neue Webroots prüfen.
- Leitstand: `leitstand-remote setup` mit webhost-Weg neu ausführen.

### Phase 6: Hestia entfernen

1. Prüfen: `ls /etc/nginx/conf.d/domains/` enthält nur noch Domains, die umgezogen sind (sollte leer sein), keine
   Prozesse lesen aus `/home/felixoben/web`.
2. Hestia stoppen und entfernen: `systemctl disable --now hestia apache2 bind9 clamav-daemon spamd`; Pakete `hestia`,
   `hestia-nginx`, `hestia-php`, `apache2`, `bind9`, `clamav*`, `spamassassin` entfernen. **Nicht** entfernen: `nginx`,
   `mysql-server`, `php8.5-fpm` (prüfen, ob noch gebraucht), `dovecot*` (gehört jetzt DockPanel), `certbot`.
3. nginx.conf: Hestias Datei bleibt die Grundlage, `include conf.d/domains/*.conf` entfernen, `default_server` aus
   `conf.d/88.198.39.62.conf` in eine eigene Catch-all-Datei. Danach `LISTEN_IP=` leer setzen, `webhost render`
   (alle Domains lauschen dann auf allen Adressen, auch IPv6).
4. iptables-Regeln von Hestia entfernen (UFW bleibt), fail2ban-Jails von Hestia durch DockPanels ersetzen.
5. `/home/felixoben/web` und `/home/felixoben/mail` nach 30 Tagen löschen.

## Ergebnisse des Tests auf workbench (2026-12-07)

Server `workbench.felix-go.de` (163.172.255.227): Debian 12, DockPanel v2.243.0 auf IP:8443, nginx.org mainline
1.31.10, Docker/Mail/Webroots auf `/data` (`/` hat nur 20 GB).

| Prüfung | Ergebnis |
|---|---|
| Installer, UFW vorbelegt | ok. UFW behält die vorbelegten Regeln, Docker liegt auf `/data/docker` (`daemon.json` vor der Installation) |
| `webhost add` / `ssl` / `show` / `list` / `doctor` / `render --check` | ok. Let's Encrypt (RSA), HTTP/2, 80 → 443 |
| Vorlagen static, spa, spa-api, proxy, php | ok. SPA-Fallback, `/api` ans Backend, PHP 8.2 über den php-fpm-Socket |
| Snippet put/rm, kaputtes Snippet | ok. Kaputtes Snippet: Exit 1, `nginx -t` danach sauber |
| `webhost mail import-hestia` (nachgebaute Hestia-Daten) | ok. Domain, Konten, Alias, Weiterleitung, Maildir, gesperrtes Konto |
| Alte Hashes `{SHA512-CRYPT}` und `{MD5}` | **ok.** `doveadm auth test`, IMAPS und Roundcube-Login mit altem Passwort |
| Zustellung | ok. Alias → Ziel, `forward_to` ohne Kopie, Mehrfachziel mit Kopie, DKIM-Signatur `d=<domain>` |
| Relay von außen | abgelehnt (`454 Relay access denied`) |

Funde (in den Phasen oben eingearbeitet):
- **nginx ≥ 1.25.1 nötig:** Die Vorlagen nutzen `http2 on;`. Debians nginx 1.22 scheitert an `nginx -t`. Prod hat
  nginx.org mainline (1.31). Beim Wechsel von Debians nginx auf das nginx.org-Paket fällt Debians `nginx.conf` weg.
  Die nginx.org-Datei bindet `sites-enabled` (DockPanel-Panel) nicht ein und läuft als `nginx` statt `www-data`
  (php-fpm-Socket). Also `nginx.conf` mit `user www-data` und `include sites-enabled/*` neu schreiben,
  `conf.d/default.conf` entfernen.
- **Erster Admin ungeschützt**, bis ihn jemand anlegt (Phase 1, Punkt 3).
- **Mail-TLS auf Snakeoil** ohne Panel-Domain, kein Port 465, nur `AUTH PLAIN`, doppelte `mydestination`
  (Phase 4, Punkt 5/5a).
- `webhost mail rm` löscht das Postfach, nicht die Aliase, die darauf zeigen. Vorher die Aliase entfernen, sonst
  laufen sie ins Leere.
- `systemctl reload nginx` kehrt zurück, bevor die neuen Worker laufen. Prüfungen direkt nach `webhost …` brauchen
  eine Sekunde Pause.
- Nicht getestet: Empfang und Versand von und nach extern (PTR und DNS für workbench fehlen),
  `webhost import-hestia` für Web-Domains gegen echtes Hestia, Deploy eines Projekts mit `HOSTING=webhost`.

## Offene Punkte und Risiken

- **DockPanel ist jung** (ein Entwickler, AGPL). In seiner eigenen Feature-Liste stehen zurückgezogene
  Funktionen, zum Beispiel haben API-Keys bis v2.221 gar nicht authentifiziert. Version fest pinnen, Updates erst auf der Test-VM.
- **API-Key ohne Scopes, und er muss Admin sein:** Wer `/etc/webhost/dockpanel.token` oder die Env-Datei einer
  ScriptPress-Instanz liest, hat Admin-Rechte im Panel. Gegenmaßnahmen: ein Key je ScriptPress-Instanz (einzeln
  widerrufbar), Env-Dateien 0600 root, Rotation mit `POST /api/api-keys/{id}/rotate` nach jedem Personalwechsel. Das
  Panel lauscht nur auf 127.0.0.1:8444 oder ist per UFW auf die Admin-Netze beschränkt.
- **Quota:** Hestia-Postfächer mit `unlimited` bekommen in DockPanel den Standard von 1024 MB. Vor dem Import
  prüfen, ob ein Postfach größer ist (heute 24 MB insgesamt, also unkritisch).
- **Weiterleitungen:** DockPanels `forward_to` nimmt nur ein Ziel und ersetzt die Zustellung ins Postfach. Mehrere Ziele
  bzw. „Kopie behalten“ setzt `webhost mail import-hestia` als Alias `konto → konto,ziel…` um. Auf der Test-VM prüfen,
  dass Postfix die Kopie zustellt.
- **Hash-Schemata:** Auf workbench geprüft. DockPanels Dovecot nimmt `{MD5}`/`{SHA512-CRYPT}` (IMAP und Roundcube).
  Offen ist nur, ob prod-Hashes anderer Schemata existieren: vorher `cut -d: -f2 passwd | grep -o '^{[^}]*}' | sort -u`.
- **UFW und Docker:** Docker veröffentlicht Ports an UFW vorbei. Container nur an 127.0.0.1 binden (Umami ist das schon).
- **DKIM-Selector** wechselt von `mail` auf `dockpanel`: DNS vor dem Umschalten.
- **Roundcube** läuft künftig im Container: Das SSO-Plugin `scriptpress_sso` muss per Volume in
  `/var/www/html/plugins/` und in `config.inc.php` aktiviert werden. DockPanel legt den Container selbst an,
  der Volume-Mount fehlt dort. Lösung: nach `webmail/install` den Container mit zusätzlichem Volume
  neu erzeugen (Skript in ScriptPress) oder ein eigenes Roundcube neben DockPanels.
- Die Plattenbelegung (89 %) begrenzt das parallele Kopieren der Webroots.
