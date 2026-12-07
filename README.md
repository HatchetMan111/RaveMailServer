# 📮 RaveMailServer

Ein-Klick-Installer für [Rave](https://github.com/henrikekblad/rave) (MIT) auf
Proxmox VE – im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE).

Rave ist ein selbst gehostetes **Webmail für alle deine Postfächer**: Gmail,
Outlook und jeder IMAP-Anbieter landen in einem Posteingang, den du selbst
besitzt. Dazu Gmail-artige Volltextsuche (auch im Text von PDF- und
Office-Anhängen), Zwei-Wege-Kalender, PWA-Push und ein einmaliger Gmail-Import.
Gesendet wird über das SMTP des jeweiligen Kontos – **kein MX-Eintrag, kein
Port 25**, nichts geht an eine Cloud.

Der Container bekommt Raves offiziellen **Docker-freien Debian-13-Stack**
(Rust-Binary aus dem Release, Dovecot als Mailstore, Apache Tika für die
Anhangssuche) plus ein eigenes **React/Vite-Dashboard „Rave Control"**
(Status, Benutzer, Update, Backup, Logs).

## Der Einzeiler

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)"
```

Danach ist Rave erreichbar unter **`http://<CT-IP>:3001`**, das Dashboard unter
**`http://<CT-IP>:3002`**. Die Zugangsdaten (Rave-Benutzer, Dashboard-Token,
Root-Passwort des Containers) stehen am Ende der Installation.

## Was der Container bekommt

| | |
|---|---|
| Container | Unprivilegiert, `nesting=1`, `onboot=1`, Hostname `rave`, nächste freie ID |
| Ressourcen | 2 vCPU, 2048 MB RAM, 512 MB Swap, 16 GB Disk (Thin-Pool bevorzugt) |
| Dienste | `rave` (Webmail :3001), `dovecot` (IMAP/LMTP/Sieve, localhost), `tika` (Anhangstext, localhost), `rave-control` (:3002) |
| Mail | `/srv/vmail/<domain>/<user>/Maildir`, Benutzer in `/etc/dovecot/auth/passwd` |
| Daten | `/var/lib/rave` (Datenbanken, Suchindex, Schlüssel) |
| systemd | Alle Units `enable`, `Restart=always`, `After=network-online.target` |
| Update | `rave-admin update` mit SHA-256-Prüfung und automatischem Rückfall |

Dovecot und Tika lauschen **nur auf localhost**; nach außen ist Rave allein.

> **Warum 16 GB statt 4–8?** Mail und Suchindex liegen im Container. 16 GB
> reichen für ein normales Postfach; bei großen Archiven wächst es mit
> `pct resize <id> rootfs +20G`.

## HTTPS, Domain, Passkeys

Rave arbeitet im LAN mit **http** (Modus `none`). Handy-Push, Passkeys und die
installierbare PWA brauchen einen sicheren Kontext, also HTTPS mit einem
echten Hostnamen. Zwei Wege:

```bash
# Eigener Reverse Proxy (Nginx Proxy Manager, Traefik, Caddy …)
... " --domain mail.example.com --https proxy
# → Proxy zeigt auf http://<CT-IP>:3001, WebSockets an

# HTTPS direkt im Container (Let's Encrypt, DNS muss auf die CT-IP zeigen, 80/443 offen)
... " --domain mail.example.com --https caddy
```

## Optionen

Hinter das schließende Anführungszeichen anhängen, z. B. `... " --id 215`:

