#!/usr/bin/env bash
# =============================================================================
#  📮 Rave – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/RaveMailServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin Rave
#  (https://github.com/henrikekblad/rave, MIT): selbst gehostetes Webmail für
#  beliebig viele Postfächer (Gmail, Outlook, jeder IMAP-Anbieter) in einem
#  Posteingang, mit Volltextsuche inkl. Anhangstext, Zwei-Wege-Kalender,
#  PWA-Push und Gmail-Import. Nach dem Vorbild der Proxmox VE Community
#  Scripts.
#
#  Architektur im Container: Raves offizieller Docker-freier Debian-13-Stack
#  – alles aus Debian-Paketen und dem gepinnten Release-Tarball:
#    rave     Webmail (Rust-Binary, Next.js-UI)      :3001
#    dovecot  Mailstore (IMAP/LMTP/Sieve, localhost)
#    tika     Apache Tika für Anhangstext-Suche      (localhost)
#  Dazu „Rave Control“ (React/Vite + kleine Status-API) auf :3002 –
#  Dienste, Benutzer, Update, Backup, Logs.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 215 --domain mail.example.com --https proxy
#
#  Update / Deinstall / Status / Debug:
#    ... " --update   |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # erscheint in --status und im Log – hilft bei Fehlersuche
APP_NAME="rave"
UPSTREAM_OWNER="henrikekblad"
UPSTREAM_REPO="rave"
REPO_OWNER="HatchetMan111"
REPO_NAME="RaveMailServer"
REPO_REF="main"             # Ref für Dashboard/Units (Payload kommt vom Release-Tag)
PAYLOAD_TAG="v${RAVE_VERSION:-0.7.0}"   # Release-Tag, aus dem Raves Installer kommt
CONTROL_TOKEN=""            # wird beim Anlegen erzeugt/gelesen
# Rave-Version: fest gepinnt (Release-Tag). Upstream ist 0.x – ein
# ungeplantes Sprung-Update kann Konfiguration ändern, deshalb kein "latest"
# als Default. Mit --version 0.7.0 (oder --version latest) überschreibbar.
RAVE_VERSION="0.7.0"
CT_ID=""                    # leer = nächste freie ID (pvesh get /cluster/nextid)
CT_HOSTNAME="rave"
CT_STORAGE=""               # leer = automatisch (Thin-Pools vor dir-Storages)
CT_TEMPLATE_STORAGE=""      # leer = automatisch (vztmpl-fähiger Storage)
CT_ROOTFS=16                # GB – Mail + Suchindex + Daten liegen im CT
CT_CORES=2                  # Rave + Dovecot + Tika
CT_MEMORY=2048              # MB – Rave 150–500, Dovecot 50–200, Tika bis ~1,5 GB
CT_SWAP=512                 # MB Puffer
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.178.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""             # aufgelöste Key-Datei für pct create
UI_PORT=3001                # Rave (Upstream-Default)
CONTROL_PORT=3002           # Dashboard „Rave Control“
WITH_CONTROL=1              # 0 = --no-dashboard (keine Status-API)
RAVE_DOMAIN=""              # Hostname für HTTPS/Passkeys (leer = CT-IP, http)
RAVE_HTTPS="none"           # none = http im LAN | proxy = Reverse Proxy davor | caddy = Let's Encrypt im CT
RAVE_OCR=0                  # 1 = gescannte PDFs/Fotos per Tesseract lesen (+~1 GB RAM)
RAVE_OCR_LANGS="deu+eng"
RAVE_IMAPS=0                # 1 = IMAPS :993 für Thunderbird/Handy
RAVE_TIKA=1                 # 0 = Anhangstexte nicht indexieren (spart ~1,5 GB)
RAVE_ADMIN_USER=""          # erster Benutzer (wird Administrator)
RAVE_ADMIN_PASSWORD=""      # leer = generieren und einmal ausgeben
RAVE_ADMIN_REQUIRE_2FA="true"
FORCE_RECREATE=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
ASSUME_YES=false
WORK_DIR=""                 # mktemp -d in main(); wird beim Exit entfernt
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar.
# shellcheck disable=SC2016  # Absicht: Literal, das ausgegeben wird
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/RaveMailServer/main/install/rave.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[1;31m'; GREEN=$'\033[1;32m'
    YELLOW=$'\033[1;33m'; NC=$'\033[0m'
    CM="✔"; CROSS="✖"; INFO="●"; WARN="▲"
else
    BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; NC=""
    CM="[ok]"; CROSS="[FEHLER]"; INFO="[i]"; WARN="[warn]"
fi

_log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$(redact "$*")" >>"$LOG_FILE" 2>/dev/null || true; }

# redact: Passwörter/Tokens aus Log und Fehlerkette entfernen.
redact() {
    local t=$1
    t=${t//--password/--password}
    printf '%s' "$t" | sed -E \
        -e 's/(--password[ =])[^ ]+/\1<entfernt>/g' \
        -e 's/(RAVE_ADMIN_PASSWORD=)[^ ]+/\1<entfernt>/g'
}
msg_info() { printf ' %s%s%s %b\n' "$YELLOW" "$INFO" "$NC" "$1"; _log "INFO  $1"; }
msg_ok()   { printf ' %s%s%s %s\n' "$GREEN" "$CM" "$NC" "$1"; _log "OK    $1"; }
msg_warn() { printf ' %s%s%s %b\n' "$YELLOW" "$WARN" "$NC" "$1" >&2; _log "WARN  $1"; }
msg_error(){ printf ' %s%s%s %b\n' "$RED" "$CROSS" "$NC" "$1" >&2; _log "ERROR $1"; }
die()      { msg_error "$1"; exit 1; }

# Wie die, aber mit der Fehlerkette: Exit-Code-Pfade, die kein Kommando
# scheitern lassen (cmd || die …), lösen den ERR-Trap nicht aus – hier wird
# der Kontext deshalb ausdrücklich ausgegeben.
die_chain() {
    local ec=${2:-1}
    msg_error "$1"
    if [[ -f "$LOG_FILE" ]]; then
        printf '\n%s── Letzte Logzeilen (%s) ──%s\n' "$DIM" "$LOG_FILE" "$NC" >&2
        tail -n 25 "$LOG_FILE" | sed 's/^/    /' >&2
    fi
    # Container-Zustand und Dienst-Logs gehören zur Kette: bei einem Fehler
    # im Container ist das die eigentliche Ursache.
    dump_container_diagnostics
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" >/dev/null 2>&1; then
        printf '\n    Der Container bleibt zum Nachsehen erhalten: pct enter %s\n' "$CT_ID" >&2
    fi
    exit "$ec"
}

header_info() {
    cat <<'EOF'
    ____
   / __ \____ __   _____
  / /_/ / __ `/ | / / _ \
 / _, _/ /_/ /| |/ /  __/
/_/ |_|\__,_/ |___/\___/    Webmail für alle Postfächer – als Proxmox-LXC
EOF
    printf '  %sInstaller %s · Rave %s · Proxmox VE%s\n\n' \
        "$DIM" "$INSTALLER_VERSION" "$RAVE_VERSION" "$NC"
}

# ── Fehlerkette ────────────────────────────────────────────────────────────
# Bei einem Fehler wird IMMER die komplette Kette ausgegeben: Exit-Code,
# Zeile, Befehl, letzte Logzeilen, Container-Zustand und Dienst-Logs.
dump_container_diagnostics() {
    [[ -n "${CT_ID:-}" ]] || return 0
    pct status "$CT_ID" >/dev/null 2>&1 || return 0
    printf '\n%s── Container %s: Diagnose ──%s\n' "$DIM" "$CT_ID" "$NC" >&2
    pct status "$CT_ID" 2>&1 | sed 's/^/    /' >&2 || true
    local unit
    local st
    for unit in rave dovecot tika rave-control; do
        st=$(pct exec "$CT_ID" -- systemctl is-active "$unit" 2>/dev/null | head -n1)
        printf '    %-13s %s\n' "$unit:" "${st:-unbekannt}" >&2
    done
    printf '\n%s── journalctl -u rave (letzte 25) ──%s\n' "$DIM" "$NC" >&2
    pct exec "$CT_ID" -- journalctl -u rave -n 25 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
    printf '\n%s── journalctl -u rave-control (letzte 15) ──%s\n' "$DIM" "$NC" >&2
    pct exec "$CT_ID" -- journalctl -u rave-control -n 15 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
    printf '\n%s── Health-Check (Port %s) ──%s\n' "$DIM" "$UI_PORT" "$NC" >&2
    pct exec "$CT_ID" -- curl -fsS --max-time 5 "http://127.0.0.1:$UI_PORT/api/health" 2>&1 |
        sed 's/^/    /' >&2 || printf '    keine Antwort auf /api/health\n' >&2
    pct exec "$CT_ID" -- curl -fsS --max-time 5 -o /dev/null -w '    Web-UI: HTTP %{http_code}\n' \
        "http://127.0.0.1:$UI_PORT/" 2>&1 | sed 's/^/    /' >&2 || true
    printf '\n%s── Rave-Status ──%s\n' "$DIM" "$NC" >&2
    pct exec "$CT_ID" -- /usr/sbin/rave-admin status 2>/dev/null | sed 's/^/    /' >&2 || true
}

on_error() {
    local ec=$1 line=$2 cmd=$3
    trap - ERR
    set +e
    echo
    msg_error "Installationsfehler – Exit-Code $ec in Zeile $line"
    printf '    Fehlgeschlagener Befehl: %s\n' "$cmd" >&2
    if [[ -f "$LOG_FILE" ]]; then
        printf '\n%s── Letzte Logzeilen (%s) ──%s\n' "$DIM" "$LOG_FILE" "$NC" >&2
        tail -n 40 "$LOG_FILE" | sed 's/^/    /' >&2
    fi
    dump_container_diagnostics
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" >/dev/null 2>&1; then
        printf '\n    Der Container bleibt zum Nachsehen erhalten:\n' >&2
        printf '      pct enter %s\n' "$CT_ID" >&2
        printf '      Entfernen: pct stop %s && pct destroy %s\n' "$CT_ID" "$CT_ID" >&2
    fi
    printf '\n    Vollständiger Trace (zum Melden):\n' >&2
    printf '      %s --debug\n\n' "$ONE_LINER" >&2
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# `bash -c "$(...)" --debug` belegt $0 mit "--debug" statt $1.
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    exec 19>>"$LOG_FILE"
    BASH_XTRACEFD=19
    PS4='+ ${LINENO}: '
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # Der Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    local name="${1:-}"
    [[ -n "$name" ]] || return 1
    pct list 2>/dev/null | awk '{print $NF}' | grep -qx "$name"
}

id_in_use() {
    pct status "$1" >/dev/null 2>&1
}

find_free_id() {
    local id="" used
    if command -v pvesh >/dev/null 2>&1; then
        id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ ! "$id" =~ ^[0-9]+$ ]]; then
        used=$(pct list 2>/dev/null | awk 'NR>1 {print $1}')
        id=100
        while grep -qx "$id" <<<"$used"; do id=$((id + 1)); done
    fi
    printf '%s\n' "$id"
}

host_arch() {
    if command -v dpkg >/dev/null 2>&1; then
        dpkg --print-architecture 2>/dev/null && return
    fi
    [[ "$(uname -m 2>/dev/null)" == aarch64 ]] && echo arm64 || echo amd64
}

# ── Storage-Wahl: Thin-Pools vor dir-Storages ──────────────────────────────
# Philips Vorgabe: neue Container landen automatisch auf dem großen
# Thin-Pool (local-lvm), nie auf der Host-Root-Platte (dir).
storage_rank() {
    case "$1" in
        lvmthin)                      echo 0 ;;
        zfspool)                      echo 1 ;;
        btrfs)                        echo 2 ;;
        lvm)                          echo 3 ;;
        cephfs|rbd)                   echo 4 ;;
        nfs|cifs|glusterfs|sheepdog)  echo 6 ;;
        dir)                          echo 9 ;;
        *)                            echo 7 ;;
    esac
}

size_to_mb() {
    # pvesm status liefert den freien Platz als KiB-Zahl; ältere Formate
    # schreiben "157.00G"/"512.00M". Beides → MB.
    local v="$1" unit n
    if [[ "$v" =~ ^[0-9]+$ ]]; then echo $((v / 1024)); return; fi
    [[ "$v" =~ ^[0-9.]+$ ]] || { echo 0; return; }
    unit="${v: -1}"
    n="${v%[A-Za-z]}"
    n="${n%%.*}"
    [[ -n "$n" ]] || n=0
    case "$unit" in
        T) echo $((n * 1024 * 1024)) ;;
        G) echo $((n * 1024)) ;;
        M) echo "$n" ;;
        K) echo $((n / 1024)) ;;
        *) echo 0 ;;
    esac
}

# best_storage <content>  → Storage-Name (Thin zuerst, dann freier Platz)
best_storage() {
    local content=$1
    # Spalten: Name Type Status Total Used Available %  → $1 $2 $3 $4 $5 $6
    pvesm status --content "$content" 2>/dev/null |
        awk 'NR>1 && $3=="active" && $6 != "" {print $1, $2, $6}' |
        while read -r name type free; do
            printf '%s %s %s\n' "$(storage_rank "$type")" "$(size_to_mb "$free")" "$name"
        done |
        sort -k1,1n -k2,2nr |
        awk 'NR==1 {print $3}'
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget ...)" --id 5` belegt das ERSTE Argument
    # nach dem Script-String mit $0, nicht $1 – die Option würde still
    # geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)                CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)          CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)           CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --template-storage)  CT_TEMPLATE_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)            CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)             CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)            CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)              CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)            CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)                CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)           CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)          CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)            CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)              UI_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --control-port)      CONTROL_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-dashboard)      WITH_CONTROL=0; i=$((i+1)) ;;
            --domain)            RAVE_DOMAIN="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --https)             RAVE_HTTPS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)           RAVE_VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ocr)               RAVE_OCR=1; i=$((i+1)) ;;
            --ocr-langs)         RAVE_OCR=1; RAVE_OCR_LANGS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-tika)           RAVE_TIKA=0; i=$((i+1)) ;;
            --imaps)             RAVE_IMAPS=1; i=$((i+1)) ;;
            --admin-user)        RAVE_ADMIN_USER="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-pass)        RAVE_ADMIN_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-2fa)            RAVE_ADMIN_REQUIRE_2FA="false"; i=$((i+1)) ;;
            --force)             FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)            ASSUME_YES=true; i=$((i+1)) ;;
            --update)            UPDATE=true; i=$((i+1)) ;;
            --uninstall)         UNINSTALL=true; i=$((i+1)) ;;
            --status)            STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)             i=$((i+1)) ;;
            --)                  i=$((i+1)) ;;
            --help|-h)           print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done

    local p
    for p in "$UI_PORT" "$CONTROL_PORT"; do
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [[ "$p" -lt 1 || "$p" -gt 65535 ]]; then
            die "Ungültiger Port: '$p' (1–65535 erwartet)"
        fi
    done
    if [[ "$UI_PORT" == "$CONTROL_PORT" ]]; then
        die "Rave-Port und Dashboard-Port dürfen nicht identisch sein ($UI_PORT)."
    fi
    for p in "$CT_ROOTFS" "$CT_CORES" "$CT_MEMORY" "$CT_SWAP"; do
        [[ "$p" =~ ^[0-9]+$ ]] || die "Ungültiger Zahlenwert: '$p'"
    done
    # Mail + Suchindex liegen im Container: unter 8 GB wird es eng.
    [[ "$CT_ROOTFS" -ge 8 ]] || die "--rootfs: mindestens 8 GB (Mail + Suchindex)."
    [[ "$CT_MEMORY" -ge 1024 ]] || die "--memory: mindestens 1024 MB (Rave + Dovecot + Tika)."
    [[ "$CT_MEMORY" -ge 1536 ]] || msg_warn "Unter 1536 MB RAM wird Tika (Anhangssuche) knapp – --no-tika wäre sparsamer."
    [[ "$CT_CORES" -ge 1 ]] || die "--cores: mindestens 1."
    [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] ||
        die "Ungültiger Hostname: '$CT_HOSTNAME' (Kleinbuchstaben, Ziffern, Bindestrich)"
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ && "$CT_ID" -ge 100 ]]; then
        die "Ungültige CT-ID: '$CT_ID' (ab 100)"
    fi
    case "$RAVE_HTTPS" in
        none|proxy|caddy) ;;
        *) die "--https muss none, proxy oder caddy sein – erhalten: '$RAVE_HTTPS'" ;;
    esac
    [[ "$RAVE_VERSION" =~ ^(latest|v?[0-9]+\.[0-9]+\.[0-9]+.*)$ ]] ||
        die "Ungültige Version: '$RAVE_VERSION' (erwartet z. B. 0.7.0 oder latest)"
    RAVE_VERSION="${RAVE_VERSION#v}"
    [[ "$RAVE_ADMIN_REQUIRE_2FA" =~ ^(true|false)$ ]] || die "--no-2fa: interner Wert ungültig"
    [[ "$RAVE_OCR" =~ ^[01]$ ]] || die "OCR: 0 oder 1"
    [[ "$RAVE_OCR_LANGS" =~ ^[a-z0-9_]+(\+[a-z0-9_]+)*$ ]] ||
        die "--ocr-langs: Tesseract-Codes mit '+' (z. B. deu+eng)"
    if [[ "$RAVE_HTTPS" != none ]]; then
        [[ -n "$RAVE_DOMAIN" ]] || die "--https $RAVE_HTTPS braucht --domain (z. B. mail.example.com)"
    fi
    if [[ -n "$RAVE_DOMAIN" ]]; then
        RAVE_DOMAIN="${RAVE_DOMAIN,,}"
        RAVE_DOMAIN="${RAVE_DOMAIN#https://}"; RAVE_DOMAIN="${RAVE_DOMAIN#http://}"
        RAVE_DOMAIN="${RAVE_DOMAIN%%/*}"
        [[ "$RAVE_DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] ||
            die "Ungültiger Domänenname: '$RAVE_DOMAIN'"
    fi
    if [[ -n "$RAVE_ADMIN_USER" && ! "$RAVE_ADMIN_USER" =~ ^[a-z0-9][a-z0-9._%+-]*@[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        die "--admin-user: E-Mail-Adresse erwartet (z. B. anna@example.com) – erhalten: '$RAVE_ADMIN_USER'"
    fi
    if [[ "$CT_IP" != dhcp ]]; then
        [[ "$CT_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] ||
            die "--ip: 'dhcp' oder eine Adresse mit Präfix (z. B. 192.168.1.50/24)"
        [[ -n "$CT_GATEWAY" ]] || die "--ip (statisch) braucht --gateway"
        [[ "$CT_GATEWAY" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--gateway: IPv4-Adresse erwartet"
    fi
}

print_help() {
    cat <<EOF
📮 Rave – Proxmox-Installer (Webmail für alle Postfächer, henrikekblad/rave)

Installation:
  $ONE_LINER

Optionen (hinter das schließende Anführungszeichen):
  --id ID              Container-ID (Default: nächste freie)
  --hostname NAME      Hostname (Default: rave)
  --storage NAME       Storage für die Disk (Default: Thin-Pool vor dir)
  --template-storage N Storage fürs Template (Default: automatisch)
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
  --version V          Rave-Release (Default: $RAVE_VERSION, oder latest)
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

Beispiele:
  $ONE_LINER -- --id 215
  $ONE_LINER -- --domain mail.example.com --https proxy
  $ONE_LINER -- --admin-user anna@example.com --ocr
  $ONE_LINER -- --update
EOF
}

# ── Ausführung mit Log ─────────────────────────────────────────────────────
# run_log <beschreibung> <befehl...>  – Ausgabe in die Logdatei, Fehler mit
# Kontext. Bewusst KEIN stilles Verschlucken: schlägt es fehl, steht die
# Beschreibung im Log und der ERR-Trap zeigt die Kette.
run_log() {
    local desc=$1; shift
    _log "RUN   $desc :: $*"
    # Nie das Klartext-Passwort in die Logdatei schreiben.
    printf '\n$ %s\n' "$(redact "$*")" >>"$LOG_FILE"
    "$@" >>"$LOG_FILE" 2>&1
}

ct_run() { run_log "im Container: $*" pct exec "$CT_ID" -- "$@"; }

# have_tty: ohne Terminal (Pipe, CI, `wget -O-`) darf ein `read </dev/tty`
# nicht mit "No such device" abbrechen – dann gilt die Voreinstellung.
have_tty() { [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null; }

# ── Vorprüfungen ───────────────────────────────────────────────────────────
require_host() {
    [[ $EUID -eq 0 ]] || die "Bitte als root auf dem Proxmox-Host ausführen (sudo -i)."
    command -v pveversion >/dev/null 2>&1 ||
        die "Das ist kein Proxmox-VE-Host (pveversion fehlt).\n  Auf einem Debian-Server ohne Proxmox: Raves eigener Installer, siehe README."
    local pve
    pve=$(pveversion | sed -n 's|^pve-manager/\([0-9]*\)\..*|\1|p')
    [[ "$pve" == 8 || "$pve" == 9 ]] ||
        die "Proxmox VE 8 oder 9 nötig – gefunden: $(pveversion)"
    for c in pct pvesh pvesm pveam; do
        command -v "$c" >/dev/null 2>&1 || die "'$c' fehlt – ist das ein vollständiger Proxmox-Host?"
    done
}

# ── --status ───────────────────────────────────────────────────────────────
show_status() {
    local id=""
    if [[ -n "$CT_ID" ]]; then
        id="$CT_ID"
    else
        id=$(pct list 2>/dev/null | awk -v n="$CT_HOSTNAME" '$NF == n {print $1; exit}')
        if [[ -z "$id" ]]; then
            id=$(pct list 2>/dev/null | awk 'NR>1 && $NF ~ /^rave/ {print $1; exit}')
        fi
    fi
    if [[ -z "$id" ]]; then
        msg_error "Kein Rave-Container gefunden (Hostname '$CT_HOSTNAME')."
        printf '  Vorhandene Container:\n'
        pct list 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    echo
    printf '%sRave-Container %s (%s)%s\n' "$BOLD" "$id" "$CT_HOSTNAME" "$NC"
    pct status "$id" 2>/dev/null | sed 's/^/  /'
    local ip
    ip=$(pct exec "$id" -- ip -4 -o addr show dev eth0 2>/dev/null |
        awk '{for (i = 1; i <= NF; i++) if ($i == "inet") {print $(i + 1); exit}}' | cut -d/ -f1)
    [[ -n "$ip" ]] && printf '  IP:        %s\n' "$ip"
    printf '  Rave:      %s\n' "$(pct exec "$id" -- /usr/sbin/rave-admin status 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    local unit
    for unit in rave dovecot tika rave-control; do
        printf '  %-10s %s\n' "$unit:" "$(pct exec "$id" -- systemctl is-active "$unit" 2>/dev/null || echo -)"
    done
    printf '  Health:    %s\n' "$(pct exec "$id" -- curl -fsS "http://127.0.0.1:$UI_PORT/api/health" 2>/dev/null || echo 'keine Antwort')"
    [[ -n "$ip" ]] && printf '  Webmail:   http://%s:%s\n' "$ip" "$UI_PORT"
    [[ -n "$ip" && "$WITH_CONTROL" == 1 ]] && printf '  Control:   http://%s:%s\n' "$ip" "$CONTROL_PORT"
    echo
}

# ── --uninstall ────────────────────────────────────────────────────────────
do_uninstall() {
    local id=""
    if [[ -n "$CT_ID" ]]; then
        id="$CT_ID"
    else
        id=$(pct list 2>/dev/null | awk -v n="$CT_HOSTNAME" '$NF == n {print $1; exit}')
    fi
    if [[ -z "$id" ]]; then
        msg_warn "Kein Container '$CT_HOSTNAME' vorhanden – nichts zu löschen."
        pct list 2>/dev/null | sed 's/^/    /'
        return 0
    fi
    msg_warn "Container $id ('$CT_HOSTNAME') wird GELÖSCHT – Mail, Benutzer und Einstellungen sind danach weg."
    printf '  Zum Sichern vorher: pct exec %s -- rave-admin backup /root\n' "$id"
    if [[ "$ASSUME_YES" != true ]]; then
        have_tty || die "--uninstall löscht alle Daten: bitte interaktiv ausführen oder --yes mitgeben."
        local a
        read -r -p "  Wirklich löschen? Container-ID zum Bestätigen eintippen: " a </dev/tty
        [[ "$a" == "$id" ]] || die "Abgebrochen (Eingabe war nicht '$id')."
    fi
    msg_info "Stoppe Container $id"
    pct stop "$id" 2>/dev/null || true
    for _ in $(seq 1 30); do
        pct status "$id" 2>/dev/null | grep -q stopped && break
        sleep 1
    done
    msg_info "Lösche Container $id"
    pct destroy "$id"
    msg_ok "Container $id gelöscht. Das Debian-Template bleibt im Storage (pveam list)."
}

# ── --update ───────────────────────────────────────────────────────────────
do_update() {
    local id=""
    if [[ -n "$CT_ID" ]]; then
        id="$CT_ID"
    else
        id=$(pct list 2>/dev/null | awk -v n="$CT_HOSTNAME" '$NF == n {print $1; exit}')
    fi
    [[ -n "$id" ]] || die "Kein Rave-Container '$CT_HOSTNAME' gefunden. Neu installieren: $ONE_LINER"
    CT_ID="$id"
    msg_info "Aktualisiere Rave in Container $CT_ID"
    update_helpers_in_ct
    msg_info "Rave-Release (rave-admin update) – Daten und Mail bleiben"
    # rave-admin update kopiert die Datenbanken und rollt bei Fehlschlag zurück.
    if ! run_log "rave-admin update" pct exec "$CT_ID" -- /usr/sbin/rave-admin update; then
        msg_error "rave-admin update ist fehlgeschlagen – Details:"
        tail -n 25 "$LOG_FILE" | sed 's/^/    /'
        die_chain "Update abgebrochen (Rave läuft ggf. noch auf der alten Version: rave-admin rollback)"
    fi
    if [[ "$WITH_CONTROL" == 1 ]]; then
        install_control_in_ct
    fi
    verify_installation
}

print_summary() {
    local ip=$1 admin_note=$2
    echo
    printf '%s╭──────────────────────────────────────────────────────────────╮%s\n' "$GREEN" "$NC"
    printf '%s│%s  %s📮 Rave ist installiert%s                                    %s│%s\n' "$GREEN" "$NC" "$BOLD" "$NC" "$GREEN" "$NC"
    printf '%s╰──────────────────────────────────────────────────────────────╯%s\n' "$GREEN" "$NC"
    echo
    printf '  %sContainer%s   %s (%s), Debian 13, unprivilegiert, onboot=1\n' "$BOLD" "$NC" "$CT_ID" "$CT_HOSTNAME"
    printf '  %sWebmail%s     http://%s:%s\n' "$BOLD" "$NC" "$ip" "$UI_PORT"
    if [[ "$WITH_CONTROL" == 1 ]]; then
        printf '  %sControl%s     http://%s:%s\n' "$BOLD" "$NC" "$ip" "$CONTROL_PORT"
        printf '                Token: %s\n' "$CONTROL_TOKEN"
    fi
    case "$RAVE_HTTPS" in
        none)  printf '  %sHTTPS%s       aus – Passkeys/Push brauchen eine Domain (--domain + --https proxy|caddy)\n' "$BOLD" "$NC" ;;
        proxy) printf '  %sHTTPS%s       https://%s → Reverse Proxy auf http://%s:%s (WebSockets an)\n' "$BOLD" "$NC" "$RAVE_DOMAIN" "$ip" "$UI_PORT" ;;
        caddy) printf '  %sHTTPS%s       https://%s (Caddy holt das Zertifikat beim ersten Aufruf)\n' "$BOLD" "$NC" "$RAVE_DOMAIN" ;;
    esac
    [[ -n "$admin_note" ]] && printf '  %sLogin%s       %s\n' "$BOLD" "$NC" "$admin_note"
    echo
    printf '  %sNächste Schritte%s\n' "$BOLD" "$NC"
    printf '    1. Webmail öffnen, anmelden\n'
    printf '    2. Settings → My account → Connected accounts → Add account\n'
    printf '       (Gmail/Outlook/IMAP-Zugangsdaten des Postfachs eintragen)\n'
    [[ -n "$RAVE_DOMAIN" ]] || printf '    3. Für Handy-Push/Passkeys: --domain + --https proxy|caddy nachziehen\n'
    echo
    printf '  %sVerwaltung%s\n' "$BOLD" "$NC"
    printf '    Benutzer   pct exec %s -- rave-admin adduser anna@example.com\n' "$CT_ID"
    printf '    Update     %s -- --update\n' "$ONE_LINER"
    printf '    Status     %s -- --status\n' "$ONE_LINER"
    printf '    Backup     pct exec %s -- rave-admin backup /root\n' "$CT_ID"
    printf '    Shell      pct enter %s\n' "$CT_ID"
    printf '    Log        %s\n' "$LOG_FILE"
    echo
    printf '  %sRave bringt keinen MX- und keinen Port-25-Dienst mit:%s Mail wird per\n' "$DIM" "$NC"
    printf '  %sIMAP von den bestehenden Postfächern geholt, gesendet über deren SMTP.%s\n\n' "$DIM" "$NC"
}

# ── main ───────────────────────────────────────────────────────────────────
main() {
    header_info
    parse_args "$@"
    WORK_DIR=$(mktemp -d "/tmp/${APP_NAME}-installer.XXXXXX")
    chmod 0700 "$WORK_DIR"
    # shellcheck disable=SC2064  # WORK_DIR ist beim Trap-Setzen gesetzt
    trap "rm -rf '$WORK_DIR'" EXIT

    # `bash -c "$(...)" -- --update` belegt $0 mit "--", das echte Arg mit $1.
    if [[ "$0" == "--update" || "$0" == "--uninstall" || "$0" == "--status" ]]; then
        case "$0" in
            --update) UPDATE=true ;;
            --uninstall) UNINSTALL=true ;;
            --status) STATUS_CHECK=true ;;
        esac
    fi

    ( umask 077; : >>"$LOG_FILE" ) 2>/dev/null || true
    chmod 0600 "$LOG_FILE" 2>/dev/null || true
    _log "=== Rave-Installer $INSTALLER_VERSION gestartet: $* ==="

    if [[ "$STATUS_CHECK" == true ]]; then
        require_host
        show_status
        return 0
    fi
    if [[ "$UNINSTALL" == true ]]; then
        require_host
        do_uninstall
        return 0
    fi
    if [[ "$UPDATE" == true ]]; then
        require_host
        do_update
        return 0
    fi

    require_host

    # ── Bestehender Container? ──────────────────────────────────────────────
    # Wichtig: erst --force abarbeiten, DANN prüfen. Sonst blockiert ein
    # alter Container auf derselben ID den Neuanlegen-Pfad.
    if [[ "$FORCE_RECREATE" == true ]]; then
        local target="${CT_ID:-$(pct list 2>/dev/null | awk -v n="$CT_HOSTNAME" '$NF == n {print $1; exit}')}"
        if [[ -n "$target" ]] && id_in_use "$target"; then
            msg_warn "--force: Container $target wird neu aufgesetzt (alte Daten weg)."
            pct stop "$target" 2>/dev/null || true
            sleep 2
            pct destroy "$target"
            msg_ok "Alter Container $target entfernt"
        fi
    fi
    local existing_id=""
    if [[ -n "$CT_ID" ]] && id_in_use "$CT_ID"; then
        existing_id="$CT_ID"
    fi
    if [[ "$FORCE_RECREATE" == true ]]; then
        :   # bereits neu aufgesetzt
    elif ct_exists "$CT_HOSTNAME"; then
        msg_error "Es gibt schon einen Container mit Hostname '$CT_HOSTNAME'."
        printf '    Update:  %s -- --update\n' "$ONE_LINER"
        printf '    Neu:     %s -- --force\n' "$ONE_LINER"
        die "Abgebrochen – nichts geändert."
    elif [[ -n "$existing_id" ]]; then
        msg_error "Container-ID $existing_id ist bereits belegt."
        die "Andere ID wählen (--id) oder --update für ein Update."
    fi

    # ── ID, Storage, Template ───────────────────────────────────────────────
    [[ -n "$CT_ID" ]] || CT_ID=$(find_free_id)
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "Konnte keine freie Container-ID ermitteln."
    msg_ok "Container-ID: $CT_ID"

    if [[ -z "$CT_STORAGE" ]]; then
        CT_STORAGE=$(best_storage rootdir)
        [[ -n "$CT_STORAGE" ]] || die "Kein aktiver Storage für Container-Disks gefunden (Datacenter → Storage)."
        msg_ok "Storage für die Disk: $CT_STORAGE (Thin-Pool bevorzugt)"
    else
        pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" ||
            die "Storage '$CT_STORAGE' kann keine Container-Disks aufnehmen (content rootdir)."
        msg_ok "Storage für die Disk: $CT_STORAGE (--storage)"
    fi
    if [[ -z "$CT_TEMPLATE_STORAGE" ]]; then
        CT_TEMPLATE_STORAGE=$(best_storage vztmpl)
        [[ -n "$CT_TEMPLATE_STORAGE" ]] ||
            die "Kein Storage für Container-Templates (content vztmpl) – z. B. local aktivieren (Datacenter → Storage → local → CT Templates)."
    fi
    msg_ok "Storage fürs Template: $CT_TEMPLATE_STORAGE"

    # ── Root-Passwort / SSH-Key ─────────────────────────────────────────────
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | cut -c1-16)
        msg_ok "Root-Passwort des Containers generiert (steht in der Zusammenfassung)"
    fi
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" =~ ^https?:// ]]; then
            SSH_KEY_FILE="$WORK_DIR/sshkey.pub"
            curl -fsSL --retry 3 --max-time 30 -o "$SSH_KEY_FILE" "$CT_SSHKEY" ||
                die "SSH-Key konnte nicht geladen werden: $CT_SSHKEY"
        else
            SSH_KEY_FILE="$CT_SSHKEY"
            [[ -r "$SSH_KEY_FILE" ]] || die "SSH-Key nicht lesbar: $SSH_KEY_FILE"
        fi
    fi

    # ── Zusammenfassung + Bestätigung ───────────────────────────────────────
    echo
    printf '  %sZusammenfassung%s\n' "$BOLD" "$NC"
    printf '    Container   %s (%s), Debian 13, unprivilegiert, nesting=1, onboot=1\n' "$CT_ID" "$CT_HOSTNAME"
    printf '    Ressourcen  %s vCPU, %s MB RAM, %s MB Swap, %s GB Disk auf %s\n' "$CT_CORES" "$CT_MEMORY" "$CT_SWAP" "$CT_ROOTFS" "$CT_STORAGE"
    printf '    Netzwerk    %s, %s\n' "$CT_BRIDGE" "$CT_IP"
    printf '    Rave        %s, Port %s, HTTPS: %s%s\n' "$RAVE_VERSION" "$UI_PORT" "$RAVE_HTTPS" "${RAVE_DOMAIN:+, Domain $RAVE_DOMAIN}"
    printf '    Extras      Tika: %s, OCR: %s, IMAPS: %s, Dashboard: %s\n' \
        "$([[ $RAVE_TIKA == 1 ]] && echo an || echo aus)" \
        "$([[ $RAVE_OCR == 1 ]] && echo "$RAVE_OCR_LANGS" || echo aus)" \
        "$([[ $RAVE_IMAPS == 1 ]] && echo an || echo aus)" \
        "$([[ $WITH_CONTROL == 1 ]] && echo "Port $CONTROL_PORT" || echo aus)"
    if [[ "$ASSUME_YES" != true ]]; then
        if have_tty; then
            local a
            read -r -p "  Anlegen? [Y/n] " a </dev/tty
            [[ "${a,,}" != n* ]] || die "Abgebrochen – nichts geändert."
        else
            msg_warn "Kein Terminal für die Rückfrage – wird angelegt (--yes überspringt die Frage immer)."
        fi
    fi
    echo

    # ── Template ────────────────────────────────────────────────────────────
    local arch template
    arch=$(host_arch)
    msg_info "Suche Debian-13-Template für $arch"
    pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Liste"
    template=$(pveam available --section system 2>/dev/null |
        awk -v a="$arch" '$2 ~ /^debian-13-standard_/ && $2 ~ ("_" a "\\.") {print $2}' |
        sort -V | tail -n1)
    if [[ -z "$template" ]]; then
        # Zweiter Versuch ohne Arch-Filter, aber mit explizitem Schutz gegen
        # das arm64-auf-x86-Problem: falsche Arch lässt `pct start` scheitern.
        template=$(pveam available --section system 2>/dev/null | awk '$2 ~ /^debian-13-standard_/ {print $2}' | sort -V | tail -n1)
        [[ -n "$template" ]] || die "Kein debian-13-standard-Template in 'pveam available'. Netzwerk/DNS des Hosts prüfen: pveam update"
        [[ "$template" == *"_${arch}."* ]] ||
            die "Nur ein Template für eine andere Architektur gefunden: $template (Host: $arch)"
    fi
    msg_ok "Template: $template"

    if ! pveam list "$CT_TEMPLATE_STORAGE" 2>/dev/null | grep -q "/$template"; then
        msg_info "Lade $template herunter (einmalig, ~120 MB)"
        run_log "pveam download" pveam download "$CT_TEMPLATE_STORAGE" "$template" ||
            die "Template-Download fehlgeschlagen. Platz auf '$CT_TEMPLATE_STORAGE' und Host-DNS prüfen."
    fi
    msg_ok "Template vorhanden"

    # ── Container anlegen ───────────────────────────────────────────────────
    local net0="name=eth0,bridge=$CT_BRIDGE,ip=$CT_IP"
    [[ "$CT_IP" != dhcp ]] && net0+=",gw=$CT_GATEWAY"
    local desc="Rave webmail (https://github.com/$UPSTREAM_OWNER/$UPSTREAM_REPO). Verwaltung: pct exec $CT_ID -- rave-admin status"
    local create_args=(
        create "$CT_ID" "$CT_TEMPLATE_STORAGE:vztmpl/$template"
        --hostname "$CT_HOSTNAME" --ostype debian --unprivileged 1
        --features nesting=1
        --cores "$CT_CORES" --memory "$CT_MEMORY" --swap "$CT_SWAP"
        --rootfs "$CT_STORAGE:$CT_ROOTFS"
        --net0 "$net0" --onboot 1 --tags rave
        --description "$desc"
        --password "$CT_PASSWORD"
    )
    [[ -n "$SSH_KEY_FILE" ]] && create_args+=(--ssh-public-keys "$SSH_KEY_FILE")
    msg_info "Lege Container $CT_ID an (Disk auf $CT_STORAGE)"
    run_log "pct create $CT_ID" pct "${create_args[@]}" ||
        die_chain "pct create ist fehlgeschlagen (Storage '$CT_STORAGE' voll/gesperrt?)."
    msg_ok "Container angelegt"

    # ── Start + Start-Verifikation (Arch/Grube) ─────────────────────────────
    msg_info "Starte Container $CT_ID"
    local start_out=""
    if ! start_out=$(pct start "$CT_ID" 2>&1); then
        [[ -n "$start_out" ]] && printf '%s\n' "$start_out" | sed 's/^/    /' >&2
        die "pct start ist fehlgeschlagen.\n  Häufigste Ursache: Template-Architektur ≠ Host ($arch). Template: $template\n  Prüfen: pct status $CT_ID; journalctl -u pveproxy -n 30"
    fi
    verify_ct_started
    msg_ok "Container läuft"

    # ── Netz im Container abwarten ──────────────────────────────────────────
    msg_info "Warte auf Netzwerk im Container"
    local i
    for i in $(seq 1 60); do
        ct_run true >/dev/null 2>&1 && pct exec "$CT_ID" -- getent hosts deb.debian.org >/dev/null 2>&1 && break
        [[ "$i" == 60 ]] && die "Container $CT_ID hat nach 60 s kein funktionierendes Netz/DNS.\n  Bridge: $CT_BRIDGE, IP: $CT_IP – DHCP-Range und Firewall prüfen.\n  Test: pct exec $CT_ID -- getent hosts deb.debian.org"
        sleep 1
    done
    msg_ok "Netzwerk steht (DNS ok)"

    # ── Helfer + Payload in den Container ───────────────────────────────────
    msg_info "Bereite Container vor (curl/ca-certificates)"
    run_log "apt-get update" pct exec "$CT_ID" -- bash -c 'export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8; apt-get update -qq'
    run_log "apt-get install curl" pct exec "$CT_ID" -- bash -c 'export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8; apt-get install -y -qq --no-install-recommends curl ca-certificates'
    msg_ok "Container vorbereitet"

    push_payload
    install_rave_in_ct
    if [[ "$WITH_CONTROL" == 1 ]]; then
        install_control_in_ct
    fi
    verify_installation

    # ── Admin anlegen ───────────────────────────────────────────────────────
    local admin_note=""
    local admin_user="$RAVE_ADMIN_USER"
    if [[ -z "$admin_user" ]]; then
        admin_user="admin@rave.local"
    fi
    [[ -n "$RAVE_ADMIN_PASSWORD" ]] || RAVE_ADMIN_PASSWORD=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | cut -c1-14)
    msg_info "Lege Administrator $admin_user an"
    # Passwort geht über stdin in den Container (nicht auf eine Kommandozeile,
    # die in `ps` oder im Log landet).
    local pf="$WORK_DIR/admin-pass"
    ( umask 077; printf '%s\n' "$RAVE_ADMIN_PASSWORD" >"$pf" )
    if pct exec "$CT_ID" -- install -d -m 0700 /root/rave-payload &&
        pct push "$CT_ID" "$pf" /root/rave-payload/admin-pass --perms 0600 &&
        run_log "rave-admin adduser" pct exec "$CT_ID" -- bash -c \
            '/usr/sbin/rave-admin adduser --password-stdin --no-restart "$1" < /root/rave-payload/admin-pass; rc=$?; rm -f /root/rave-payload/admin-pass; exit $rc' \
            _ "$admin_user"; then
        pct exec "$CT_ID" -- /usr/sbin/rave-admin admin "$admin_user" on >/dev/null 2>&1 || true
        admin_note="$admin_user / Passwort: $RAVE_ADMIN_PASSWORD"
        msg_ok "Administrator: $admin_user (Passwort wird einmal ausgegeben)"
    else
        # Kein harter Fehler: Rave erlaubt Benutzer auch in der Web-Oberfläche.
        msg_warn "Administrator konnte nicht angelegt werden – in der Web-UI unter Settings → Administration anlegen."
        tail -n 10 "$LOG_FILE" | sed 's/^/    /' >&2
    fi

    local ip
    ip=$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null |
        awk '{for (i = 1; i <= NF; i++) if ($i == "inet") {print $(i + 1); exit}}' | cut -d/ -f1)
    [[ -n "$ip" ]] || ip="<CT-IP>"

    print_summary "$ip" "$admin_note"
    printf '  Root-Passwort des Containers: %s\n\n' "$CT_PASSWORD"
    _log "=== fertig ==="
}

