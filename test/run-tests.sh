#!/usr/bin/env bash
# =============================================================================
# TamServe-Proxmox Mock-Harness (kein Proxmox-Host nötig)
#
# Läuft als unprivilegierter User: `unshare -rm` mappt den User auf root
# (EUID 0 → Root-Prüfung des Production-Scripts testbar) und isoliert die
# Schreibpfade per Mount-Namespace (tmpfs über /var/lib/vz, /root, /opt,
# /usr/local/bin, /var/log, /etc/dhcp, /etc/systemd/system).
# Alle qm/wget/curl/ssh/scp/systemctl/lspci/pvesm/python3/...-Aufrufe werden
# über test/fakebin gemockt – die "VM" ist der Namespace selbst (ssh-Mock
# führt die remote-Befehle lokal aus). VM-interne TamServe-Pfade zeigt der
# Harness per TAM_*-Env-Vars in den State (Produktion: /opt, /etc, ...).
#
# Aufruf:   test/run-tests.sh            (alle Cases)
#           test/run-tests.sh <name> ... (nur bestimmte Cases)
# =============================================================================
set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HARNESS_DIR")"
FAKEBIN="$HARNESS_DIR/fakebin"
ASSETS="$REPO/tests/assets"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
WORK="/tmp/tamserve-harness.$$"
INSTALLER="$REPO/install/tamserve.sh"

PASS=0
FAIL=0
FAILED_CASES=()

# ── Assertions ─────────────────────────────────────────────────────────────
ok()   { echo "OK   $*" >> "$RESULTS_FILE"; }
fail() { echo "FAIL $*" >> "$RESULTS_FILE"; }

assert_eq() {
    local got="$1" want="$2" msg="$3"
    if [[ "$got" == "$want" ]]; then ok "$msg"; else fail "$msg (got=[$got] want=[$want])"; fi
}

assert_contains() {
    local hay="$1" needle="$2" msg="$3"
    if grep -qF -- "$needle" <<< "$hay"; then ok "$msg"; else fail "$msg (fehlt: [$needle])"; fi
}

assert_not_contains() {
    local hay="$1" needle="$2" msg="$3"
    if grep -qF -- "$needle" <<< "$hay"; then fail "$msg (enthaelt unerwartet: [$needle])"; else ok "$msg"; fi
}

assert_file() {
    if [[ -e "$1" ]]; then ok "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}

assert_no_file() {
    if [[ ! -e "$1" ]]; then ok "$2"; else fail "$2 (sollte fehlen, existiert: $1)"; fi
}

# ── Installer-Lauf (innerhalb NS) ──────────────────────────────────────────
run_installer() {
    OUT=$(bash "$INSTALLER" "$@" < /dev/null 2>&1)
    RC=$?
    printf '%s' "$OUT" > "${RESULTS_FILE}.out"
    return 0
}

seed_token_files() {
    mkdir -p "$TAM_ETC_DIR"
    printf 'seededtoken-seededtoken-seededtoken-seededtoken-0123456789ab' > "$TAM_ETC_DIR/token"
    printf 'HF_TOKEN=hf_seeded_token\n' > "$TAM_ETC_DIR/tamserve.env"
}

# ── Presets (State-Seeding, läuft im NS) ───────────────────────────────────
seed_preset() {
    local preset="$1"
    mkdir -p "$HARNESS_STATE/vms" "$HARNESS_STATE/systemd"
    case "$preset" in
        fresh) ;;
        occupied200) printf 'running other-vm 10.0.0.200\n' > "$HARNESS_STATE/vms/200" ;;
        dup) printf 'running tamserve 10.0.0.208\n' > "$HARNESS_STATE/vms/208" ;;
        existing-stopped)
            printf 'stopped tamserve 10.0.0.205\n' > "$HARNESS_STATE/vms/205"
            echo "--hostpci0 0000:01:00.0,pcie=1" > "$HARNESS_STATE/qm-set-205.args"
            seed_token_files
            ;;
        status-running)
            printf 'running tamserve 10.0.0.42\n' > "$HARNESS_STATE/vms/206"
            touch "$HARNESS_STATE/systemd/tamserve.service.active"
            seed_token_files
            ;;
        status-stopped)
            printf 'stopped tamserve 10.0.0.42\n' > "$HARNESS_STATE/vms/206"
            ;;
        uninstall)
            printf 'running tamserve 10.0.0.207\n' > "$HARNESS_STATE/vms/207"
            ;;
        prepare)
            mkdir -p "$(dirname "${TAMSERVE_KERNEL_CMDLINE:?}")"
            printf 'root=/dev/sda2 ro quiet\n' > "$TAMSERVE_KERNEL_CMDLINE"
            ;;
        *)
            echo "unbekanntes Preset: $preset" >&2
            exit 64
            ;;
    esac
}