```
--id ID              Container-ID (Default: nächste freie)
--hostname NAME      Hostname (Default: rave)
--storage NAME       Storage für die Disk (Default: automatisch – Thin-Pool vor dir)
--template-storage N Storage fürs Debian-Template
--rootfs GB          Disk (Default: 16 – Mail + Suchindex)
--cores N            vCPUs (Default: 2)
--memory MB          RAM (Default: 2048)
--swap MB            Swap (Default: 512)
--bridge BR          Bridge (Default: vmbr0)
--ip CIDR            Statische IP statt DHCP (+ --gateway)
--password PW        Root-Passwort des Containers (Default: generiert)
--sshkey PFAD|URL    Public-Key für SSH als root
--port PORT          Rave-Port (Default: 3001)
--control-port P     Dashboard-Port (Default: 3002)
--no-dashboard       Dashboard/Status-API weglassen
--domain NAME        Hostname für HTTPS/Passkeys (z. B. mail.example.com)
--https MODE         none (http im LAN, Default) | proxy | caddy
--version V          Rave-Release (Default: 0.7.0; auch: latest)
--ocr                Gescannte PDFs/Fotos lesen (Tesseract, +~1 GB RAM)
--ocr-langs CODES    OCR-Sprachen (Default: deu+eng)
--no-tika            Anhangstexte nicht indexieren (spart ~1,5 GB RAM)
--imaps              IMAPS :993 für Thunderbird/Handy
--admin-user MAIL    Erster Benutzer, wird Administrator
--admin-pass PW      Dessen Passwort (Default: generiert, wird ausgegeben)
--no-2fa             Administratoren ohne Zwei-Faktor-Pflicht
--force              Vorhandenen Container neu aufsetzen
--yes / -y           Rückfragen überspringen
--update             Aktualisieren (Mail, Benutzer, Daten bleiben)
--uninstall          Container löschen (ALLE Daten weg)
--status             Status anzeigen
--debug              Vollständiges bash -x-Trace
```

## Update / Status / Deinstall

```bash
# Rave aktualisieren – Mail, Benutzer und Einstellungen bleiben
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)" -- --update

# Status von Container und Diensten
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)" -- --status

# Backup vorher (landet im Container unter /root)
pct exec <CT-ID> -- rave-admin backup /root

# Löschen (Mail, Benutzer, alles)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)" -- --uninstall
```

## Benutzer

```bash
pct exec <CT-ID> -- rave-admin adduser anna@example.com      # fragt nach dem Passwort
pct exec <CT-ID> -- rave-admin admin anna@example.com on     # Administrator
pct exec <CT-ID> -- rave-admin list
pct exec <CT-ID> -- rave-admin status
```

Im Dashboard (Port 3002) geht das auch per Klick. Login im Webmail ist die
E-Mail-Adresse des Benutzers. Rave holt keine Mail von selbst: Nach dem
Anmelden unter **Settings → My account → Connected accounts → Add account**
die IMAP-Zugangsdaten der bestehenden Postfächer eintragen.

## Rave Control (Dashboard)

| | |
|---|---|
| URL | `http://<CT-IP>:3002` |
| Zugang | Token aus der Installations-Zusammenfassung (auch `/etc/rave-control/token`) |
| Zeigt | Dienste, Health, Benutzer, Speicher, Logs |
| Kann | Dienste neu starten, `rave-admin update`, Benutzer anlegen |

Der Dienst läuft als `ravecontrol` (nicht root) und darf nur über eine eng
gefasste sudo-Regel (`/etc/sudoers.d/rave-control`, geprüft mit `visudo -c`)
eingreifen: feste `systemctl restart`-, `journalctl`- und `rave-admin`-Aufrufe.
Keine freie Kommandozeile aus dem Browser.

## Troubleshooting

Das Installations-Script gibt bei Fehlern **immer die komplette Kette** aus:
Exit-Code, Zeile, fehlgeschlagenen Befehl, die letzten Logzeilen, den Zustand
aller Dienste im Container, die Dienst-Logs und den Health-Check. Der Container
bleibt zum Nachsehen stehen.

```bash
# Kompletter Trace (zum Melden)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)" -- --debug

# Log des Installers auf dem Host
ls -t /tmp/rave-installer-*.log | head -1

# Im Container
pct enter <CT-ID>
systemctl status rave dovecot tika rave-control
journalctl -u rave -n 50 --no-pager
rave-admin status
```