# Startet der Container nicht wirklich (falsche Architektur, kaputtes
# Template), bleibt `pct status` manchmal kurz "running" – deshalb prüfen wir
# zusätzlich, dass `pct exec` antwortet.
verify_ct_started() {
    local i state
    for i in $(seq 1 30); do
        state=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')
        if [[ "$state" == running ]] && pct exec "$CT_ID" -- true >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    printf '\n%s── pct status %s ──%s\n' "$DIM" "$CT_ID" "$NC" >&2
    pct status "$CT_ID" 2>&1 | sed 's/^/    /' >&2 || true
    printf '%s── pct exec %s -- true ──%s\n' "$DIM" "$CT_ID" "$NC" >&2
    pct exec "$CT_ID" -- true 2>&1 | sed 's/^/    /' >&2 || true
    printf '%s── Host: letzte LXC-Meldungen ──%s\n' "$DIM" "$NC" >&2
    journalctl -n 20 --no-pager -u pveproxy -u pvedaemon 2>/dev/null | sed 's/^/    /' >&2 || true
    die "Container $CT_ID läuft nicht (Architektur-Falle: Template $(host_arch)/Host?).\n  Neuer Versuch: $ONE_LINER -- --force"
}

# ── Payload (Raves Installer) in den Container ─────────────────────────────
push_payload() {
    msg_info "Übertrage Rave-Payload in den Container (gepinnt auf $PAYLOAD_TAG)"
    pct exec "$CT_ID" -- install -d -m 0700 /root/rave-payload
    # NUR diese zwei Dateien liegen bei Upstream. Die Prüfsummen-Datei ist
    # UNSERE (deploy/payload/SHA256SUMS) – upstream gibt es sie nicht, ein
    # Mitladen endet in HTTP 404 (live passiert am 2026-12-07).
    local f
    for f in install.sh rave-admin; do
        # Aus dem Release-Tag, NICHT aus main: 0.x-Upstream kann sich ändern,
        # und ein laufender Einzeiler soll reproduzierbar installieren.
        run_log "curl $f" pct exec "$CT_ID" -- bash -c \
            "curl -fsSL --retry 3 --max-time 120 -o /root/rave-payload/$f https://raw.githubusercontent.com/$UPSTREAM_OWNER/$UPSTREAM_REPO/$PAYLOAD_TAG/deploy/lxc/$f" ||
            die_chain "Konnte $f nicht vom Upstream-Tag $PAYLOAD_TAG laden.\n  Prüfen: curl -I https://raw.githubusercontent.com/$UPSTREAM_OWNER/$UPSTREAM_REPO/$PAYLOAD_TAG/deploy/lxc/$f\n  Gibt es den Tag? https://github.com/$UPSTREAM_OWNER/$UPSTREAM_REPO/tags"
    done
    # Checksummen aus dem Checkout (main) – die Dateien selbst kommen vom Tag.
    local manifest
    manifest="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")/../deploy/payload" 2>/dev/null && pwd || true)/SHA256SUMS"
    if [[ -f "$manifest" ]]; then
        run_log "pct push SHA256SUMS" pct push "$CT_ID" "$manifest" /root/rave-payload/SHA256SUMS --perms 0700
    else
        run_log "curl SHA256SUMS" pct exec "$CT_ID" -- bash -c \
            "curl -fsSL --retry 3 --max-time 60 -o /root/rave-payload/SHA256SUMS https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_REF/deploy/payload/SHA256SUMS" ||
            die_chain "Die Prüfsummen-Datei fehlt unter\n  https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_REF/deploy/payload/SHA256SUMS\n  Ohne sie wird nichts installiert (der Payload würde ungeprüft laufen)."
    fi
    run_log "Payload-Checksummen prüfen" pct exec "$CT_ID" -- bash -c \
        'cd /root/rave-payload && sha256sum -c SHA256SUMS'
    msg_ok "Payload übertragen und per SHA-256 geprüft"
}