write_hf_token_file() {
    printf '%s' "hf_mock_token_123" > "$HARNESS_STATE/hf-token.txt"
    chmod 600 "$HARNESS_STATE/hf-token.txt"
}

# ── Cases (laufen im NS; non_root bewusst nicht) ───────────────────────────
case_fresh_install() {
    write_hf_token_file
    run_installer --hf-token-file "$HARNESS_STATE/hf-token.txt"
    assert_eq "$RC" 0 "Install-Exit-Code 0"
    assert_contains "$OUT" "TamServe ist bereit!" "Summary erscheint"
    assert_contains "$OUT" "http://10.0.0.42:8000/?token=" "Summary zeigt VM-IP + Port + Token-URL"
    assert_contains "$OUT" "aabbccdd00112233aabbccdd00112233" "generierter API-Token in Summary"
    assert_contains "$OUT" "MockRootPW1234" "VM-Root-PW in Summary"
    assert_contains "$OUT" "NVIDIA-GPU in der VM: NVIDIA GeForce RTX 4060" "GPU in der VM verifiziert"
    assert_contains "$OUT" "SAM-3-Login aktiv" "HF-Token aktiv gemeldet"
    assert_contains "$OUT" "Cloud-Image geladen + SHA-512 verifiziert" "Cloud-Image mit SHA-512 geprüft"

    local c s d
    c=$(cat "$HARNESS_STATE/qm-create-200.args" 2>/dev/null || echo "")
    assert_contains "$c" "--name tamserve" "VM heißt 'tamserve'"
    assert_contains "$c" "--machine q35" "q35 für PCIe-Passthrough"
    assert_contains "$c" "--memory 12288" "RAM 12288 MB (Default)"
    assert_contains "$c" "--onboot 1" "onboot=1 (Reboot-sicher)"

    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_contains "$s" "--hostpci0 0000:01:00.0,pcie=1" "GPU-VGA per hostpci durchgereicht"
    assert_contains "$s" "--hostpci1 0000:01:00.1,pcie=1" "GPU-Audio mit durchgereicht"
    assert_contains "$s" "order=scsi0;ide2" "Boot-Reihenfolge gequotet mit Semikolon"
    assert_contains "$s" "scsi0 local-lvm:vm-200-disk-1" "importierte Disk als scsi0 (Storage aus pvesm-Parser)"
    assert_contains "$s" "--ciuser root" "root per cloud-init"
    assert_contains "$s" "ip=dhcp" "DHCP per cloud-init"

    d=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$d" "qm importdisk 200" "Disk importiert"
    assert_contains "$d" "qm disk resize 200 scsi0 48G" "Disk auf 48 GB vergrößert"

    # systemd-Unit in der VM
    assert_file "$TAM_SYSTEMD_DIR/tamserve.service" "tamserve-Unit installiert"
    local u
    u=$(cat "$TAM_SYSTEMD_DIR/tamserve.service")
    assert_contains "$u" "tamserve serve --listen 0.0.0.0:8000" "Unit hört auf 0.0.0.0:8000"
    assert_contains "$u" "--workers cuda:0" "Unit nutzt cuda:0"
    assert_contains "$u" "--model edgetam" "Unit nutzt EdgeTAM (Default)"
    assert_contains "$u" "--cameras" "Kamera-Persistenz (--cameras) gesetzt"
    assert_contains "$u" "--token-file" "Token-Pflicht gesetzt"
    if grep -q "__PORT__\|__WORKERS__\|__MODEL__" <<< "$u"; then
        fail "keine Platzhalter mehr in der Unit"
    else
        ok "keine Platzhalter mehr in der Unit"
    fi

    # HF-Token-Verbrauch + SAM3-Vorladen
    assert_file "$TAM_ETC_DIR/tamserve.env" "tamserve.env geschrieben"
    local envc
    envc=$(cat "$TAM_ETC_DIR/tamserve.env")
    assert_contains "$envc" "HF_TOKEN=hf_mock_token_123" "HF-Token aus Datei übernommen"
    assert_contains "$envc" "HF_HOME=" "HF_HOME im Service-Env festgenagelt (Cache-Pfad deterministisch)"
    assert_no_file /root/.hf_token "HF-Token-Kopie in der VM gelöscht"
    local hflog
    hflog=$(cat "$HARNESS_STATE/hf-calls.log" 2>/dev/null || echo "")
    assert_contains "$hflog" "download facebook/sam3" "SAM-3-Gewichte vorgeladen"
    local piplog
    piplog=$(cat "$HARNESS_STATE/pip-calls.log" 2>/dev/null || echo "")
    assert_contains "$piplog" "tamserve[sam3]" "pip install tamserve[sam3]"

    assert_file "$TAM_DATA_DIR/driver-ok" "Treiber-Marker gesetzt"
    assert_file "$HARNESS_STATE/systemd/tamserve.service.active" "tamserve-Service aktiv"
    assert_file "$HARNESS_STATE/systemd/tamserve.service.enabled" "tamserve-Service enabled"
    assert_file /var/lib/vz/template/cloud/debian-13-generic-amd64.qcow2 "Debian-13-Cloud-Image im Storage"
    assert_no_file /var/lib/vz/template/cloud/debian-13-generic-amd64.qcow2.part "kein .part-Rest"
    assert_file /var/log/tamserve-setup.log "Inner-Setup-Log geschrieben"
    if [[ -f "$HARNESS_STATE/vms/200" ]]; then ok "VM-ID 200 vergeben"; else fail "VM-ID 200 vergeben"; fi
}

