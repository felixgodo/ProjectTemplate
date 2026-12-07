# Regeln für parallele Worker (gilt für alle `/{{SLUG}}-*`-Skills)

Mehrere Claude-Sessions arbeiten gleichzeitig. Die Warteschlange ist **beads** (`bd`), das
Protokoll sind die Review-Dateien unter `reviews/` (siehe CLAUDE.md), der Weg nach
`{{BASE}}` ist **PR + CI**.

## Session-Start
- Jede Session läuft in einem eigenen Worktree: `claude --worktree <rolle>-<n>` (z. B. `fix-1`).
  `scripts/beadskit/workers start …` bzw. `add …` startet die Sessions schon so.
  Ohne Worktree: `EnterWorktree` mit diesem Namen, bevor irgendetwas geändert wird.
- `bd` immer über `scripts/beadskit/bdw` aufrufen (im Folgenden `bdw`). Der Wrapper setzt den
  Worktree-Namen als Actor, sonst laufen alle Sessions unter demselben Namen.
- Die Datenbank liegt im Haupt-Checkout (`.beads/`), Worktrees finden sie selbst, der
  Dolt-Server startet bei Bedarf. Prüfen: `bdw context` zeigt `beads dir: …/.beads` des Haupt-Checkouts.
  Mit zwei Rechnern liegt sie auf dem Leitrechner; `.beads/` zeigt nur dorthin, und Worker
  beider Rechner teilen sich dieselben Issues, Claims und denselben Merge-Slot. Antwortet bd
  nicht (Leitrechner aus, Netz weg), nichts claimen und die Runde beenden.
- Die Worktree-Sandbox lehnt Bash-Befehle ab, die `git` in Pipes, `&&`/`||`-Ketten, Schleifen,
  Subshells, `$(…)` oder Heredocs enthalten. git-Befehle einzeln aufrufen und die Ausgabe lesen,
  bevor der nächste Schritt davon abhängt; längere Texte für beads mit dem Write-Tool in eine
  Datei schreiben (`bdw create … --body-file <datei>`, `bdw note <id> --file <datei>`).
- Abhängigkeiten im Worktree nachinstallieren, bevor Prüfkommandos laufen (siehe CLAUDE.md).

## Status-Modell in beads
| Label | Bedeutung | Wer nimmt es |
|---|---|---|
| `phase:fix` | Problem bekannt, Fix fehlt (oder Verify hat abgelehnt) | `/{{SLUG}}-fix` |
| `phase:verify` | PR offen, wartet auf unabhängige Prüfung | `/{{SLUG}}-verify` |
| `phase:merge` | geprüft und freigegeben, wartet auf den Merge-Slot | `/{{SLUG}}-verify` (wer den Slot sofort bekommt) |
| `tests` | Testabdeckung/Test-Infrastruktur | `/{{SLUG}}-verify` (wenn kein Verify offen) |
| `human` | Nur mit Freigabe des Users lösbar (Server, Konsole, Recht, Entscheidung) | niemand |
| `modul:<{{MODULES_PIPE}}>` | betroffenes Modul | Filter |
| `regression` | von `/{{SLUG}}-regress` auf `{{BASE}}` gefunden | `/{{SLUG}}-fix` (P1) |

Epics: Jeder Fund hängt unter einem Epic je Modul (`external_ref` `epic:<modul>`, dazu
`epic:tests`). Die ID findet `bdw list -t epic --all`. Neue Issues mit `--parent <epic-id>`
anlegen. Epics tragen keine Labels (Kinder würden sie erben) und werden nie geclaimt.

Metadaten am Issue: `branch`, `pr`, `fixer` (Actor des Fix-Workers).

- Reservieren nur atomar: `bdw ready --claim …` oder `bdw update <id> --claim`. Scheitert das,
  hat eine andere Session den Punkt – nächsten nehmen, nie mit `--force` übernehmen.
  `bdw ready` weckt vorher Issues, deren `defer --until` abgelaufen ist; also immer `bdw`, nicht `bd`.
- Während der Arbeit nach jedem größeren Schritt `bdw heartbeat <id>`, damit der Claim nicht
  als verwaist gilt.
- Abgeben: Labels/Notiz setzen, dann `bdw unclaim <id>`.
- Merge-Sperre (`bdw merge-slot acquire|release`): nur freigeben, was man selbst hält
  (`bdw merge-slot check` zeigt den Holder). `release` prüft den Holder **nicht**.

## Issues für den User (`human`)
Ein Issue mit `human` landet im Leitstand unter „Wartet auf dich“. Damit der User schnell
entscheiden kann, beginnt die Beschreibung mit dem Kern (ein bis zwei Sätze: was ist los, was
hängt daran) und endet mit genau einer dieser Formen:

- **Entscheidung:** ein Block `Optionen:` mit nummerierten Wegen, je eine Zeile, für sich
  verständlich, Folgen in Klammern, die Empfehlung zuerst und mit „(empfohlen)“ markiert:
  ```
  Optionen:
  1. Vorlage 5 als kaputt markieren, Clubs auf die eigene Seite bzw. Status 2 (empfohlen)
  2. Nutzungsbedingungen klären, bis dahin nichts ändern
  ```
  Der Leitstand zeigt jede Option als Knopf. Die Wahl kommt als Notiz
  `User-Entscheidung <datum>: Option 2: …` zurück, `human` fällt weg; wer das Issue danach
  nimmt, setzt genau diese Option um (ergänzender Text des Users gilt mit).
  Gibt man ein Issue zurück, darf der Block auch am Ende der Notiz stehen: Der Leitstand liest
  die Notes nach der letzten `User-Entscheidung` und zieht deren Optionen der Beschreibung vor.
