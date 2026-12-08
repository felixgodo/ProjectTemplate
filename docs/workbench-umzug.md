# Umzug Prod → workbench (Stand 2026-12-07)

Ziel: `workbench.felix-go.de` (Scaleway, 163.172.255.227, Debian 12, DockPanel + webhost) übernimmt alles außer spot
und doclif. Prod (`server.felix-go.de`, 88.198.39.62) behält spot, doclif (mit minio, ollama, ocr-service), Umami,
Mail (Hestia) und das Hestia-Panel. Entscheidungen des Users vom 2026-12-07: Ark mit Spielserver umziehen, Mail und
Umami bleiben vorerst auf Prod, „CLI“ = CI-Runner-Pool. Der Leitstand bleibt auf dem PC des Users,
leitstand.felix-go.de (Tunnel auf Prod) bleibt unverändert. buonanotte.events bleibt auf Prod (User, 2026-12-07).

## Was umzieht

| Domain / Dienst | Prod heute | DB | DNS | Bemerkung |
|---|---|---|---|---|
| license.felix-go.de (ControlHub/LicenseHub) | licensehub.service :8090 | felixoben_licensehub (76 MB) | Cloudflare | Update-Quelle der ScriptPress-Updater, Lizenzserver von spot (spot ruft per DNS, bleibt erreichbar) |
| felix-go.de | scriptpress@felixgo :8092 | felixoben_sp_felixgo | Cloudflare | |
| gta.felix-go.de | scriptpress@gta6guide :8094 | felixoben_sp_gta6guide | Cloudflare | |
| kompass-ruhr.felix-go.de | scriptpress@kompass :8096 | felixoben_sp_kompass | Cloudflare | |
| felix.chickenontour.de | scriptpress@chickenontour :8097 | felixoben_sp_chickenontour | rzone (Strato) | |
| regiehub.de | scriptpress@regiehub :8098 | felixoben_sp_regiehub | Cloudflare **proxied** | Ursprung-IP in Cloudflare ändern |
| shithead.felix-go.de | shitheadstar.service :8091 | felixoben_shitheadstar | Cloudflare | |
| calmguide.de | statisch + calmguide.service (:8282, **läuft heute nicht**) | felixoben_calmguide | rzone | Backend inaktiv mitnehmen |
| kriegsdienstverweigerer.com | statisch (1,4 MB) | – | rzone | |
| scriptpress.de | statisch (Platzhalter) | – | Cloudflare | |
| ark.felix-go.de + ASA-Spielserver | asa-panel :8765, asa-server, asa-backup.timer, asa-update | – | Cloudflare | 27 GB `/opt/asa`, Spieler verbinden sich auf neue IP (7777/udp) |
| CI-Runner-Pool | beadskit-runner-pool + Container beadskit-ci-mysql/-mariadb | – | – | Label `spot` bleibt |

ScriptPress-Seiten: Mail bleibt auf Prod. SMTP über `mail.<domain>:465` funktioniert von workbench aus unverändert.
`MAIL_PROVISIONER=hestia` spricht die Hestia-API auf `localhost:8083` ohne Zertifikatsprüfung an. Auf workbench wird
das Anlegen von Postfächern bis zum Mail-Umzug abgeschaltet (oder später die Hestia-API über `server.felix-go.de:8083`
mit Zertifikatsprüfung und Firewall-Freigabe für 163.172.255.227).

## Ablauf

**A. Vorbereitung auf workbench (Prod unverändert)**
1. Java 17 (wie Prod), MySQL 8.0 Community (wie Prod, nur 127.0.0.1, Daten auf `/data/mysql`).
2. Systembenutzer und Verzeichnisse, Programme, Konfigurationen und systemd-Units per `rsync` von Prod
   (über SSH-Agent-Weiterleitung, kein Schlüssel auf Prod). Die Dienste bleiben **gestoppt**.
3. DB-Kopien zum Probelauf (`mysqldump --single-transaction`) einspielen, Dienste testweise starten,
   über `curl --resolve <domain>:443:163.172.255.227` prüfen. Danach die Probe-DBs wieder leeren.
4. webhost: `webhost add <domain> --staged` mit der passenden Vorlage. Die Zertifikate übernimmt webhost aus
   Hestia (Kopie), bis certbot nach dem DNS-Wechsel selbst ausstellt.
5. Cloudflare: TTL der betroffenen Einträge vorab auf 60 s stellen (User).

**B. Umschalten je Gruppe (jeweils mit Freigabe des Users, kurze Auszeit)**
1. Prod: Dienst stoppen (`systemctl stop …`, danach `disable`), letzte DB-Kopie ziehen.
2. workbench: DB einspielen, Dienst starten, Prüfung per `--resolve`.
3. User: A-Record auf 163.172.255.227 (regiehub.de: Ursprung in Cloudflare).
4. workbench: `webhost ssl <domain>` (eigenes Zertifikat), Prüfung von außen.
5. Prod: Hestia-Web-Domain auf eine Weiterleitungsseite stellen oder erst in Phase C entfernen.