case_id_skip() {
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0 (belegte ID 200)"
    assert_no_file "$HARNESS_STATE/qm-create-200.args" "belegte ID 200 nicht erneut vergeben"
    assert_file "$HARNESS_STATE/qm-create-201.args" "nächste freie ID 201 vergeben"
}

case_gpu_none() {
    run_installer --gpu none
    assert_eq "$RC" 0 "CPU-Demo-Install-Exit-Code 0"
    assert_contains "$OUT" "CPU-Demo" "CPU-Demo-Warnung erscheint"
    local s
    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_not_contains "$s" "hostpci" "kein Passthrough im CPU-Modus"
    local u
    u=$(cat "$TAM_SYSTEMD_DIR/tamserve.service")
    assert_contains "$u" "--workers cpu" "Unit nutzt cpu-Worker"
    assert_contains "$OUT" "GPU-Modus: cpu" "Summary zeigt CPU-Modus"
}

case_no_gpu_die() {
    run_installer
    assert_eq "$RC" 1 "ohne NVIDIA-GPU (auto) → Abbruch Exit 1"
    assert_contains "$OUT" "Keine NVIDIA-GPU" "Diagnose: keine NVIDIA"
    assert_contains "$OUT" "--gpu none" "Hinweis auf CPU-Demo-Modus"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt (Abbruch vor Erzeugung)"
}

case_iommu_off_die() {
    run_installer
    assert_eq "$RC" 1 "IOMMU aus → Abbruch Exit 1"
    assert_contains "$OUT" "IOMMU ist AUS" "Diagnose: IOMMU aus"
    assert_contains "$OUT" "--prepare-host" "Hinweis auf --prepare-host"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt"
}

case_driver_inuse_die() {
    run_installer
    assert_eq "$RC" 1 "Host-NVIDIA-Treiber aktiv → Abbruch Exit 1"
    assert_contains "$OUT" "wird aktuell vom HOST-Treiber genutzt" "Diagnose: vfio nötig"
    assert_contains "$OUT" "--prepare-host" "Hinweis auf --prepare-host"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt"
}