install_rave_in_ct() {
    msg_info "Installiere Rave (Debian-Pakete, Dovecot, Tika, Release-Tarball) – das dauert einige Minuten"
    # Die Antworten gehen als root-only Datei in den Container und werden dort
    # sofort gelöscht.
    local envfile="$WORK_DIR/rave-install.env"
    if ! ( umask 077; : >"$envfile" ); then :; fi
    {
        printf 'RAVE_DOMAIN=%q\n' "$RAVE_DOMAIN"
        printf 'RAVE_HTTPS=%q\n' "$RAVE_HTTPS"
        printf 'RAVE_VERSION=%q\n' "$RAVE_VERSION"
        printf 'RAVE_PORT=%q\n' "$UI_PORT"
        printf 'RAVE_OCR=%q\n' "$RAVE_OCR"
        printf 'RAVE_OCR_LANGS=%q\n' "$RAVE_OCR_LANGS"
        printf 'RAVE_IMAPS=%q\n' "$RAVE_IMAPS"
        printf 'RAVE_TIKA=%q\n' "$RAVE_TIKA"
        printf 'RAVE_ADMIN_REQUIRE_2FA=%q\n' "$RAVE_ADMIN_REQUIRE_2FA"
        printf 'RAVE_NONINTERACTIVE=1\n'
    } >"$envfile"
    chmod 0600 "$envfile"
    run_log "pct push install.env" pct push "$CT_ID" "$envfile" /root/rave-payload/install.env --perms 0600

    if ! run_log "Raves Installer" pct exec "$CT_ID" -- bash -c \
        'export LC_ALL=C.UTF-8; set -a; . /root/rave-payload/install.env; set +a; rm -f /root/rave-payload/install.env; bash /root/rave-payload/install.sh'; then
        msg_error "Raves Installer ist fehlgeschlagen – vollständige Ausgabe:"
        # Die letzten 80 Zeilen sind die eigentliche Fehlerkette des Payloads.
        tail -n 80 "$LOG_FILE" | sed 's/^/    /' >&2
        die_chain "Installation im Container abgebrochen (Container $CT_ID bleibt zur Analyse erhalten: pct enter $CT_ID)"
    fi
    # `pct exec` hat kein /usr/local im PATH; Raves rave-admin liegt dort.
    pct exec "$CT_ID" -- ln -sf /usr/local/sbin/rave-admin /usr/sbin/rave-admin 2>/dev/null || true
    msg_ok "Rave installiert"
}

