# Zweitserver workbench

`workbench.felix-go.de` (Scaleway Dedibox, 163.172.255.227, Debian 12, RAID 1, `/` 225 GB, 31 GB RAM) ist seit
2026-12-08 der zweite HestiaCP-Server neben Prod (`server.felix-go.de`, 88.198.39.62). Zugang: `ssh workbench` (root,
Key `~/.ssh/id_ed25519_workbench`), Hestia-Panel `https://workbench.felix-go.de:8083`, Benutzer `felixoben`.

## Was wo läuft

| | Prod (`server`) | workbench |
|---|---|---|
| Webseiten | spot (alle Domains), doclif.de, buonanotte.events, calmguide.de, stats.felix-go.de (Umami), server.felix-go.de | felix-go.de, regiehub.de, kompass-ruhr.felix-go.de, felix.chickenontour.de, license.felix-go.de (ControlHub/LicenseHub), shithead.felix-go.de, ark.felix-go.de (+ ASA-Spielserver, 7777/udp), scriptpress.de, kriegsdienstverweigerer.com, leitstand.felix-go.de (nur Tunnel-Ende) |
| Mail (Hestia) | spot-event.eu, buonanotte.events, calmguide.de, doclif.de | felix-go.de, regiehub.de, scriptpress.de, kompass-ruhr.felix-go.de |
| ScriptPress (`sp sites`) | spot, buonanotte | felixgo, kompass, regiehub, chickenontour |
| CI-Runner-Pool | Zentrale + 3 Plätze | Satellit, 4 Plätze (Slice 6 Kerne / 8 GB, Ark geht vor) |
| Backup-Agent | Agent `server`, Repo `restic/server` (Sub-Account sub1, nur Hetzner-Netz) | Agent `workbench`, Repo `restic/workbench` (Sub-Account sub2, extern erreichbar) |

Der Leitstand selbst läuft auf dem PC; dessen Tunnel endet seit dem Umzug auf workbench
(`~/.config/beadskit/remote.conf`: `LEITSTAND_SSH_HOST=workbench`).

Einrichtung wie Prod: HestiaCP 1.10.10 mit nginx + Apache, php-fpm 8.5, MySQL 8.0, exim4/dovecot, clamav, spamassassin,
iptables + fail2ban; ohne bind9 (DNS liegt bei Cloudflare) und ohne FTP. Java 17, Docker (nur für den CI-Pool).
PTR `163.172.255.227 → workbench.felix-go.de`.

## Deploys

Die Ziel-Hosts stehen in lokalen, nicht versionierten Dateien: LicenseHub und Ark `deploy/deploy.conf` (`HOST=workbench`),
ShitheadStar `deploy/server.env` (`SHS_HOST=root@workbench`). Die ScriptPress-Instanzen aktualisieren sich selbst über
den Updater (ControlHub).

## Stolpersteine (beim nächsten Umzug oder Neuaufsetzen)

- **Scaleway-Installation** legt einen Systembenutzer mit dem Namen aus dem Formular an. Heißt er wie der
  Hestia-Admin, bricht `hst-install.sh` ab („Username or Group already exists“) – vorher `userdel -r`.
- **Kein `umask 077` um `hst-install.sh`:** sonst sind die apt-Keyrings nur für root lesbar und apt verweigert alle
  Hestia-Quellen („repository is not signed“).
- **Boot:** nginx/Apache starteten vor der IP („Cannot assign requested address“). Abhilfe:
  `net.ipv4.ip_nonlocal_bind=1` und Drop-in `After=network-online.target`.
- **MySQL:** Hestia setzt `wait_timeout=10`; die Spring-Boot-Dienste brauchen 600 wie auf Prod (`/etc/mysql/my.cnf`).
- **Umzug zwischen Hestia-Servern:** `v-backup-user` auf der Quelle, auf dem Ziel `v-restore-user <user> <tar> '<web,…>'
  no '<mail,…>' '<db,…>' no no no` – nur die gewünschten Domains, Postfächer (mit Passwörtern, DKIM, Zertifikaten) und
  DBs. Eigene nginx-Vorlagen vorher nach `/usr/local/hestia/data/templates/web/nginx/` kopieren.
- **`SHOW GRANTS` über `mysql -N`** verdoppelt die Backslashes in Hestias `felixoben\_…`-Grants; beim Kopieren von
  DB-Benutzern Rechte neu setzen oder `v-restore-user` nehmen.
- **Lizenzen (ControlHub):** Zertifikate sind an den Fingerprint der Maschine gebunden. Nach dem Umzug alte Aktivierung
  freigeben („Seat freigeben“), mitkopierte `*.lic`/`licensehub.json` entfernen, Dienst neu starten → neue Aktivierung.
- **Backup-Agent:** spricht LicenseHub über `LH_URL`; nach dem Umzug von LicenseHub auf
  `https://license.felix-go.de` umstellen. Storage-Box-Sub-Accounts sind ohne „Externe Erreichbarkeit“ nur aus dem
  Hetzner-Netz erreichbar.
- **CLIs als Link:** `sp → /opt/scriptpress/bin/sp`, `asa → /opt/asa/bin/asa-ctl.sh` (sie laden Hilfsdateien neben sich).
- **Docker + Hestia-Firewall:** Hestia schreibt die iptables-Regeln neu und löscht dabei die von Docker; danach
  `systemctl restart docker`.