case_prepare_host() {
    run_installer --prepare-host
    assert_eq "$RC" 0 "prepare-host-Exit-Code 0"
    assert_contains "$OUT" "Host NEU STARTEN" "Reboot-Anweisung erscheint"
    local vf
    vf=$(cat "$TAMSERVE_VFIO_CONF" 2>/dev/null || echo "")
    assert_contains "$vf" "options vfio-pci ids=10de:2504,10de:22bd" "vfio-IDs (VGA+Audio) geschrieben"
    assert_contains "$vf" "disable_vga=1" "disable_vga gesetzt"
    local bl
    bl=$(cat "$TAMSERVE_BLACKLIST_CONF" 2>/dev/null || echo "")
    assert_contains "$bl" "blacklist nvidia_uvm" "Host-Treiber gesperrt"
    local cl
    cl=$(cat "$TAMSERVE_KERNEL_CMDLINE" 2>/dev/null || echo "")
    assert_contains "$cl" "intel_iommu=on" "IOMMU-Parameter angehängt"
    assert_contains "$cl" "amd_iommu=on" "auch amd_iommu gesetzt"
    assert_no_file "$HARNESS_STATE/vms/200" "prepare-host legt keine VM an"
}

case_hf_fail() {
    write_hf_token_file
    run_installer --hf-token-file "$HARNESS_STATE/hf-token.txt"
    assert_eq "$RC" 1 "SAM3-Zugriff verweigert → Abbruch"
    assert_contains "$OUT" "Kein Zugriff auf SAM 3" "Lizenz-Diagnose erscheint"
    assert_contains "$OUT" "huggingface.co/facebook/sam3" "Lizenz-Link in der Diagnose"
}

case_no_token_warn() {
    run_installer
    assert_eq "$RC" 0 "Install ohne HF-Token läuft durch"
    assert_contains "$OUT" "SAM-3-Login fehlt" "Warnung in der Summary"
    assert_contains "$OUT" "--update --hf-token-file /root/hf-token.txt" "exakter Nachtrage-Befehl"
    local envc
    envc=$(cat "$TAM_ETC_DIR/tamserve.env" 2>/dev/null || echo "")
    if grep -qE '^HF_TOKEN=.+' <<< "$envc"; then
        fail "kein HF_TOKEN in tamserve.env (ohne Token)"
    else
        ok "kein HF_TOKEN in tamserve.env (ohne Token)"
    fi
}

case_driver_reboot() {
    run_installer
    assert_eq "$RC" 0 "Install mit Treiber-Reboot läuft durch"
    assert_file "$HARNESS_STATE/rebooted" "VM-Reboot wurde ausgelöst"
    assert_contains "$OUT" "Neustart" "Reboot-Schleife sichtbar (Phase-Durchlauf)"
    assert_file "$TAM_DATA_DIR/driver-ok" "Treiber nach Reboot OK (Marker)"
}

case_update_stopped() {
    run_installer --update
    assert_eq "$RC" 0 "Update-Exit-Code 0 (VM war gestoppt)"
    local calls
    calls=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$calls" "qm start 205" "gestoppte VM wurde automatisch gestartet"
    assert_contains "$OUT" "Update abgeschlossen" "Update-Summary erscheint"
    local tok
    tok=$(cat "$TAM_ETC_DIR/token" 2>/dev/null || echo "")
    assert_contains "$tok" "seededtoken" "API-Token blieb erhalten (nicht neu erzeugt)"
    assert_file "$HARNESS_STATE/systemd/tamserve.service.active" "Service nach Update aktiv"
}

case_status_running() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0"
    assert_contains "$OUT" "tamserve.service läuft" "Service-Status"
    assert_contains "$OUT" "NVIDIA GeForce RTX 4060" "GPU im Status"
    assert_contains "$OUT" "SAM-3-Login: aktiv" "SAM3-Status aktiv"
    assert_contains "$OUT" "Web-UI:" "Web-UI-Zeile"
    assert_contains "$OUT" "?token=seededtoken" "Token-URL im Status"
}