update_helpers_in_ct() {
    push_payload
    pct exec "$CT_ID" -- ln -sf /usr/local/sbin/rave-admin /usr/sbin/rave-admin 2>/dev/null || true
}

# ── Rave Control (Dashboard) ───────────────────────────────────────────────
install_control_in_ct() {
    msg_info "Installiere Rave Control (Dashboard) auf Port $CONTROL_PORT"
    # Aus dem Checkout: dist + server.py + Unit liegen lokal. Einzeiler: aus
    # dem Repo laden (dist ist dort committed, kein Node im Container).
    local src="" checkout=0
    src=$(cd "$(dirname "${BASH_SOURCE[0]:-.}")/.." 2>/dev/null && pwd || true)
    [[ -n "$src" && -d "$src/control/dist" && -f "$src/deploy/rave-control/server.py" ]] && checkout=1
    local raw_base="https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/$REPO_REF"
    local ctl="$WORK_DIR/control-dist.tar.gz"
    local efile="$WORK_DIR/control.env"

    # Kontrollbenutzer ohne Login-Shell – der Dienst läuft nicht als root.
    run_log "ravecontrol-User" pct exec "$CT_ID" -- bash -c \
        'getent passwd ravecontrol >/dev/null || useradd --system --home-dir /opt/rave-control --shell /usr/sbin/nologin --user-group ravecontrol'
    # sudo fehlt im nackten Debian-13-Template; das Dashboard braucht es für
    # die eng gefasste Regel (systemctl/rave-admin als root).
    run_log "sudo installieren" pct exec "$CT_ID" -- bash -c \
        'export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8; command -v sudo >/dev/null || apt-get install -y -qq --no-install-recommends sudo'

    run_log "Control-Verzeichnisse" pct exec "$CT_ID" -- install -d -m 0755 -o ravecontrol -g ravecontrol /opt/rave-control
    run_log "Control-Conf" pct exec "$CT_ID" -- install -d -m 0750 -o root -g ravecontrol /etc/rave-control

    # Token: bei Update behalten, sonst neu erzeugen (32 Hex-Zeichen).
    local token
    token=$(pct exec "$CT_ID" -- bash -c 'cat /etc/rave-control/token 2>/dev/null' || true)
    if [[ ! "$token" =~ ^[a-f0-9]{32}$ ]]; then
        token=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
        local tf="$WORK_DIR/control-token"
        printf '%s\n' "$token" >"$tf"
        chmod 0600 "$tf"
        run_log "Token ablegen" pct push "$CT_ID" "$tf" /etc/rave-control/token --perms 0640
        pct exec "$CT_ID" -- chown root:ravecontrol /etc/rave-control/token
    fi
    CONTROL_TOKEN="$token"

    # Dashboard-Dateien: gebautes dist (committed) in den Container.
    if ((checkout)); then
        tar -C "$src/control/dist" -czf "$ctl" .
        run_log "pct push control-dist" pct push "$CT_ID" "$ctl" /tmp/rave-control-dist.tar.gz --perms 0600
    else
        run_log "Control-dist laden" pct exec "$CT_ID" -- bash -c \
            "curl -fsSL --retry 3 --max-time 120 -o /tmp/rave-control-dist.tar.gz $raw_base/control/dist.tar.gz"
    fi
    run_log "Control-dist entpacken" pct exec "$CT_ID" -- bash -c \
        'set -e; rm -rf /opt/rave-control/web; install -d -m 0755 /opt/rave-control/web; tar -xzf /tmp/rave-control-dist.tar.gz -C /opt/rave-control/web; rm -f /tmp/rave-control-dist.tar.gz; chown -R ravecontrol:ravecontrol /opt/rave-control/web'

    # Server (nur Python-Stdlib) + systemd-Unit
    if ((checkout)); then
        run_log "pct push server.py" pct push "$CT_ID" "$src/deploy/rave-control/server.py" /opt/rave-control/server.py --perms 0644
        run_log "pct push unit" pct push "$CT_ID" "$src/deploy/units/rave-control.service" /etc/systemd/system/rave-control.service --perms 0644
    else
        run_log "Control-Server laden" pct exec "$CT_ID" -- bash -c \
            "set -e; curl -fsSL --retry 3 -o /opt/rave-control/server.py $raw_base/deploy/rave-control/server.py; curl -fsSL --retry 3 -o /etc/systemd/system/rave-control.service $raw_base/deploy/units/rave-control.service"
    fi

    cat >"$efile" <<EOF
RAVE_CONTROL_PORT=$CONTROL_PORT
RAVE_PORT=$UI_PORT
RAVE_CONTROL_TOKEN_FILE=/etc/rave-control/token
RAVE_VERSION=$RAVE_VERSION
RAVE_TIKA=$RAVE_TIKA
RAVE_PUBLIC_DOMAIN=$RAVE_DOMAIN
RAVE_HTTPS_MODE=$RAVE_HTTPS
EOF
    chmod 0600 "$efile"
    run_log "Control-env" pct push "$CT_ID" "$efile" /etc/rave-control/control.env --perms 0640
    pct exec "$CT_ID" -- chown root:ravecontrol /etc/rave-control/control.env

    # Sudo-Regel: genau die Befehle, die das Dashboard auslösen darf.
    local sfile="$WORK_DIR/rave-control.sudoers"
    if ((checkout)); then
        cp "$src/deploy/sudoers/rave-control" "$sfile"
    else
        curl -fsSL --retry 3 -o "$sfile" "$raw_base/deploy/sudoers/rave-control" ||
            die_chain "Die sudo-Regel fehlt unter\n  $raw_base/deploy/sudoers/rave-control\n  Ohne sie könnte das Dashboard nichts steuern."
    fi
    [[ -s "$sfile" ]] || die_chain "Die geladene sudo-Regel ist leer ($sfile)."
    run_log "pct push sudoers" pct push "$CT_ID" "$sfile" /etc/sudoers.d/rave-control --perms 0440
    if ! run_log "visudo -c" pct exec "$CT_ID" -- visudo -c; then
        pct exec "$CT_ID" -- rm -f /etc/sudoers.d/rave-control || true
        die "Die sudo-Regel ist ungültig (visudo -c) – sie wurde entfernt, Rave selbst läuft weiter."
    fi

    run_log "Control starten" pct exec "$CT_ID" -- bash -c \
        'systemctl daemon-reload; systemctl enable -q rave-control; systemctl restart rave-control'

    local i
    for i in $(seq 1 30); do
        pct exec "$CT_ID" -- curl -fsS "http://127.0.0.1:$CONTROL_PORT/api/health" >/dev/null 2>&1 && break
        if [[ "$i" == 30 ]]; then
            pct exec "$CT_ID" -- journalctl -u rave-control -n 30 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
            die_chain "rave-control antwortet nicht auf Port $CONTROL_PORT (journalctl -u rave-control)"
        fi
        sleep 1
    done
    msg_ok "Rave Control läuft ($CONTROL_PORT, Token in der Zusammenfassung)"
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    msg_info "Verifiziere Installation"
    local failed=0 unit
    for unit in rave dovecot; do
        if pct exec "$CT_ID" -- systemctl is-active --quiet "$unit" 2>/dev/null; then
            msg_ok "$unit läuft"
        else
            msg_error "$unit läuft NICHT"
            pct exec "$CT_ID" -- journalctl -u "$unit" -n 20 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
            failed=1
        fi
    done
    [[ "$RAVE_TIKA" == 1 ]] && {
        if pct exec "$CT_ID" -- systemctl is-active --quiet tika 2>/dev/null; then
            msg_ok "tika läuft"
        else
            msg_warn "tika läuft nicht – Anhangstexte werden nicht durchsucht (journalctl -u tika)"
        fi
    }
    local health=""
    local i
    for i in $(seq 1 60); do
        health=$(pct exec "$CT_ID" -- curl -fsS --max-time 5 "http://127.0.0.1:$UI_PORT/api/health" 2>/dev/null || true)
        [[ "$health" == *'"status":"ok"'* ]] && break
        sleep 1
    done
    if [[ "$health" == *'"status":"ok"'* ]]; then
        msg_ok "Rave antwortet: $health"
    else
        msg_error "Rave antwortet nicht auf http://127.0.0.1:$UI_PORT/api/health"
        pct exec "$CT_ID" -- journalctl -u rave -n 30 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
        failed=1
    fi
    # Web-UI (nicht nur die API): die statische App muss 200 liefern.
    if pct exec "$CT_ID" -- curl -fsS --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$UI_PORT/" 2>/dev/null | grep -qx 200; then
        msg_ok "Web-UI liefert HTTP 200"
    else
        msg_error "Web-UI antwortet nicht mit HTTP 200"
        failed=1
    fi
    if [[ "$WITH_CONTROL" == 1 ]]; then
        if pct exec "$CT_ID" -- curl -fsS --max-time 5 "http://127.0.0.1:$CONTROL_PORT/api/health" >/dev/null 2>&1; then
            msg_ok "Rave Control antwortet"
        else
            msg_error "Rave Control antwortet nicht"
            failed=1
        fi
    fi
    ((failed == 0)) || die "Verifikation fehlgeschlagen – siehe Diagnose oben und $LOG_FILE"
    msg_ok "Alle Dienste laufen, Web-UI erreichbar"
}

main "$@"