| Symptom | Ursache / Lösung |
|---|---|
| `pct start` scheitert, Container läuft nicht | Template-Architektur ≠ Host. Der Installer wählt das Template für die Host-Architektur; bei Mischbeständen `--force` mit passendem Host. |
| `Rave antwortet nicht auf /api/health` | `journalctl -u rave`. Häufig: Port belegt (`--port`) oder RAM zu klein (`--memory 3072`). |
| Anhangssuche findet nichts | `systemctl status tika`; Tika braucht ~1,5 GB RAM. Ohne Tika: `--no-tika` (dann nur Dateinamen). |
| Admin-Login schlägt fehl | `pct exec <id> -- rave-admin passwd <login>` setzt ein neues Passwort. |
| Push/Passkeys gehen nicht | Braucht HTTPS mit Hostname: `--domain … --https proxy\|caddy`. |
| Installation bricht bei „kein Storage“ ab | `--storage <name>` mit einem Storage, der `rootdir` kann (Datacenter → Storage). |

## Ohne Proxmox

Raves eigener Installer läuft auf jedem Debian 13 (auch VM):

```bash
RAVE_DOMAIN=mail.example.com bash deploy/lxc/install.sh
```

## Aufbau dieses Repos

```
install/rave.sh                 Host-Installer (Container anlegen, Payload, Verifikation)
deploy/payload/SHA256SUMS       Gepinnte Prüfsummen von Raves Installer (v0.7.0)
deploy/units/                   systemd-Units (Rave-Referenz + Rave Control)
deploy/rave-control/server.py   Dashboard-API (Python-Stdlib, kein pip)
deploy/sudoers/rave-control     Eng gefasste Rechte für das Dashboard
control/                        React/Vite-Dashboard (dist + dist.tar.gz committed,
                                Einzeiler lädt die Tarball, Checkout nutzt dist/)
harness/run.sh                  Mock-Harness (22 Fälle, 92 Assertions)
```

Version gepinnt: Raves Installer und `rave-admin` kommen aus dem Release-Tag
`v0.7.0` und werden **vor der Ausführung per SHA-256 geprüft**. Upstream ist
0.x – ein ungeplantes Sprung-Update kann Konfiguration ändern. Neue Version:
Tag und Hashes in `deploy/payload/` anheben, `harness/run.sh` laufen lassen.

## Getestet

- **106 Assertions in 25 Harness-Fällen** (`bash harness/run.sh`): Argumente,
  Storage-Ranking (Thin-Pool vor `dir`, Rückfall ohne Thin-Pool), ID-Wahl,
  Arch-Fallen, Fehlerkette, Idempotenz, `--force`, `--status`, `--update`,
  `--uninstall`, Lauf ohne Terminal — und der Einzeiler-Betrieb ohne
  Repo-Checkout, bei dem **jeder** Fremdpfad mit 404 beantwortet wird
  (so fiel auf, dass Upstream keine `SHA256SUMS` hat).
- **Echter Debian-13-VM-Test** (QEMU, kein Mock): Raves Installer aus dem
  gepinnten Release installiert, dann Reboot der VM. Danach:
  `rave`, `dovecot`, `tika` **enabled** und **active**, Health
  `{"status":"ok"}` (200), Web-UI HTTP 200, Benutzer und Mail erhalten,
  Dovecot/Tika nur auf localhost gebunden, Rave auf `0.0.0.0:3001`.
- **Rave Control im selben VM-Lauf**: Login mit Token, alle vier Dienste
  grün, Benutzerliste mit `anna@example.com`, Logs, Speicher,
  `restart-rave`-Aktion erfolgreich; `sudo -u ravecontrol sudo -n /bin/rm`
  wird verweigert (nur die freigegebenen Befehle laufen).

Live dabei gefundene und behobene Fehler: Token-Rechte (`0600` → `0640`,
sonst kann der eigene Dienst ihn nicht lesen), `NoNewPrivileges` /
`CapabilityBoundingSet` (machen `sudo` funktionslos), `overview`-Latenz
4,8 s → 0,6 s, Pfad-Traversal im SPA-Fallback, `--force`-Reihenfolge,
`pvesm`-Spalten und `pveam`-Spaltenparsing.

## Lizenz

Dieser Installer: MIT. Rave selbst: MIT (henrikekblad/rave).