case_status_stopped() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0 (VM gestoppt)"
    assert_contains "$OUT" "VM ist gestoppt" "Stopp-Warnung erscheint"
    assert_contains "$OUT" "qm start 206" "Start-Hinweis mit VM-ID"
}

case_uninstall_yes() {
    run_installer --uninstall --yes
    assert_eq "$RC" 0 "Deinstall-Exit-Code 0"
    assert_no_file "$HARNESS_STATE/vms/207" "VM 207 gelöscht"
    assert_contains "$OUT" "entfernt" "Deinstall-Bestätigung"
}

case_uninstall_confirm() {
    run_installer --uninstall
    assert_eq "$RC" 1 "Deinstall ohne Bestätigung bricht ab"
    assert_file "$HARNESS_STATE/vms/207" "VM 207 NICHT gelöscht (Schutz funktioniert)"
    assert_contains "$OUT" "Keine Bestätigung erhalten" "Abbruch-Message"
    assert_contains "$OUT" "--uninstall --yes" "Erzwinge-Hinweis mit exaktem Befehl"
}

case_dup_hostname() {
    run_installer
    assert_eq "$RC" 1 "Duplikat-Hostname → Abbruch"
    assert_contains "$OUT" "existiert bereits" "Duplikat-Diagnose"
    assert_contains "$OUT" "--update" "Hinweis auf --update"
    assert_contains "$OUT" "--force" "Hinweis auf --force"
}

case_port_option() {
    run_installer --port 8011
    assert_eq "$RC" 0 "Install-Exit-Code 0 (--port 8011)"
    local u
    u=$(cat "$TAM_SYSTEMD_DIR/tamserve.service")
    assert_contains "$u" "0.0.0.0:8011" "Port-Option in Unit übernommen"
    assert_contains "$OUT" "http://10.0.0.42:8011/" "Summary zeigt Custom-Port"
}

case_help() {
    run_installer --help
    assert_eq "$RC" 0 "Help-Exit-Code 0"
    assert_contains "$OUT" "--prepare-host" "Help listet --prepare-host"
    assert_contains "$OUT" "--hf-token-file" "Help listet --hf-token-file"
    assert_contains "$OUT" "--gpu" "Help listet --gpu"
}