Reihenfolge: (1) statische Seiten: kriegsdienstverweigerer.com, scriptpress.de, calmguide.de; (2) die ScriptPress-Seiten
einzeln; (3) shitheadstar; (4) LicenseHub (danach melden sich die Updater und spot am neuen Ort); (5) Ark
(Spielserver gestoppt, `/opt/asa` final syncen); (6) CI-Runner-Pool (Prod drainen, dann auf workbench starten).

**C. Aufräumen auf Prod (mit Freigabe, frühestens 7 Tage nach B)**
Units deaktivieren, Hestia-Web-Domains und DBs entfernen, `/opt/<app>` archivieren (Storage Box), UFW/Hestia-Regeln
für 7777/udp schließen.

## Deploys

Alle Deploy-Konfigurationen zeigen heute auf `server` mit Hestia. Nach dem Umschalten:
- ScriptPress `deploy/sites/<name>.conf`: Host `workbench`, `HOSTING=webhost` (setzt PR ScriptPress #72 voraus).
- LicenseHub, ShitheadStar, Ark, CalmGuide: Ziel-Host in ihren Deploy-Skripten auf `workbench` umstellen.
- devkit/beadskit mit webhost-Weg: PR ProjectTemplate #51 mergen und verteilen.
Bis dahin dürfen die umgezogenen Projekte **nicht** nach Prod deployt werden.

## Stand

| Datum | Umgezogen | Bemerkung |
|---|---|---|
| 2026-12-07 | scriptpress.de, felix-go.de, shithead.felix-go.de, ark.felix-go.de (+ ASA-Spielserver, 7777/udp) | Dienste auf Prod gestoppt und `disable`, DBs und Dateien final übertragen, Let's Encrypt auf workbench. Prod-Hestia: `API_ALLOWED_IP` + Firewall 8083 für 163.172.255.227 (ScriptPress-Webmail) |
| 2026-12-07 | kriegsdienstverweigerer.com (nur Domain selbst) | `www` und NS-Wechsel zu Cloudflare stehen noch aus, danach `webhost ssl` |

Gelernt: `SHOW GRANTS` über `mysql -N` verdoppelt die Backslashes in Hestias `felixoben\_…`-Grants. Rechte auf
workbench deshalb mit `GRANT ALL ON \`<db>\`.*` neu gesetzt.

Offen: license.felix-go.de, gta.felix-go.de, kompass-ruhr.felix-go.de, felix.chickenontour.de, regiehub.de,
CI-Runner-Pool, calmguide.de (Entscheidung offen), Deploy-Ziele der umgezogenen Projekte, Aufräumen auf Prod (Phase C).

## Kurswechsel 2026-12-07 (abends): HestiaCP statt DockPanel

Entscheidung des Users: DockPanel bringt hier nichts (Seiten passen nicht in sein Modell, Monitoring macht ControlHub).
Prod bleibt auf HestiaCP, der DockPanel-Umbau von Prod (dockpanel-migration.md) ist eingestellt. workbench wird bei
Scaleway mit Debian 12 neu installiert (RAID 1, `/` über die ganze Platte, kein `/data`) und bekommt HestiaCP wie Prod
(apache2 + nginx, php-fpm 8.5, MySQL 8, exim4/dovecot, clamav, spamassassin, ohne bind9 und FTP, Admin `felixoben`).

Vor der Neuinstallation: Dienste auf workbench gestoppt, Stand gesichert nach Prod `/root/workbench-sicherung-20261207`
(DB-Dumps, /opt/scriptpress, /opt/licensehub, /var/lib/licensehub, /etc/licensehub, /opt/shitheadstar,
/etc/shitheadstar, /srv/www, Ark `Saved/` und `config/`). Die Dienste auf Prod bleiben gestoppt (Auszeit akzeptiert).

Danach: Hestia-Vorlagen von Prod übernehmen, Web-Domains und DBs anlegen, Daten aus der Sicherung, Mail von
felix-go.de, regiehub.de, scriptpress.de (+ gta.felix-go.de) per Hestia-Backup von Prod, PTR und SPF.

## Stand 2026-12-08 (nachts): workbench mit HestiaCP

- Debian 12 neu (RAID 1, `/` 225 GB), HestiaCP 1.10.10 wie Prod (ohne bind9/FTP), Admin `felixoben`
  (Passwort in `/root/hestia-admin.txt`). Stolperstein: Scaleway legt bei der Installation einen Benutzer an, der wie
  der Hestia-Admin heißt (vorher `userdel -r`). `umask 077` im Install-Skript macht die apt-Schlüssel unlesbar.
  Nach dem Neustart starteten nginx/Apache vor der IP: `net.ipv4.ip_nonlocal_bind=1` + `After=network-online.target`.
- Eigene Vorlagen von Prod (`scriptpress-*`, `licensehub`, `shitheadstar`, `asa-panel`) + `shitheadstar-upgrade.conf`.
- `v-backup-user felixoben` auf Prod, auf workbench `v-restore-user` nur mit den umziehenden Web-Domains, den
  Mail-Domains felix-go.de, regiehub.de, scriptpress.de, kompass-ruhr.felix-go.de und ihren DBs; danach die neueren
  Dumps aus `/root/workbench-sicherung-20261207` darüber.
- ScriptPress spricht die lokale Hestia-API über `https://workbench.felix-go.de:8083` (Zertifikat geprüft, Access-Keys
  von Prod kopiert, `API_ALLOWED_IP` mit eigener IP). gta sendet über `mail.felix-go.de`.
- Läuft: felix-go.de, gta, kompass-ruhr, regiehub.de, license, shithead, ark (+ASA), scriptpress.de,
  kriegsdienstverweigerer.com, Mail der vier Domains.
- Offen: felix.chickenontour.de (DNS noch Strato → Prod, Dienst dort aktiv), PTR, SPF scriptpress.de,
  CI-Runner-Pool, Deploy-Ziele, Aufräumen auf Prod.
- 2026-12-08: Mail-Domains felix-go.de, regiehub.de, scriptpress.de, kompass-ruhr.felix-go.de auf Prod gelöscht (mit Ok
  des Users), vorher letzter Abgleich ohne neue Mails. Prod stellt Mails an diese Domains jetzt per MX an workbench zu.
- 2026-12-08: gta.felix-go.de wird nicht mehr gebraucht (User): Web-Domain auf workbench gelöscht, scriptpress@gta6guide
  gestoppt + disable, Aktivierung 42 freigegeben. DB felixoben_sp_gta6guide und /opt/scriptpress/sites/gta6guide bleiben
  vorerst als Sicherung. Lizenzen: alte Prod-Aktivierungen (25,26,27,34,36) freigegeben, Programme auf workbench neu
  aktiviert (FINGERPRINT_MISMATCH). MySQL wait_timeout 600 wie Prod.
- 2026-12-08: Backups. Prod-Agent zeigte auf LicenseHub 127.0.0.1:8090, jetzt `LH_URL=https://license.felix-go.de`
  (Token gültig). Agent `workbench` (id 2) in LicenseHub angelegt, restic + backup-agent installiert, Repo
  `restic/workbench`. Fehlt: Storage-Box-Freigabe für `/root/.ssh/storagebox_workbench.pub` (User), danach restic init,
  Dienst starten, Ziele 2,3,4,5,11,15 auf Agent 2 + system/mysql-all für workbench.
- 2026-12-08: CI-Runner-Pool auf workbench als Satellit (6 Kerne/8 GB, 4 Plätze, Docker 29.10.1). Fehlt: Schlüssel
  `root@workbench runner-pool` auf Prod in authorized_keys (User). Hinweis: Hestia-Firewall-Änderungen löschen Docker-
  Regeln, danach `systemctl restart docker`.
- 2026-12-08: Backup workbench aktiv: Sub-Account u694059-sub2 (extern erreichbar), Repo `sftp:storagebox:restic/workbench`,
  Agent 2 läuft. Ziele für workbench neu angelegt (asa, licensehub, mysql-all, scriptpress-{chickenontour,felixgo,kompass,
  regiehub}, system inkl. Mail/Hestia); die alten Ziele beim Agenten server (2,3,4,5,11,15) sind abgeschaltet, ihre
  Snapshots bleiben dort. Testlauf scriptpress-felixgo ok. CI-Pool: workbench als Satellit aktiv (4 Plätze).
- 2026-12-08: Prod aufgeräumt (User-Ok): Hestia-Web-Domains der umgezogenen Seiten, ihre DBs, Units (licensehub,
  shitheadstar, asa-*, scriptpress@{felixgo,kompass,regiehub,chickenontour,gta6guide}), /opt-/etc-/var-Verzeichnisse,
  /opt/asa, Benutzer licensehub/shitheadstar/ark, eigene Vorlagen, CLIs, Firewall 7777/udp + 8083 für workbench,
  API_ALLOWED_IP, Access-Keys, Sicherung /root/workbench-sicherung-20261207. Bleibt: buonanotte, spot, doclif, calmguide,
  Umami, /opt/scriptpress/bin. Backup-Ziel system von Prod ohne /opt/shitheadstar und /opt/asa/backups.
