#!/usr/bin/env bash
# =============================================================================
#  🧪 RaveMailServer – Mock-Harness
#  Testet install/rave.sh gegen eine gemockte Proxmox-Umgebung:
#   - `unshare -rm` + `setpriv` mappt den Harness-User auf root (EUID-Prüfung)
#   - pct/pvesh/pvesm/pveam/pveversion/curl sind Mocks (Fakebin)
#   - die Installer-Logik, Argumentprüfung, Storage-Wahl, Fehlerkette und
#     Idempotenz laufen ECHT
#  Usage: bash harness/run.sh [-v]     (Exit 0 = alle Cases grün)
#  Einzelner Case: HARNESS_CASE=7 bash harness/run.sh
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/rave.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer fehlt: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }
command -v setpriv >/dev/null 2>&1 || { echo "✘ setpriv fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/rave-harness.XXXXXX)
HS="$MK/state"
HOSTBIN="$MK/bin-host"
MOCKROOT="$MK/mockroot"
CASES="$MK/cases"
mkdir -p "$HS/templates" "$HOSTBIN" "$MOCKROOT" "$CASES"
[[ "${HARNESS_KEEP:-0}" == "1" ]] && echo "(behalten: $MK)" || trap 'rm -rf "$MK"' EXIT

PASSED=0; FAILED=0; N=0; CUR_NAME=""; CUR_DIR=""; SKIP_CASE=0

pass() { PASSED=$((PASSED + 1)); printf '  ✔ %s – %s\n' "$CUR_NAME" "$1"; }
fail() { FAILED=$((FAILED + 1)); printf '  ✘ %s – %s\n' "$CUR_NAME" "$1"; [[ -n "${2:-}" ]] && printf '      ↳ %s\n' "$2"; }
t() {
    N=$((N + 1)); CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.$(printf %02d "$N").XXXXXX")
    # HARNESS_CASE filtert nur die AUSGABEN, nicht die Ausführung – sonst
    # fehlt folgenden Cases der Zustand.
    if [[ -n "${HARNESS_CASE:-}" && "${HARNESS_CASE}" != "0" && "${HARNESS_CASE}" != "$N" ]]; then
        SKIP_CASE=1; :
    else
        SKIP_CASE=0
    fi
}
skip() { [[ "$SKIP_CASE" == 1 ]]; }

assert_exit() { skip && return 0; [[ "$2" == "$1" ]] && pass "exit=$2" || fail "exit=$2, erwartet $1"; }
assert_out() { skip && return 0; grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null && pass "Ausgabe: $1" || fail "Ausgabe fehlt: $1"; }
assert_no_out() { skip && return 0; grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null && fail "Ausgabe enthält (sollte nicht): $1" || pass "Ausgabe ohne: $1"; }
assert_calls() { skip && return 0; local n; n=$(grep -cF -- "$2" "$HS/calls.log" 2>/dev/null || true); [[ "$n" -ge "$1" ]] && pass "Calls ≥$1: $2 ($n)" || fail "Calls <$1: $2 ($n)"; }
assert_no_calls() { skip && return 0; local n; n=$(grep -cF -- "$1" "$HS/calls.log" 2>/dev/null || true); [[ "$n" -eq 0 ]] && pass "keine Calls: $1" || fail "unerwartete Calls: $1 ($n)"; }
assert_file() { skip && return 0; [[ -f "$1" ]] && pass "Datei: ${1#$MOCKROOT}" || fail "Datei fehlt: ${1#$MOCKROOT}"; }

# setup [state-mutationen…]: Zustand nur zurücksetzen, wenn dieser Case läuft.
# (Vorher mutierten übersprungene Cases den State der späteren – das machte
# HARNESS_CASE-Einzelläufe unbrauchbar.)
setup() {
    skip && return 0
    reset_state
    "$@"
}
state_touch() { skip && return 0; touch "$@"; }
state_rm() { skip && return 0; rm -f "$@"; }

reset_state() {
    : >"$HS/ct_list"; : >"$HS/calls.log"
    rm -f "$HS"/ct_*.status "$HS"/ct_*.create "$HS"/ct_*.hostname
    # Alle Hebel-Dateien weg – sonst vergiftet ein Case die folgenden
    # (genau das war der Fehler, der hier lange gesucht wurde).
    rm -f "$HS"/create_fail "$HS"/create_spawn_fail "$HS"/push_fail "$HS"/payload_fail \
          "$HS"/health_down "$HS"/any_health_down "$HS"/control_health_down \
          "$HS"/checksum_fail "$HS"/download_fail "$HS"/only_arm64 "$HS"/no_thin \
          "$HS"/exec_count "$HS"/fail_exec_at "$HS"/no_pve
    rm -f "$HS"/down_* 
    rm -rf "${MOCKROOT:?}"/*; mkdir -p "$MOCKROOT"
    # Standard-Storages: Host-Root als dir (klein) und ein großer Thin-Pool.
    cat >"$HS/storages" <<'EOF'
local dir active 104857600 104857600 20971520
local-lvm lvmthin active 164626432 1048576 163577856
local-templates dir active 104857600 1048576 103809024
EOF
    echo 215 >"$HS/nextid"

    # ── "GitHub" nachbilden: nur diese Dateien existieren dort ──────────────
    # Wichtig: Upstream (henrikekblad/rave) hat deploy/lxc/SHA256SUMS NICHT.
    # Genau daran ist der Live-Lauf am 2026-12-07 gescheitert; der Mock muss
    # unbekannte Pfade deshalb mit 404 beantworten (mock-pct, curl-Zweig).
    rm -rf "$HS/remote"; mkdir -p "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/payload" \
        "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/rave-control" \
        "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/units" \
        "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/sudoers" \
        "$HS/remote/HatchetMan111/RaveMailServer/main/control" \
        "$HS/remote/henrikekblad/rave/v0.7.0/deploy/lxc"
    cp "$ROOT/deploy/payload/SHA256SUMS" "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/payload/"
    cp "$ROOT/deploy/rave-control/server.py" "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/rave-control/"
    cp "$ROOT/deploy/units/rave-control.service" "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/units/"
    cp "$ROOT/deploy/sudoers/rave-control" "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/sudoers/"
    cp "$ROOT/control/dist.tar.gz" "$HS/remote/HatchetMan111/RaveMailServer/main/control/"
    # Upstream-Payload: nur install.sh und rave-admin (kein SHA256SUMS!)
    cp "$ROOT/harness/fixtures/upstream-install.sh" "$HS/remote/henrikekblad/rave/v0.7.0/deploy/lxc/install.sh"
    cp "$ROOT/harness/fixtures/upstream-rave-admin" "$HS/remote/henrikekblad/rave/v0.7.0/deploy/lxc/rave-admin"
    : >"$HS/templates/debian-13-standard_13.1-2_amd64.tar.zst"
}

# ── Mocks ←──────────────────────────────────────────────────────────────────
realbin() { env -i /bin/sh -c "command -v $1"; }
link_real() { local d=$1; shift; local b; for b in "$@"; do ln -sf "$(realbin "$b")" "$d/$b"; done; }

cp "$HERE/mock-pct" "$HERE/mock-pvesh" "$HERE/mock-pvesm" "$HERE/mock-pveam" "$HOSTBIN/"
chmod +x "$HOSTBIN"/mock-*
for m in pct pvesh pvesm pveam; do ln -sf "$HOSTBIN/mock-$m" "$HOSTBIN/$m"; done

link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq date ls touch stat tar sleep wc ln base64 \
    sha256sum find xargs timeout gzip diff

cat >"$HOSTBIN/pveversion" <<'EOF'
#!/usr/bin/env bash
echo "pve-manager/8.2.4/ab7c7b1b3e3f4b2b (running kernel: 6.8.12-2-pve)"
EOF
cat >"$HOSTBIN/curl" <<'EOF'
#!/usr/bin/env bash
# Host-curl: Release-Tag, SSH-Key UND Dateien, die der Installer direkt auf
# dem Host lädt (sudo-Regel). Aufgelöst gegen $HARNESS_STATE/remote – nur was
# dort liegt, existiert "auf GitHub"; alles andere ist ein 404 wie echt.
out=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        http*|*/main/*|*raw.githubusercontent*) url="$1"; shift ;;
        *) shift ;;
    esac
done
case "$url" in
    *api.github.com*releases/latest*)
        [[ -f "$HARNESS_STATE/no_release" ]] && exit 22
        echo '{"tag_name": "v0.7.0"}'; exit 0 ;;
    *sshkey*) echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTKEY harness@test"; exit 0 ;;
    https://raw.githubusercontent.com/*)
        rel=${url#https://raw.githubusercontent.com/}
        if [ -f "$HARNESS_STATE/remote/$rel" ]; then
            if [ -n "$out" ]; then cp "$HARNESS_STATE/remote/$rel" "$out"
            else cat "$HARNESS_STATE/remote/$rel"; fi
            echo "host-curl: 200 $rel" >>"$HARNESS_STATE/calls.log"
            exit 0
        fi
        echo "host-curl: 404 $rel" >>"$HARNESS_STATE/calls.log"
        echo "curl: (22) The requested URL returned error: 404" >&2
        exit 22 ;;
esac
exit 0
EOF
# journalctl auf dem Host: nur für die Diagnose im Fehlerfall.
cat >"$HOSTBIN/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "pveproxy[1000]: mock journal line"
EOF
chmod +x "$HOSTBIN/pveversion" "$HOSTBIN/curl" "$HOSTBIN/journalctl"

cat >"$MK/runner.sh" <<'EOF'
#!/usr/bin/env bash
# env -i-Start; EUID muss 0 sein (der Installer prüft das).
set -u
# PATH aus dem Aufrufer übernehmen, sonst den normalen Mock-PATH.
[[ -n "${RUNNER_PATH:-}" ]] && export PATH="$RUNNER_PATH" || export PATH="$HOSTBIN"
if [[ "$EUID" != "0" ]]; then
    exec /usr/bin/unshare -rm /usr/bin/setpriv --reuid 0 --regid 0 --keep-groups \
        "$HOSTBIN/bash" "$0" "$@"
fi
exec "$HOSTBIN/bash" "$SCRIPT" "$@"
EOF
chmod +x "$MK/runner.sh"

cat >"$MK/runner-remote.sh" <<'EOF'
#!/usr/bin/env bash
# Wie runner.sh, aber mit einer Script-Kopie in $ONELINER_DIR (ohne ../deploy).
set -u
[[ -n "${RUNNER_PATH:-}" ]] && export PATH="$RUNNER_PATH" || export PATH="$HOSTBIN"
if [[ "$EUID" != "0" ]]; then
    exec /usr/bin/unshare -rm /usr/bin/setpriv --reuid 0 --regid 0 --keep-groups \
        "$HOSTBIN/bash" "$0" "$@"
fi
exec "$HOSTBIN/bash" "$ONELINER_DIR/rave.sh" "$@"
EOF
chmod +x "$MK/runner-remote.sh"

# Denselben Script-Text an einen Ort ohne Repo-Nachbarschaft kopieren.
mkdir -p "$MK/oneliner"
cp "$SCRIPT" "$MK/oneliner/rave.sh"

# run_case [KEY=VAL…] -- args…   ; setzt LAST_RC, Ausgabe in $CUR_DIR/out.log
LAST_RC=0
run_case() {
    skip && { LAST_RC=0; return 0; }
    local out="$CUR_DIR/out.log" rc=0
    env -i HARNESS_STATE="$HS" MKROOT="$MOCKROOT" CT_IP=10.0.0.77 HOSTBIN="$HOSTBIN" SCRIPT="$SCRIPT" \
        ONELINER_DIR="$MK/oneliner" \
        PATH="$HOSTBIN" HOME="$MOCKROOT" TERM=dumb \
        "$@" >"$out" 2>&1 || rc=$?
    LAST_RC=$rc
}

# ══════════════════════════ Cases ═══════════════════════════════════════════
echo "🧪 RaveMailServer Harness ($(basename "$SCRIPT"))"

t "Hilfe"
reset_state
run_case timeout 30 "$MK/runner.sh" --help
assert_exit 0 "$LAST_RC"
assert_out "--domain NAME"
assert_out "--control-port"

t "Unbekannte Option"
reset_state
run_case timeout 30 "$MK/runner.sh" --gibtsnicht
assert_exit 1 "$LAST_RC"
assert_out "Unbekannte Option: --gibtsnicht"

t "Ungültige Werte"
reset_state
run_case timeout 30 "$MK/runner.sh" --port 70000
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Port"
reset_state
run_case timeout 30 "$MK/runner.sh" --port 3001 --control-port 3001
assert_exit 1 "$LAST_RC"; assert_out "dürfen nicht identisch sein"
reset_state
run_case timeout 30 "$MK/runner.sh" --rootfs 4
assert_exit 1 "$LAST_RC"; assert_out "mindestens 8 GB"
reset_state
run_case timeout 30 "$MK/runner.sh" --memory 512
assert_exit 1 "$LAST_RC"; assert_out "mindestens 1024 MB"
reset_state
run_case timeout 30 "$MK/runner.sh" --hostname "kaputt name"
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Hostname"
reset_state
run_case timeout 30 "$MK/runner.sh" --id 42
assert_exit 1 "$LAST_RC"; assert_out "Ungültige CT-ID"
reset_state
run_case timeout 30 "$MK/runner.sh" --https proxy
assert_exit 1 "$LAST_RC"; assert_out "braucht --domain"
reset_state
run_case timeout 30 "$MK/runner.sh" --https wat
assert_exit 1 "$LAST_RC"; assert_out "muss none, proxy oder caddy sein"
reset_state
run_case timeout 30 "$MK/runner.sh" --version "0.7;rm -rf /"
assert_exit 1 "$LAST_RC"; assert_out "Ungültige Version"
reset_state
run_case timeout 30 "$MK/runner.sh" --admin-user "keine-mail"
assert_exit 1 "$LAST_RC"; assert_out "E-Mail-Adresse erwartet"
reset_state
run_case timeout 30 "$MK/runner.sh" --ip 10.0.0.5/24
assert_exit 1 "$LAST_RC"; assert_out "braucht --gateway"

t "Kein Proxmox-Host"
reset_state
mkdir -p "$MK/nopve"
for f in "$HOSTBIN"/*; do
    [[ "$(basename "$f")" == "pveversion" ]] && continue
    ln -sfn "$f" "$MK/nopve/$(basename "$f")"
done
run_case timeout 30 env RUNNER_PATH="$MK/nopve" "$MK/runner.sh"
assert_exit 1 "$LAST_RC"
assert_out "kein Proxmox-VE-Host"

t "Standard-Installation"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes
assert_exit 0 "$LAST_RC"
assert_out "Rave ist installiert"          # Zusammenfassung
assert_out "Administrator"
# Thin-Pool gewinnt gegen die größere dir-Storage? local-lvm ist der Thin-Pool.
assert_calls 1 "pct create 215"
assert_calls 1 "--rootfs local-lvm:16"
assert_calls 1 "--onboot 1"
assert_calls 1 "nesting=1"
assert_calls 1 "unprivileged 1"
assert_calls 1 "debian-13-standard_13.1-2_amd64"
assert_calls 1 "sha256sum -c SHA256SUMS"
assert_calls 1 "rave-payload/install.sh"
assert_calls 1 "sha256sum -c SHA256SUMS"

t "Automatische Storage-Wahl: Thin-Pool vor dir"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 220
assert_exit 0 "$LAST_RC"
assert_calls 1 "--rootfs local-lvm:16"

t "Ohne Thin-Pool fällt es auf dir zurück"
reset_state
touch "$HS/no_thin"
run_case timeout 90 "$MK/runner.sh" --yes --id 221
assert_exit 0 "$LAST_RC"
assert_calls 1 "--rootfs local:16"

t "Optionen: Ports, Domain, OCR, IMAPS, Admin"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 222 --port 8080 --control-port 8081 \
    --domain mail.example.com --https proxy --ocr --ocr-langs deu+eng --imaps \
    --admin-user anna@example.com
assert_exit 0 "$LAST_RC"
assert_out "anna@example.com"
# Die Antworten stehen in der gepushten install.env im Container.
assert_fcontains "$MOCKROOT/root/rave-payload/install.env" "RAVE_DOMAIN=mail.example.com"
assert_fcontains "$MOCKROOT/root/rave-payload/install.env" "RAVE_OCR=1"
assert_fcontains "$MOCKROOT/root/rave-payload/install.env" "RAVE_HTTPS=proxy"

t "Idempotenz: zweiter Lauf ohne --force bricht ab"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 223
assert_exit 0 "$LAST_RC"
run_case timeout 90 "$MK/runner.sh" --yes --id 223
assert_exit 1 "$LAST_RC"
assert_out "Es gibt schon einen Container mit Hostname 'rave'"
assert_out -- "--update"

t "--force setzt neu auf"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 224
assert_exit 0 "$LAST_RC"
run_case timeout 90 "$MK/runner.sh" --yes --id 224 --force
assert_exit 0 "$LAST_RC"
assert_calls 1 "pct destroy 224"
assert_calls 2 "pct create 224"

t "Bestehende ID wird nicht überschrieben"
reset_state
echo "215 running fremd" >>"$HS/ct_list"; echo running >"$HS/ct_215.status"; echo fremd >"$HS/ct_215.hostname"
run_case timeout 30 "$MK/runner.sh" --yes --id 215
assert_exit 1 "$LAST_RC"
assert_out "ist bereits belegt"

t "Arch-Falle: Container startet nicht"
reset_state
touch "$HS/create_spawn_fail"
run_case timeout 90 "$MK/runner.sh" --yes --id 225
assert_exit 1 "$LAST_RC"
assert_out "Architektur"

t "Nur arm64-Template vorhanden"
reset_state
touch "$HS/only_arm64"; rm -f "$HS/templates/debian-13-standard_13.1-2_amd64.tar.zst"
run_case timeout 60 "$MK/runner.sh" --yes --id 226
assert_exit 1 "$LAST_RC"
assert_out "andere Architektur"

t "pct create schlägt fehl"
reset_state
touch "$HS/create_fail"
run_case timeout 60 "$MK/runner.sh" --yes --id 227
assert_exit 1 "$LAST_RC"
assert_out "pct create ist fehlgeschlagen"
assert_out "─ Letzte Logzeilen"

t "Payload-Installation scheitert: volle Fehlerkette"
reset_state
touch "$HS/payload_fail"
run_case timeout 90 "$MK/runner.sh" --yes --id 228
assert_exit 1 "$LAST_RC"
assert_out "Raves Installer ist fehlgeschlagen"
assert_out "no such package(s)"
assert_out "Container 228: Diagnose"
assert_out "pct enter 228"        # Container bleibt erhalten

t "Checksumme falsch: Installation stoppt"
reset_state
touch "$HS/checksum_fail"
run_case timeout 90 "$MK/runner.sh" --yes --id 229
assert_exit 1 "$LAST_RC"
assert_out "FEHLSCHLAG"
# Raves Installer darf nicht gestartet worden sein (der Aufruf selbst steht
# im Log, aber es gab keine Ausführung: kein "Rave is installed.").
assert_no_out "Rave 0.7.0 answers"

t "Einzeiler-Betrieb (ohne Repo-Nachbarschaft): alles per curl"
reset_state
run_case timeout 120 "$MK/runner-remote.sh" --yes --id 236
assert_exit 0 "$LAST_RC"
assert_out "Payload übertragen und per SHA-256 geprüft"
assert_out "Rave Control läuft"
assert_calls 1 "deploy/rave-control/server.py"
assert_calls 1 "control/dist.tar.gz"
assert_calls 1 "deploy/sudoers/rave-control"

t "Prüfsummen-Datei fehlt im Remote: Abbruch VOR dem Payload"
reset_state
# Genau die Live-Situation vom 2026-12-07: deploy/payload/SHA256SUMS ist
# nicht erreichbar (damals 404, weil sie fälschlich vom Upstream-Tag kam).
rm -f "$HS/remote/HatchetMan111/RaveMailServer/main/deploy/payload/SHA256SUMS"
run_case timeout 90 "$MK/runner-remote.sh" --yes --id 234
assert_exit 1 "$LAST_RC"
assert_out "curl: (22)"
assert_out "Prüfsummen-Datei fehlt"
assert_no_out "Rave is installed."      # ungeprüfter Payload darf nie laufen
assert_out "Container bleibt zum Nachsehen erhalten"

t "Upstream-Tag fehlt: klare Meldung statt 404-Rätsel"
reset_state
rm -rf "$HS/remote/henrikekblad/rave/v0.7.0"
run_case timeout 90 "$MK/runner-remote.sh" --yes --id 235
assert_exit 1 "$LAST_RC"
assert_out "Konnte install.sh nicht vom Upstream-Tag"
assert_out "henrikekblad/rave/v0.7.0/deploy/lxc/install.sh"

t "Health-Check schlägt fehl"
reset_state
touch "$HS/health_down"
run_case timeout 90 "$MK/runner.sh" --yes --id 230
assert_exit 1 "$LAST_RC"
assert_out "Rave antwortet nicht auf http"

t "--status"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 231
assert_exit 0 "$LAST_RC"
run_case timeout 30 "$MK/runner.sh" --status
assert_exit 0 "$LAST_RC"
assert_out "Rave-Container 231"
assert_out "Webmail:"

t "--update aktualisiert statt neu zu installieren"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 232
assert_exit 0 "$LAST_RC"
: >"$HS/calls.log"
run_case timeout 60 "$MK/runner.sh" --update --id 232
assert_exit 0 "$LAST_RC"
assert_calls 1 "rave-admin update"
assert_no_calls "pct create"

t "--uninstall löscht den Container"
reset_state
run_case timeout 90 "$MK/runner.sh" --yes --id 233
assert_exit 0 "$LAST_RC"
run_case timeout 30 "$MK/runner.sh" --uninstall --yes
assert_exit 0 "$LAST_RC"
assert_out "gelöscht"
assert_calls 1 "pct destroy 233"

t "Ohne Terminal: Rückfrage wird zur Voreinstellung"
reset_state
run_case timeout 90 "$MK/runner.sh" --id 235
assert_exit 0 "$LAST_RC"
assert_out "Kein Terminal für die Rückfrage"
assert_out "Rave ist installiert"

t "--debug erzeugt einen Trace, aber keine stille Rückkehr"
reset_state
run_case timeout 30 env RUNNER_PATH="$MK/nopve" "$MK/runner.sh" --debug
assert_exit 1 "$LAST_RC"
assert_out "kein Proxmox-VE-Host"
assert_no_out "Installationsfehler"   # Vorbedingung, keine halbe Installation

echo
printf '  %s\n' "────────────────────────────────────────────"
printf '  %s Fälle, %s gut, %s schlecht\n' "$N" "$PASSED" "$FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