case_zero_fallback() {
    # bash -c "$(wget ...)" --status: $0 ist "--status" – Installer muss die
    # Option trotzdem erkennen ($0-Fallback, Grube 8/41).
    OUT=$(bash -c "$(cat "$INSTALLER")" --status < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 0 "Exit-Code 0 (\$0-Fallback)"
    assert_contains "$OUT" "Status TamServe" "Option wurde als --status erkannt"
    assert_contains "$OUT" "Web-UI" "Status-Output vollständig"
}

case_error_chain() {
    run_installer
    assert_eq "$RC" 9 "qm create-Fehler → Exit-Code 9 durchgereicht"
    assert_contains "$OUT" "Installationsfehler – Exit-Code 9" "on_error: Exit-Code genannt"
    assert_contains "$OUT" "Fehlgeschlagener Befehl: qm create" "on_error: fehlgeschlagener Befehl genannt"
    assert_contains "$OUT" "Letzte Logzeilen" "on_error: Log-Auszug"
    assert_contains "$OUT" "--debug" "on_error: bash -x-Hinweis mit exaktem Befehl"
}

case_invalid_args() {
    run_installer --id
    assert_eq "$RC" 1 "fehlender Wert bei --id → Abbruch"
    assert_contains "$OUT" "braucht einen Wert" "Wert-Pflicht-Diagnose"
    run_installer --port abc
    assert_eq "$RC" 1 "nicht-numerischer Port → Abbruch"
    assert_contains "$OUT" "--port muss" "Port-Validierung"
    run_installer --id 42
    assert_eq "$RC" 1 "VM-ID < 100 → Abbruch"
    assert_contains "$OUT" ">= 100" "ID-Range-Diagnose"
    assert_no_file "$HARNESS_STATE/vms/200" "keine VM angelegt (Validierung vor Erzeugung)"
}

case_id_occupied_die() {
    run_installer --id 200
    assert_eq "$RC" 1 "belegte explizite VM-ID → Abbruch vor Erzeugung"
    assert_contains "$OUT" "bereits belegt" "ID-Diagnose"
    assert_no_file "$HARNESS_STATE/qm-create-200.args" "qm create für belegte ID nie aufgerufen"
}

case_non_root() {
    # Läuft bewusst AUSSERHALB des unshare-NS (dort wäre man root):
    OUT=$(bash "$INSTALLER" < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 1 "nicht-root → Exit 1"
    assert_contains "$OUT" "Bitte als root ausführen" "Root-Prüfung greift"
}

# ── NS-Runner (host-seitig) ────────────────────────────────────────────────
declare -A PRESETS=(
    [fresh_install]=fresh [id_skip]=occupied200 [gpu_none]=fresh [no_gpu_die]=fresh
    [iommu_off_die]=fresh [driver_inuse_die]=fresh [prepare_host]=prepare
    [hf_fail]=fresh [no_token_warn]=fresh [driver_reboot]=fresh
    [update_stopped]=existing-stopped [status_running]=status-running
    [status_stopped]=status-stopped [uninstall_yes]=uninstall
    [uninstall_confirm]=uninstall [dup_hostname]=dup [port_option]=fresh
    [help]=fresh [zero_fallback]=status-running [error_chain]=fresh
    [invalid_args]=fresh [id_occupied_die]=occupied200
)

run_case() {
    local name="$1"
    local preset="${PRESETS[$name]:-fresh}"
    local state="$WORK/state-$name"
    rm -rf "$state"
    mkdir -p "$state"
    RESULTS_FILE="$WORK/results-$name.log"
    : > "$RESULTS_FILE"

    # Default-Harness-Umgebung (per Case überschreibbar)
    local mock_gpu="nvidia" driver="vfio-pci" iommu_state="ok" need_reboot=0 hf_fail=0 dns_mode="ok" fail_create=0
    case "$name" in
        no_gpu_die) mock_gpu="none" ;;
        iommu_off_die) iommu_state="off" ;;
        driver_inuse_die) driver="nvidia" ;;
        driver_reboot) need_reboot=1 ;;
        hf_fail) hf_fail=1 ;;
        dns_late) dns_mode="late" ;;
        dns_flaky) dns_mode="flaky4" ;;
        dns_dead) dns_mode="dead" ;;
        error_chain) fail_create=1 ;;
    esac

    export HARNESS_STATE="$state" HARNESS_ASSETS="$ASSETS" RESULTS_FILE \
        FAKEBIN_PATH="$FAKEBIN" \
        HARNESS_DNS_MODE="$dns_mode" HARNESS_FAIL_CREATE="$fail_create" \
        HARNESS_MOCK_GPU="$mock_gpu" HARNESS_DRIVER="$driver" \
        HARNESS_NEED_REBOOT="$need_reboot" HARNESS_HF_FAIL="$hf_fail" \
        TAMSERVE_IOMMU_STATE="$iommu_state" \
        TAMSERVE_SSH_KEY_DIR="$state/sshkey" \
        TAM_APP_DIR="$state/fs/opt/tamserve" \
        TAM_DATA_DIR="$state/fs/var/lib/tamserve" \
        TAM_ETC_DIR="$state/fs/etc/tamserve" \
        TAM_SYSTEMD_DIR="$state/fs/etc/systemd/system" \
        TAMSERVE_VFIO_CONF="$state/host/etc/modprobe.d/vfio.conf" \
        TAMSERVE_BLACKLIST_CONF="$state/host/etc/modprobe.d/blacklist-nvidia-host.conf" \
        TAMSERVE_MODULES_LOAD="$state/host/etc/modules-load.d/vfio.conf" \
        TAMSERVE_KERNEL_CMDLINE="$state/host/etc/kernel/cmdline" \
        TAMSERVE_GRUB_DEFAULTS="$state/host/etc/default/grub"

    if [[ "$name" == "non_root" ]]; then
        "case_non_root"
    else
        unshare -rm bash "$SELF" --ns-setup --inner "$name" "$preset" < /dev/null
    fi

    local o x
    o=$(grep -c '^OK' "$RESULTS_FILE" || true)
    x=$(grep -c '^FAIL' "$RESULTS_FILE" || true)
    if [[ "$x" -eq 0 ]]; then
        PASS=$((PASS + 1))
        echo "  ✔ $name  ($o Assertions)"
    else
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$name")
        echo "  ✘ $name  ($x von $((o + x)) Assertions fehlgeschlagen)"
        grep '^FAIL' "$RESULTS_FILE" | sed 's/^/      /'
        if [[ -f "${RESULTS_FILE}.out" ]]; then
            tail -n 25 "${RESULTS_FILE}.out" | sed 's/^/      OUT│ /'
        fi
    fi
}