- **Aufgabe nur für den User** (Zugang, Server, Konto, Geld): eine Zeile `Zu tun (User): …` mit
  dem, was zu tun ist. Der Leitstand zeigt dafür „Erledigt“, das schließt das Issue.

## Auslaufen (drain)
`scripts/beadskit/workers drain` legt eine Markierung für alle Worker an, `drain <rolle>` eine nur
für eine Rolle (z. B. `drain fix`). Danach hören die betroffenen Worker nach dem laufenden
Schritt auf. **Vor jedem neuen Claim** (und vor jeder neuen Such- oder Prüfrunde) prüfen, die
Rolle kommt aus dem Worktree-Namen (`fix-2` → `fix`):
```bash
scripts/beadskit/workers drain-check
```
Ein einzelner Befehl, damit die Sandbox ihn ohne Rückfrage erlaubt. Die Ausgabe beginnt mit
`DRAIN` oder lautet `kein Drain`, der Exit-Code ist immer 0: nie per `&&` vor
`merge-slot acquire` oder einen Claim hängen, erst die Ausgabe lesen.
- `DRAIN` → nichts Neues claimen, kurzen Bericht ausgeben, aufhören. Keine weitere Frage an
  den User. Unter `/loop` die Schleife beenden, wenn das geht; sonst endet jede weitere Runde
  sofort an dieser Prüfung.
- Laufende Arbeit wird **nie** wegen der Markierung abgebrochen, sondern zu einem sauberen
  Stand gebracht: PR offen und Übergabe auf `phase:verify` erledigt, oder Merge abgeschlossen
  und Merge-Slot freigegeben, oder mit Notiz `bdw unclaim <id>`. Ein Worker hält beim
  Aufhören weder einen Claim noch den Merge-Slot.
- Mitten in der Arbeit nicht nach der Markierung schauen, nur an den genannten Stellen.

## Leerlauf

Nur `DRAIN` beendet den `/loop`. Leere Runden sind kein Grund dafür, auch viele hintereinander
nicht: Neue Arbeit kommt jederzeit von anderen Workern (Such-Worker, Verify, Merge) oder vom User.
Ein Worker, der seinen Loop löscht (`CronDelete`, „Loop gestoppt“), verpasst sie, bis jemand ihn
von Hand neu startet. Eine leere Runde endet mit einer Zeile wie „nichts zu tun“, ohne Frage an den
User. Liefert der Claim jede Runde dasselbe Issue, das der Worker nicht bearbeiten darf, liegt ein
falsches Label vor: Label korrigieren oder `human`-Issue anlegen, den Loop aber weiterlaufen lassen.

## Harte Grenzen
- Kein Deploy, kein Neustart, keine Änderung auf Servern. Server nur lesend.
- Nie direkt nach `{{BASE}}` pushen, nie fremde Branches force-pushen. Nur der Verify-Worker
  merged. Ausnahmen: der Fix-Worker nach einem Rebase seines Fix-Branches, der Verify-Worker
  beim Rebase im Merge-Slot (beide `--force-with-lease`).
- Auf den Merge-Slot nie warten (`acquire` ohne `--wait`): belegt → andere Arbeit.
- Kein `bd config`, `bd init`, `bd setup`, `bd dolt remote …`, `bd delete`: `bd config` committet
  `.beads/config.yaml` ungefragt in den aktuellen Branch; die Einrichtung macht nur der User.
- Projektspezifische Grenzen: siehe unten.

## Review-Dateien
Jeder Branch legt nur **seine eigene** Datei an, gemeinsame Dateien fasst keiner an:
- Review als neue Datei `reviews/YYYY-MM-DD-HHMM-<beads-id>.md`, Template und Regeln in
  `reviews/README.md`. In der Zeile `Behebt:` die beads-ID.
- Neue Funde ohne Bezug zur Änderung als beads-Issue anlegen (`bdw create … -l
  phase:fix,modul:…`) und im Review unter „Offene Punkte“ mit der beads-ID nennen.

## Prüfkommandos
Wie in CLAUDE.md, passend zum Modul. Vor jedem Push und nach jedem Rebase erneut. Ausnahme:
der Verify-Worker nach einem konfliktfreien Rebase im Merge-Slot, dort prüft die CI den neuen
Stand.

## Projektspezifisch
<!-- Hier die Grenzen und Eigenheiten des Projekts eintragen (Server, Testgeräte, Commit-Stil, …). -->

## Mehrere Repos (BK_REPOS)
Gehören zum Projekt weitere Repos (`BK_REPOS` in `beads.project.sh`), legt das Label
`modul:<schlüssel>` fest, in welchem Repo ein Issue bearbeitet wird. Den Pfad liefert
`scripts/beadskit/workers repo-for <id>`. Ist es nicht dieses Repo:
- Branch, Commits, Prüfkommandos und PR im anderen Repo, in einem eigenen Worktree dort:
  `git -C <pfad> worktree add <pfad>/.claude/worktrees/<worker>-<id> -b fix/<id> origin/<ziel>`.
  `<ziel>` ist der Standard-Branch des anderen Repos
  (`git -C <pfad> rev-parse --abbrev-ref origin/HEAD`, ohne `origin/`).
- Beim Übergeben zusätzlich `--set-metadata repo=<schlüssel>`. Verify und Merge arbeiten dann
  mit `gh … -R <owner/name>` bzw. im Worktree des anderen Repos.
- Prüfkommandos und Review-Pflicht des anderen Repos gelten dort (dessen `CLAUDE.md`).
- Den Worktree im anderen Repo nach dem Merge entfernen (`git -C <pfad> worktree remove …`).