CASES=(
    fresh_install
    id_skip
    gpu_none
    no_gpu_die
    iommu_off_die
    driver_inuse_die
    prepare_host
    hf_fail
    no_token_warn
    driver_reboot
    update_stopped
    status_running
    status_stopped
    uninstall_yes
    uninstall_confirm
    dup_hostname
    port_option
    help
    zero_fallback
    error_chain
    invalid_args
    id_occupied_die
    non_root
)

cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

# ── Inner-Dispatch: läuft INNERHALB des unshare-Mount-Namespace ────────────
MODE="${1:-host}"
if [[ "$MODE" == "--ns-setup" || "$MODE" == "--inner" ]]; then
    if [[ "$MODE" == "--ns-setup" ]]; then
        shift
        mount --make-rprivate /
        # tmpfs NUR auf existierenden Mountpoints (innerhalb des User-NS darf
        # NS-root keine Verzeichnisse unter fremd-owned Pfaden anlegen).
        mount -t tmpfs tmpfs /var/lib
        mount -t tmpfs tmpfs /root
        mount -t tmpfs tmpfs /opt
        mount -t tmpfs tmpfs /usr/local/bin
        mount -t tmpfs tmpfs /var/log
        mount -t tmpfs tmpfs /etc/dhcp
        mount -t tmpfs tmpfs /etc/systemd/system
        mkdir -p /var/lib/vz/template/cloud
        cp "$INSTALLER" /root/tamserve-installer.sh
        INSTALLER=/root/tamserve-installer.sh
        RESOLV_SCRATCH="/tmp/tamserve-harness-resolv.$$"
        : > "$RESOLV_SCRATCH"
        mount --bind "$RESOLV_SCRATCH" /etc/resolv.conf
        mkdir -p "$TAM_APP_DIR" "$TAM_DATA_DIR" "$TAM_ETC_DIR" "$TAM_SYSTEMD_DIR"
    fi
    shift  # --inner Flag ablegen
    CASE_NAME="${1:?Case-Name fehlt}"
    PRESET="${2:?Preset fehlt}"
    shift 2
    export PATH="$FAKEBIN:$PATH"
    seed_preset "$PRESET"
    "case_$CASE_NAME"
    exit 0
fi

# ── Main (host-seitig) ─────────────────────────────────────────────────────
mkdir -p "$WORK"

echo "🧪 TamServe-Proxmox Mock-Harness"
echo "   Installer: $INSTALLER"

# Fixtures: dummy-qcow2 (deterministisch, damit die SHA-512-Verifikation passt)
mkdir -p "$ASSETS"
head -c 1048576 /dev/zero > "$ASSETS/dummy.qcow2" 2>/dev/null || true
printf 'tamserve-proxmox-dummy-qcow2\n' >> "$ASSETS/dummy.qcow2"

echo ""
SELECTED=("${CASES[@]}")
if [[ $# -gt 0 ]]; then
    SELECTED=("$@")
fi
for name in "${SELECTED[@]}"; do
    run_case "$name"
done

echo ""
echo "════════════════════════════════════════"
if [[ $FAIL -eq 0 ]]; then
    echo "✅ ALLE ${PASS} TESTS BESTANDEN"
    echo "════════════════════════════════════════"
    exit 0
else
    echo "❌ ${FAIL} von $((PASS + FAIL)) Tests fehlgeschlagen:"
    for c in "${FAILED_CASES[@]}"; do
        echo "   ✘ $c"
    done
    echo "════════════════════════════════════════"
    exit 1
fi
