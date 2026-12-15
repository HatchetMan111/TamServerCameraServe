#!/usr/bin/env bash
# =============================================================================
#  🎥 TamServe – One-Click-Installer (Proxmox VE, VM + GPU-Passthrough)
#  https://github.com/HatchetMan111/TamServerCameraServe
#
#  Installiert tamserve (https://github.com/aryamandarda/tamserve, Apache-2.0)
#  als VM mit durchgereichter NVIDIA-GPU:
#    - Debian-Cloud-Image + cloud-init (vollautomatisch, kein Setup-Menü)
#    - NVIDIA-Treiber IN der VM (Debian non-free), PyTorch-CUDA-Check
#    - tamserve Server (Web-UI + API, Port 8000): Live-Kameras per RTSP,
#      Tiere/Personen per Namens-Prompt (SAM 3) oder per Klick/Box verfolgen
#    - systemd-Dienst mit zufälligem API-Token (LAN/VPN, nie ins Internet!)
#
#  Voraussetzungen (siehe README):
#    - NVIDIA-GPU (Ampere+, bf16 – z. B. RTX 3060+) + IOMMU im BIOS an
#    - Host-Vorbereitung einmalig:  ... " --prepare-host   (dann Host rebooten)
#    - (für Namenssuche) Hugging-Face-Konto + Lizenz auf
#      https://huggingface.co/facebook/sam3 akzeptiert
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)"
#
#  Update / Deinstall / Status / Host vorbereiten / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --prepare-host | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche/fremde Zeichen in Strings sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="tamserve"
REPO_OWNER="HatchetMan111"
REPO_NAME="TamServerCameraServe"
VM_ID=""                     # leer = automatisch nächste freie ID (qm+pct)
ID_SCAN_START=200
VM_HOSTNAME="tamserve"
VM_STORAGE=""                # leer = automatisch (local-lvm bevorzugt, sonst größte images-Storage)
STORAGE_SET=false
VM_DISK=48                   # GB – PyTorch-CUDA + SAM-3-Gewichte (3,5 GB) + Compile-Cache
VM_CORES=4
VM_MEMORY=12288              # MB – Torch-Compile + SAM 3 brauchen Luft
VM_BRIDGE="vmbr0"
BRIDGE_SET=false
VM_IP="dhcp"                 # oder statisch, z. B. 192.168.1.60/24
VM_GATEWAY=""                # nur bei statischer IP nötig
PORT=8000                    # tamserve-Web/API-Port (Upstream-Default)
DEBIAN_VER="13"              # 12 | 13 (13 bevorzugt: neuerer NVIDIA-Treiber im Repo)
GPU_MODE_OPT="auto"          # auto | none | <PCI-Adresse 0000:01:00.0>
GPU_AUDIO=true               # Audio-Funktion der NVIDIA-Karte mit durchreichen (Reset-Fix)
MODEL="edgetam"              # edgetam | sam2.1-tiny|small|base-plus|large
COMPILE=false                # --compile: erster Start ~20 min, danach schneller
STILL_MODE=false             # --still: ruhige (Stall-)Kameras billiger verfolgen
TAMSERVE_VERSION=""          # leer = neueste Version von PyPI
HF_TOKEN_FILE=""             # Datei mit Hugging-Face-Token (für SAM 3); leer = Prompt/skip
PREPARE_HOST=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
SSH_KEY=""
SSH_KEY_DIR="${TAMSERVE_SSH_KEY_DIR:-/root/.tamserve-vm}"   # persistenter VM-Schlüssel (Update!)
VM_ROOT_PASSWORD=""          # bei Install generiert; wird in der Summary gezeigt
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# shellcheck disable=SC2016  # Single Quotes sind Absicht (Einzeiler-Vorlage)
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)"'

# Pfade in der VM überschreibbar (Harness-Grube: /etc ist im User-NS nicht
# schreibbar; Produktion = Defaults). Host übergibt sie an den Inner-Lauf.
TAM_APP_DIR="${TAM_APP_DIR:-/opt/tamserve}"
TAM_DATA_DIR="${TAM_DATA_DIR:-/var/lib/tamserve}"
TAM_ETC_DIR="${TAM_ETC_DIR:-/etc/tamserve}"
TAM_SYSTEMD_DIR="${TAM_SYSTEMD_DIR:-/etc/systemd/system}"

# Host-seitige Passthrough-Dateien (--prepare-host), überschreibbar für Tests
VFIO_CONF="${TAMSERVE_VFIO_CONF:-/etc/modprobe.d/vfio.conf}"
NVIDIA_BLACKLIST_FILE="${TAMSERVE_BLACKLIST_CONF:-/etc/modprobe.d/blacklist-nvidia-host.conf}"
MODULES_LOAD_FILE="${TAMSERVE_MODULES_LOAD:-/etc/modules-load.d/vfio.conf}"
KERNEL_CMDLINE_FILE="${TAMSERVE_KERNEL_CMDLINE:-/etc/kernel/cmdline}"
GRUB_DEFAULTS_FILE="${TAMSERVE_GRUB_DEFAULTS:-/etc/default/grub}"
PCI_DEV_DIR="${TAMSERVE_PCI_DEV_DIR:-/sys/bus/pci/devices}"

SSH_OPTS_BASE=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
               -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR)

# GPU-Erkennung (Globals statt $(...) – Logzeilen würden sonst im Rückgabewert landen)
GPU_ADDR=""
GPU_AUDIO_ADDR=""
GPU_VENDOR_ID=""
GPU_AUDIO_VENDOR_ID=""
GPU_NAME=""
GPU_DRIVER_INUSE=""
GPU_MODE="cuda"              # cuda | cpu (aus GPU_MODE_OPT abgeleitet)
HF_ACTIVE=false
API_TOKEN=""

# ── Farben & Logging ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${VM_ID:-}" ]] && command -v qm >/dev/null 2>&1 && qm status "$VM_ID" &>/dev/null; then
        info "VM-Setup-Log (falls schon erreichbar):"
        vm_ssh "$(get_vm_ip "$VM_ID")" "tail -n 40 /var/log/tamserve-setup.log" 2>/dev/null | sed 's/^/    /' || true
        info "VM $VM_ID wurde NICHT gelöscht – Inspektion: PVE-GUI → VM $VM_ID → Console (oder qm terminal $VM_ID)"
        info "Aufräumen: qm stop $VM_ID && qm destroy $VM_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    # ID-Kollisionen mit CTs UND VMs vermeiden (fehlende Tools werden
    # still übersprungen – im Harness gibt es z. B. kein pct).
    local id="$ID_SCAN_START" occupied=false
    while true; do
        occupied=false
        if command -v qm >/dev/null 2>&1 && qm list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            occupied=true
        fi
        if ! $occupied && command -v pct >/dev/null 2>&1 \
                && pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            occupied=true
        fi
        if ! $occupied; then
            break
        fi
        id=$((id + 1))
    done
    echo "$id"
}

find_vm_id_by_hostname() {
    # Name-Spalte bei `qm list` ist Feld 2 (Status/Mem dahinter variiert).
    qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" '$2==h {print $1; exit}'
}

get_vm_ip() {
    # qm guest exec liefert JSON ("out-data":"10.0.0.5\n") – das \n ist ein
    # LITERALES Escape in der Ausgabe und muss entfernt werden (sonst landet
    # es in der Summary-URL); || true INNERHALB der Substitution (Grube:
    # pipefail + qm-Fehler würde die Substitution töten).
    local out=""
    out=$(qm guest exec "$1" -- hostname -I 2>/dev/null \
        | sed -n 's/.*"out-data":"\([^"]*\)".*/\1/p' \
        | sed 's/\\n.*//' | awk '{print $1}' || true)
    echo "$out"
}

vm_ssh() {
    # ssh in die VM (Key von cloud-init, persistiert unter $SSH_KEY_DIR).
    local ip="$1" cmd="$2"
    ssh "${SSH_OPTS_BASE[@]}" -i "$SSH_KEY" "root@${ip}" "$cmd"
}

vm_scp() {
    local ip="$1" src="$2" dst="$3"
    scp "${SSH_OPTS_BASE[@]}" -i "$SSH_KEY" "$src" "root@${ip}:${dst}"
}

ensure_vm_running() {
    # Verwaltungs-Pfade (--update/--status-IP-Teil) müssen eine GESTOPPTE VM
    # selbst starten – qm guest exec auf gestoppter VM schlägt fehl.
    local id="$1"
    if qm status "$id" 2>/dev/null | grep -q "status: running"; then
        return 0
    fi
    info "VM ist gestoppt – starte sie ..."
    qm start "$id"
    wait_for_vm_agent "$id"
}

wait_for_vm_agent() {
    # Nach qm start aktiv pollen (DHCP + qemu-guest-agent brauchen 10–120 s) –
    # nicht blind sleep (DHCP/DNS-Race).
    local id="$1" tries=0 ip=""
    info "Warte auf qemu-guest-agent + Netzwerk in der VM ..."
    while true; do
        ip=$(get_vm_ip "$id")
        if [[ -n "$ip" ]]; then
            ok "VM-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 120 ]]; then
            err "VM hat nach 120 s keine IP über den Guest-Agent geliefert."
            info "Prüfe: qm guest exec $id -- hostname -I   (Agent installiert?)"
            info "und DHCP am Bridge-Interface ($VM_BRIDGE)"
            return 1
        fi
        sleep 2
    done
}

wait_for_vm_down() {
    # Nach einem Gast-Reboot erst den Shutdown abwarten (Guest-Agent weg),
    # sonst kann wait_for_ssh noch die ALTE Boot-Instanz erwischen und die
    # Treiber-Phase läuft gegen das sich gerade abschaltende System.
    local id="$1" tries=0
    info "Warte, bis die VM heruntergefahren ist (Reboot) ..."
    while [[ $tries -lt 25 ]]; do
        if [[ -z "$(get_vm_ip "$id")" ]]; then
            ok "VM ist heruntergefahren"
            return 0
        fi
        tries=$((tries + 1))
        sleep 2
    done
    # Kein Down beobachtet (Agent blieb erreichbar) – nicht blockieren, der
    # nachfolgende Agent-Poll + SSH-Wait fangen den Neustart trotzdem ab.
    warn "Kein Shutdown beobachtet – mache mit der Warte-Schleife weiter."
    return 0
}

verify_vm_dns() {
    # apt/pip/Downloads in der VM brauchen Namensauflösung – flaky DNS abfangen
    # (3 ERFOLGE in Folge; ein einzelner Erfolg winkt flaky DNS durch, Grube 11a).
    local ip="$1" ok_count=0 tries=0
    info "Prüfe DNS in der VM (3x hintereinander) ..."
    while true; do
        if vm_ssh "$ip" "getent hosts cloud.debian.org pypi.org >/dev/null 2>&1"; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS in der VM funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS in der VM defekt – schreibe Fallback-Nameserver ($ns_list)"
    vm_ssh "$ip" "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf
        mkdir -p /etc/dhcp/dhclient-enter-hooks.d
        printf 'make_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns"
    if vm_ssh "$ip" "getent hosts cloud.debian.org pypi.org >/dev/null 2>&1"; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt"
        return 0
    fi
    die "DNS in der VM weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: qm guest exec $VM_ID -- getent hosts pypi.org
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

wait_for_ssh() {
    # SSH-Key-Login probieren, bis der Cloud-Init-User bereit ist.
    # (Nach einem Treiber-Reboot in der VM läuft das einfach erneut durch.)
    local ip="$1" tries=0
    info "Warte auf SSH-Zugang (cloud-init) ..."
    while true; do
        if vm_ssh "$ip" "echo ssh-ok" 2>/dev/null | grep -q "ssh-ok"; then
            ok "SSH-Zugang steht"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "SSH-Login nach 60 s nicht möglich (Cloud-Init fertig?)."
            info "Prüfe: qm console $VM_ID   (PVE-GUI noVNC) – Login-Fehler dort lesen."
            return 1
        fi
        sleep 2
    done
}

# ── Host-GPU erkennen & IOMMU prüfen ───────────────────────────────────────
normalize_pci_addr() {
    # "01:00.0" → "0000:01:00.0"; volle Adresse unverändert.
    local a="$1"
    if [[ "$a" =~ ^[0-9a-fA-F]{2}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]]; then
        echo "0000:${a}"
    else
        echo "$a"
    fi
}

query_driver_inuse() {
    # $1 = kurze PCI-Adresse (01:00.0). Setzt GPU_DRIVER_INUSE.
    # WICHTIG: gezielt per -s fragen – die erste "Kernel driver"-Zeile von
    # komplettem `lspci -k` ist auf Hosts mit iGPU die Intel-Karte (i915),
    # nicht die NVIDIA (Live-Bug-Klasse, im Harness abgebildet).
    local short="$1" out=""
    out=$(lspci -k -s "$short" 2>/dev/null || true)
    if [[ -z "$out" ]]; then
        out=$(lspci -k 2>/dev/null | grep -A3 "^${short}" || true)
    fi
    GPU_DRIVER_INUSE=$(printf '%s\n' "$out" | grep -E 'Kernel driver in use:' | head -1 | awk '{print $NF}' || true)
}

detect_nvidia_gpu() {
    # Setzt GPU_ADDR/GPU_AUDIO_ADDR/GPU_VENDOR_ID/GPU_NAME/GPU_DRIVER_INUSE.
    # Rückgabe 0 = NVIDIA-GPU gefunden, 1 = keine. Keine Ausgaben hier –
    # der Aufrufer entscheidet (auto / explizite Adresse / none).
    GPU_ADDR=""; GPU_AUDIO_ADDR=""; GPU_VENDOR_ID=""; GPU_AUDIO_VENDOR_ID=""; GPU_NAME=""
    GPU_DRIVER_INUSE=""
    if ! command -v lspci >/dev/null 2>&1; then
        return 1
    fi
    local listing line short audio_line
    listing=$(lspci -nn 2>/dev/null || true)
    line=$(printf '%s\n' "$listing" | grep -iE 'vga compatible controller.*nvidia|3d controller.*nvidia' | head -1 || true)
    if [[ -z "$line" ]]; then
        return 1
    fi
    short=$(printf '%s' "$line" | awk '{print $1}')
    GPU_ADDR=$(normalize_pci_addr "$short")
    GPU_VENDOR_ID=$(printf '%s' "$line" | grep -oE '\[10de:[0-9a-fA-F]{4}\]' | head -1 | tr -d '[]' || true)
    GPU_NAME=$(printf '%s' "$line" | sed 's/^[0-9a-fA-F.:]* [^:]*: //' | sed -E 's/ \[[0-9a-fA-F]{4}:[0-9a-fA-F]{4}\].*//; s/ \(rev [^)]*\)//' || true)
    # Audio-Funktion (.1) derselben Karte: für sauberen Reset mit durchreichen.
    audio_line=$(printf '%s\n' "$listing" | grep -iE 'audio device.*nvidia' | head -1 || true)
    if [[ -n "$audio_line" ]]; then
        local ashort="${GPU_ADDR%.*}.1"
        local ashort_lspci="${short%.*}.1"
        if printf '%s' "$audio_line" | grep -q "$ashort_lspci"; then
            GPU_AUDIO_ADDR="$ashort"
            GPU_AUDIO_VENDOR_ID=$(printf '%s' "$audio_line" | grep -oE '\[10de:[0-9a-fA-F]{4}\]' | head -1 | tr -d '[]' || true)
            if [[ -z "$GPU_AUDIO_VENDOR_ID" ]]; then
                GPU_AUDIO_VENDOR_ID=""
            fi
        fi
        unset ashort ashort_lspci
    fi
    # Welcher Treiber nutzt die Karte aktuell auf dem Host? (vfio-pci = fertig
    # vorbereitet, nvidia = Host nutzt sie selbst → --prepare-host nötig)
    query_driver_inuse "$short"
    return 0
}

pci_iommu_state() {
    # ok | off | unknown – Hook TAMSERVE_IOMMU_STATE für Tests, sonst sysfs.
    if [[ -n "${TAMSERVE_IOMMU_STATE:-}" ]]; then
        echo "$TAMSERVE_IOMMU_STATE"
        return 0
    fi
    if [[ -e "$PCI_DEV_DIR/$GPU_ADDR/iommu_group" ]]; then
        echo "ok"
    elif [[ -d "$PCI_DEV_DIR/$GPU_ADDR" ]]; then
        echo "off"
    elif [[ -d /sys/kernel/iommu_groups ]] && [[ -z "$(ls -A /sys/kernel/iommu_groups 2>/dev/null || true)" ]]; then
        echo "off"
    else
        echo "unknown"
    fi
}

resolve_gpu_mode() {
    # Aus GPU_MODE_OPT → GPU_MODE (cuda|cpu) + GPU_ADDR füllen; bricht mit
    # Diagnose ab, wenn die Voraussetzungen nicht passen (VOR VM-Erzeugung!).
    local arch
    arch=$(uname -m 2>/dev/null || echo "")
    if [[ "$GPU_MODE_OPT" == "none" ]]; then
        GPU_MODE="cpu"
        info "GPU-Modus: none → CPU-Demo-Modus (tamserve --workers cpu, sehr langsam – nur zum Ausprobieren)"
        return 0
    fi
    if [[ "$arch" != "x86_64" && "$arch" != "amd64" ]]; then
        die "GPU-Passthrough + Debian-amd64-Cloud-Image brauchen einen x86_64-Host (erkannt: ${arch:-unbekannt}).
  Alternative: --gpu none (CPU-Demo, sehr langsam) – siehe README."
    fi
    if ! detect_nvidia_gpu; then
        if [[ "$GPU_MODE_OPT" != "auto" ]]; then
            die "Keine NVIDIA-GPU per lspci gefunden (explizite Adresse ${GPU_MODE_OPT} angegeben).
  Prüfe: lspci -nn | grep -i nvidia
  Installierbar ist tamserve nur mit NVIDIA-GPU – sonst --gpu none (CPU-Demo, sehr langsam)."
        fi
        die "Keine NVIDIA-GPU auf diesem Host gefunden (lspci).
  tamserve braucht für Live-Tracking eine NVIDIA-GPU (Ampere+, z. B. RTX 3060).
  Ohne GPU geht nur der CPU-Demo-Modus, der viel zu langsam für Live-Kameras ist:
    ${ONE_LINER} --gpu none
  Siehe README (Einsatzfälle/Hardware)."
    fi
    if [[ "$GPU_MODE_OPT" != "auto" ]]; then
        # Explizite Adresse gewinnt (kann von der Auto-Erkennung abweichen) –
        # Treiber-Status dann für DIESE Karte neu abfragen (Mehrfach-GPU-Fall).
        GPU_ADDR=$(normalize_pci_addr "$GPU_MODE_OPT")
        query_driver_inuse "${GPU_ADDR#0000:}"
    fi
    GPU_MODE="cuda"
    info "NVIDIA-GPU erkannt: ${GPU_NAME:-unbekannt} @ $GPU_ADDR (Vendor ${GPU_VENDOR_ID:-?})${GPU_AUDIO_ADDR:+, Audio-Funktion $GPU_AUDIO_ADDR}"
    local iommu_state
    iommu_state=$(pci_iommu_state)
    case "$iommu_state" in
        ok) ok "IOMMU-Gruppe für die GPU vorhanden" ;;
        off)
            die "IOMMU ist AUS (keine iommu_group für $GPU_ADDR).
  Entweder im BIOS/UEFI Intel VT-d bzw. AMD-Vi aktivieren, oder den Host-Haken setzen:
    ${ONE_LINER} --prepare-host${GPU_MODE_OPT:+ --gpu $GPU_MODE_OPT}
  Danach Host NEU STARTEN und die Installation wiederholen."
            ;;
        *)
            warn "IOMMU-Status nicht ermittelbar (sysfs) – qm start wird zeigen, ob Passthrough geht."
            ;;
    esac
    if [[ "$GPU_DRIVER_INUSE" == "nvidia" ]]; then
        die "Die NVIDIA-GPU wird aktuell vom HOST-Treiber genutzt (Kernel driver in use: nvidia).
  Für Passthrough muss vfio-pci die Karte übernehmen. Ein Befehl richtet alles ein:
    ${ONE_LINER} --prepare-host
  Danach Host NEU STARTEN (Host-Grafik/Konsole dann ohne GPU – PVE-Web-GUI/SSH geht weiter).
  Alternativ die Host-GPU gar nicht nutzen (iGPU des Hosts für die Konsole lassen)."
    elif [[ "$GPU_DRIVER_INUSE" == "vfio-pci" ]]; then
        ok "GPU wird von vfio-pci genutzt (Passthrough bereit)"
    elif [[ -n "$GPU_DRIVER_INUSE" ]]; then
        warn "GPU-Treiber auf dem Host: $GPU_DRIVER_INUSE – falls qm start meckert: ${ONE_LINER} --prepare-host"
    fi
}

# ── Host-Vorbereitung (--prepare-host): IOMMU + vfio, dann Reboot nötig ────
do_prepare_host() {
    header "🔧 Host vorbereiten: IOMMU + vfio-pci (GPU für Passthrough)"
    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if [[ "$GPU_MODE_OPT" == "none" ]]; then
        die "--prepare-host braucht eine GPU (--gpu none widerspricht sich)."
    fi
    if ! detect_nvidia_gpu; then
        die "Keine NVIDIA-GPU gefunden (lspci). Ohne GPU kein Passthrough – siehe README."
    fi
    if [[ "$GPU_MODE_OPT" != "auto" ]]; then
        GPU_ADDR=$(normalize_pci_addr "$GPU_MODE_OPT")
    fi
    local ids="$GPU_VENDOR_ID"
    if [[ -z "$ids" ]]; then
        die "Vendor-ID der GPU nicht ermittelbar (lspci ohne [10de:...]). Bitte ohne --gpu (auto) erneut versuchen."
    fi
    if $GPU_AUDIO && [[ -n "$GPU_AUDIO_VENDOR_ID" ]]; then
        ids="${ids},${GPU_AUDIO_VENDOR_ID}"
    fi
    info "GPU: ${GPU_NAME:-unbekannt} @ $GPU_ADDR, vfio-IDs: $ids"

    mkdir -p "$(dirname "$VFIO_CONF")" "$(dirname "$NVIDIA_BLACKLIST_FILE")" "$(dirname "$MODULES_LOAD_FILE")" "$(dirname "$KERNEL_CMDLINE_FILE")" "$(dirname "$GRUB_DEFAULTS_FILE")"

    # vfio-pci übernimmt die Karte ab Boot
    printf '# TamServerCameraServe: NVIDIA-GPU an vfio-pci binden (Passthrough)\noptions vfio-pci ids=%s disable_vga=1\n' "$ids" > "$VFIO_CONF"
    ok "vfio-pci-IDs geschrieben: $VFIO_CONF"
    # Host-NVIDIA-Treiber + nouveau sperren, damit sie der Karte nicht zuvorkommen
    {
        echo "# TamServerCameraServe: Host-NVIDIA-Treiber aus (GPU gehört der VM)"
        echo "blacklist nouveau"
        echo "blacklist nvidia"
        echo "blacklist nvidia_modeset"
        echo "blacklist nvidia_uvm"
        echo "blacklist nvidia_drm"
    } > "$NVIDIA_BLACKLIST_FILE"
    ok "Host-GPU-Treiber gesperrt: $NVIDIA_BLACKLIST_FILE"
    printf 'vfio\nvfio_iommu_type1\nvfio_pci\n' > "$MODULES_LOAD_FILE"
    ok "vfio-Module für frühen Boot: $MODULES_LOAD_FILE"

    # IOMMU-Kernelparameter (beide Hersteller, schadet auf dem jeweils anderen nicht)
    local params="intel_iommu=on amd_iommu=on iommu=pt"
    if [[ -f "$KERNEL_CMDLINE_FILE" ]]; then
        # Proxmox (ESP/UKI-Boot): /etc/kernel/cmdline + proxmox-boot-tool
        if grep -q 'intel_iommu=on' "$KERNEL_CMDLINE_FILE"; then
            info "Kernel-Parameter stehen schon in $KERNEL_CMDLINE_FILE"
        else
            local cur=""
            cur=$(cat "$KERNEL_CMDLINE_FILE" 2>/dev/null || true)
            if [[ -n "$cur" ]]; then
                printf '%s %s\n' "$cur" "$params" > "$KERNEL_CMDLINE_FILE"
            else
                printf '%s\n' "$params" > "$KERNEL_CMDLINE_FILE"
            fi
            ok "IOMMU-Parameter an $KERNEL_CMDLINE_FILE angehängt"
        fi
        if command -v proxmox-boot-tool >/dev/null 2>&1; then
            proxmox-boot-tool refresh || warn "proxmox-boot-tool refresh fehlgeschlagen – Ausgabe oben prüfen."
        else
            warn "proxmox-boot-tool fehlt – Boot-Konfiguration evtl. manuell übernehmen."
        fi
    else
        # Klassischer GRUB-Boot
        if [[ -f "$GRUB_DEFAULTS_FILE" ]] && grep -q 'GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB_DEFAULTS_FILE"; then
            if grep -q 'intel_iommu=on' "$GRUB_DEFAULTS_FILE"; then
                info "IOMMU-Parameter stehen schon in $GRUB_DEFAULTS_FILE"
            else
                sed -i "s/\(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*\)\"/\1 $params\"/" "$GRUB_DEFAULTS_FILE"
                ok "IOMMU-Parameter in $GRUB_DEFAULTS_FILE gesetzt"
            fi
            if command -v update-grub >/dev/null 2>&1; then
                update-grub || warn "update-grub fehlgeschlagen – Ausgabe oben prüfen."
            fi
        else
            warn "Weder $KERNEL_CMDLINE_FILE noch GRUB-Config gefunden – IOMMU-Parameter manuell setzen:"
            echo "    $params"
        fi
    fi
    if command -v update-initramfs >/dev/null 2>&1; then
        update-initramfs -u -k all >/dev/null 2>&1 || warn "update-initramfs fehlgeschlagen – nach dem Reboot prüfen."
    fi

    echo ""
    echo -e "  ${YELLOW}${BOLD}══════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${YELLOW}  ⚠ Nächster Schritt (Pflicht): Proxmox-Host NEU STARTEN${NC}"
    echo -e "  ${YELLOW}    - Die NVIDIA-GPU steht danach der VM zur Verfügung (vfio-pci).${NC}"
    echo -e "  ${YELLOW}    - Die Host-Konsole hat dann keine GPU mehr – PVE-Web-GUI und${NC}"
    echo -e "  ${YELLOW}      SSH funktionieren normal weiter. Die eingebaute iGPU (falls${NC}"
    echo -e "  ${YELLOW}      vorhanden) bleibt für die Host-Konsole nutzbar.${NC}"
    echo -e "  ${YELLOW}  Danach Installation wiederholen:${NC}"
    echo -e "  ${YELLOW}    ${ONE_LINER}${GPU_MODE_OPT:+ --gpu $GPU_MODE_OPT}${NC}"
    echo -e "  ${YELLOW}${BOLD}══════════════════════════════════════════════════════════════${NC}"
    echo ""
    info "Hinweis: IOMMU zusätzlich im BIOS/UEFI aktivieren (Intel VT-d / AMD-Vi), sonst greift vfio nicht."
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): erstes Argument nach dem Script-String landet in $0 –
    # Optionen dennoch erkennen ($0-Fallback). Zusätzlich "--" abfangen:
    # bash -c "<script>" -- --update belegt $0 mit "--".
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    # Wert-Pflicht: "--id" ohne Wert darf nicht still zum Auto-Wert werden.
    local j=0
    while [[ $j -lt ${#args[@]} ]]; do
        case "${args[$j]}" in
            --id|--hostname|--storage|--disk|--cores|--memory|--bridge|--ip|--gateway|--port|--debian|--gpu|--model|--tamserve-version|--hf-token-file)
                if [[ $((j + 1)) -ge ${#args[@]} || "${args[$((j + 1))]}" == --* ]]; then
                    die "Option ${args[$j]} braucht einen Wert (${args[$j]} <Wert>)"
                fi
                ;;
        esac
        j=$((j + 1))
    done
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)      i=$((i + 1)) ;;
            --id)        VM_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)  VM_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)   VM_STORAGE="${args[$((i+1))]:-}"; STORAGE_SET=true; i=$((i+2)) ;;
            --disk)      VM_DISK="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)     VM_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)    VM_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)    VM_BRIDGE="${args[$((i+1))]:-}"; BRIDGE_SET=true; i=$((i+2)) ;;
            --ip)        VM_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)   VM_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)      PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --debian)    DEBIAN_VER="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gpu)       GPU_MODE_OPT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-gpu-audio) GPU_AUDIO=false; i=$((i+1)) ;;
            --model)     MODEL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --compile)   COMPILE=true; i=$((i+1)) ;;
            --still)     STILL_MODE=true; i=$((i+1)) ;;
            --tamserve-version) TAMSERVE_VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hf-token-file) HF_TOKEN_FILE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --prepare-host) PREPARE_HOST=true; i=$((i+1)) ;;
            --force)     FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)    ASSUME_YES=true; i=$((i+1)) ;;
            --update)    UPDATE=true; i=$((i+1)) ;;
            --uninstall) UNINSTALL=true; i=$((i+1)) ;;
            --status)    STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)     set -x; i=$((i+1)) ;;
            --help|-h)   print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Plausibilität (früh sterben statt sich in qm zu verirren)
    case "$DEBIAN_VER" in
        12|13) ;;
        *) die "--debian kennt nur 12 oder 13 (bekommen: $DEBIAN_VER)" ;;
    esac
    case "$MODEL" in
        edgetam|sam2.1-tiny|sam2.1-small|sam2.1-base-plus|sam2.1-large) ;;
        *) die "--model kennt edgetam|sam2.1-tiny|sam2.1-small|sam2.1-base-plus|sam2.1-large (bekommen: $MODEL)" ;;
    esac
    if [[ "$GPU_MODE_OPT" != "auto" && "$GPU_MODE_OPT" != "none" ]]; then
        if ! [[ "$GPU_MODE_OPT" =~ ^[0-9a-fA-F]{2}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ || "$GPU_MODE_OPT" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ ]]; then
            die "--gpu erwartet auto|none|<PCI-Adresse wie 0000:01:00.0> (bekommen: $GPU_MODE_OPT)"
        fi
    fi
    # Numerik/Range/Hostname: früh sterben statt sich in qm/systemd zu verirren
    if [[ -n "$VM_ID" && ! "$VM_ID" =~ ^[0-9]+$ ]]; then
        die "--id muss eine Zahl sein (bekommen: $VM_ID)"
    fi
    if [[ -n "$VM_ID" && "$VM_ID" -lt 100 ]]; then
        die "--id muss >= 100 sein (Proxmox vergibt IDs ab 100)"
    fi
    if ! [[ "$VM_DISK" =~ ^[0-9]+$ ]] || [[ "$VM_DISK" -lt 10 ]]; then
        die "--disk muss eine Zahl >= 10 (GB) sein (bekommen: $VM_DISK)"
    fi
    if ! [[ "$VM_CORES" =~ ^[0-9]+$ ]] || [[ "$VM_CORES" -lt 1 ]]; then
        die "--cores muss eine Zahl >= 1 sein (bekommen: $VM_CORES)"
    fi
    if ! [[ "$VM_MEMORY" =~ ^[0-9]+$ ]] || [[ "$VM_MEMORY" -lt 1024 ]]; then
        die "--memory muss eine Zahl >= 1024 (MB) sein (bekommen: $VM_MEMORY)"
    fi
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [[ "$PORT" -lt 1 || "$PORT" -gt 65535 ]]; then
        die "--port muss 1..65535 sein (bekommen: $PORT)"
    fi
    if ! [[ "$VM_HOSTNAME" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
        die "--hostname nur Kleinbuchstaben/Ziffern/Bindestrich, max. 63 Zeichen (bekommen: $VM_HOSTNAME)"
    fi
}

print_help() {
    cat <<EOF
🎥 TamServe – Proxmox-Installer (VM + GPU-Passthrough, Live-Kamera-Tracking)

Installation:   bash -c "\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/tamserve.sh)"

Ablauf:  1) ${ONE_LINER} --prepare-host   (Host einrichten, dann Host rebooten)
         2) Installation (Einzeiler ohne Zusatz)   → URL + Token steht am Ende

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --prepare-host   Host für Passthrough vorbereiten (IOMMU-Parameter + vfio-pci,
                   Host-GPU-Treiber sperren). Danach Host NEU STARTEN!
  --id ID          VM-ID (Default: nächste freie ab 200, CTs+VMs)
  --hostname NAME  VM-Hostname (Default: tamserve)
  --storage NAME   Storage für die VM-Disk (Default: local-lvm bevorzugt, sonst größte)
  --disk GB        Disk-Größe (Default: 48 – PyTorch/SAM3 brauchen Platz)
  --cores N        vCPUs (Default: 4)
  --memory MB      RAM (Default: 12288)
  --bridge BR      Netzwerk-Bridge (Default: vmbr0 bzw. erste vmbr*)
  --ip CIDR        Statt DHCP, z. B. 192.168.1.60/24 (+ --gateway …)
  --gateway GW     Gateway für statische IP
  --port PORT      tamserve-Web/API-Port (Default: 8000)
  --debian 12|13   Debian-Version für die VM (Default: 13)
  --gpu MODE       auto (Default) | none (CPU-Demo, langsam) | PCI-Adresse, z. B. 0000:01:00.0
  --no-gpu-audio   Audio-Funktion der GPU NICHT mit durchreichen (Normalfall: durchreichen)
  --model NAME     Tracking-Modell: edgetam (Default, schnellste) | sam2.1-large (genauer, langsamer)
  --compile        tamserve mit --compile starten (1. Start ~20 min, danach schneller)
  --still          Ruhige Kameras billiger verfolgen (Stall-Kameras: empfohlen)
  --tamserve-version V  tamserve-Version pinnen (Default: neueste von PyPI)
  --hf-token-file F     Datei mit Hugging-Face-Token (für SAM 3 „per Namen suchen“).
                        Ohne Token: Installation läuft, Namenssuche bleibt aus (s. Summary).
  --force          Vorhandene VM mit gleichem Hostname löschen und neu anlegen
  --yes / -y       Rückfragen überspringen
  --update         tamserve in der VM erneuern (Kameras/Token bleiben)
  --uninstall      VM stoppen und löschen (inkl. aller Daten!)
  --status         Status anzeigen
  --debug          Vollständiges bash -x-Trace

  Modus:  Install (Default) / --prepare-host / --update / --uninstall / --status / --debug
EOF
}

# ── Storage & Bridge wählen ────────────────────────────────────────────────
choose_storage() {
    # Setzt VM_STORAGE. pvesm-Tabelle robust parsen (PVE 8/9, GiB/%/KiB-Formate):
    # Available steht IMMER vor der %-Spalte bzw. am Ende; einheitenlose Werte
    # sind auf PVE 9 KiB (Header „Total (KiB)“) – sonst Bytes. LC_ALL=C für awk!
    local table=""
    table=$(LC_ALL=C pvesm status --content images 2>/dev/null || true)
    if [[ -z "$table" ]]; then
        die "pvesm status --content images lieferte nichts – kein Storage mit images-Inhalt?
  Vorhandene Storages: pvesm status --content images"
    fi
    if $STORAGE_SET; then
        if printf '%s\n' "$table" | awk 'NR>1 {print $1}' | grep -qx "$VM_STORAGE"; then
            ok "Storage gewählt: $VM_STORAGE (--storage)"
            return 0
        fi
        die "Storage '$VM_STORAGE' gibt es nicht (oder ohne images-Inhalt).
  Vorhandene Storages (images): $(printf '%s\n' "$table" | awk 'NR>1 {print $1}' | tr '\n' ' ')"
    fi
    local parsed pick
    parsed=$(printf '%s\n' "$table" | LC_ALL=C awk '
        NR==1 { for (i=1;i<=NF;i++) if ($i ~ /KiB/) kib=1; next }
        $3 != "active" { next }
        { nf=NF; if ($NF ~ /%$/) nf=NF-1
          if ($nf ~ /^[0-9]+([.][0-9]+)?$/) { v=$nf; gb = kib ? v/1048576 : v/1073741824 }
          else { v=$(nf-1); u=$nf
                 if (u=="GiB") gb=v; else if (u=="MiB") gb=v/1024
                 else if (u=="TiB") gb=v*1024; else if (u=="KiB") gb=v/1048576
                 else gb=v/1073741824 }
          printf "%s %.1f\n", $1, gb }' || true)
    pick=$(printf '%s\n' "$parsed" | awk '$1=="local-lvm" {print $1; exit}')
    if [[ -z "$pick" ]]; then
        pick=$(printf '%s\n' "$parsed" | LC_ALL=C sort -k2,2nr | head -1 | awk '{print $1}' || true)
    fi
    if [[ -z "$pick" ]]; then
        die "Kein aktiver Storage mit images-Inhalt gefunden.
Vorhandene Storages (images): $(printf '%s\n' "$table" | awk 'NR>1 {print $1}' | tr '\n' ' ')"
    fi
    VM_STORAGE="$pick"
    info "Storage gewählt: $VM_STORAGE (auto; --storage zum Überschreiben)"
    return 0
}

choose_bridge() {
    if $BRIDGE_SET; then
        return 0
    fi
    if ip link show "$VM_BRIDGE" >/dev/null 2>&1; then
        return 0
    fi
    local found=""
    found=$(ip -o link show 2>/dev/null | grep -oE 'vmbr[0-9]+' | head -1 || true)
    if [[ -n "$found" ]]; then
        warn "Bridge $VM_BRIDGE nicht vorhanden – nutze $found (mit --bridge überschreibbar)"
        VM_BRIDGE="$found"
    else
        warn "Keine vmbr*-Bridge gefunden – nehme $VM_BRIDGE an (ggf. --bridge nötig)"
    fi
}

# ── HF-Token besorgen (Datei > TTY-Prompt > später per --update) ───────────
maybe_prompt_hf_token() {
    if [[ -n "$HF_TOKEN_FILE" ]]; then
        if [[ ! -f "$HF_TOKEN_FILE" ]]; then
            die "--hf-token-file '$HF_TOKEN_FILE' nicht gefunden."
        fi
        ok "Hugging-Face-Token aus Datei übernommen (Inhalt wird nicht ausgegeben)"
        return 0
    fi
    # Kein TTY (Einzeiler per SSH, CI, Harness): nicht blockieren, später möglich.
    if [[ ! -t 0 ]]; then
        warn "Kein Hugging-Face-Token angegeben – SAM-3-Namenssuche bleibt vorerst aus (Summary zeigt den Befehl zum Nachtragen)."
        return 0
    fi
    echo ""
    info "Optional: Hugging-Face-Token für SAM 3 (Tiere per Namen finden, ohne Klicken)."
    info "Vorher einmalig: Lizenz auf https://huggingface.co/facebook/sam3 akzeptieren"
    info "und Token unter https://huggingface.co/settings/tokens erzeugen (Read genügt)."
    local tok=""
    if ! IFS= read -rs -p "  HF-Token eingeben (Enter = später nachtragen): " tok </dev/tty 2>/dev/null; then
        echo ""
        warn "Kein Terminal zum Lesen gefunden – Token später per --update --hf-token-file nachtragen (siehe Summary)."
        return 0
    fi
    echo ""
    if [[ -n "$tok" ]]; then
        # Token NIE in die Kommandozeile/Log-Ausgabe: nur in die temporäre Datei (0600)
        ( umask 077; printf '%s' "$tok" > "$TMP_DIR/hf_token" )
        HF_TOKEN_FILE="$TMP_DIR/hf_token"
        ok "Token übernommen (wird in die VM übertragen und dort verbraucht)"
    else
        warn "Kein Token – SAM-3-Namenssuche bleibt vorerst aus (Summary zeigt den Befehl zum Nachtragen)."
    fi
    unset tok
    return 0
}

ensure_ssh_key() {
    # Persistenter Schlüssel auf dem HOST (Grube: Update braucht denselben Key
    # wie die Installation – ein Wegwerf-Key im TMP_DIR würde Updates brechen).
    mkdir -p "$SSH_KEY_DIR"
    chmod 700 "$SSH_KEY_DIR" 2>/dev/null || true
    SSH_KEY="$SSH_KEY_DIR/id_ed25519"
    if [[ ! -f "$SSH_KEY" ]]; then
        ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C "tamserve-proxmox-installer" >/dev/null
        ok "VM-SSH-Key erzeugt: $SSH_KEY (bleibt für Updates erhalten)"
    fi
}

# ── In-VM-Setup-Script (idempotent, zwei Phasen) ───────────────────────────
# QUOTETER Heredoc ('INNEREOF'): keine Host-Expansion – Werte kommen als
# Umgebungsvariablen via ssh env (kein Doppel-Escaping).
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# TamServe In-VM-Setup (idempotent – safe für Re-Run & Update)
# PHASE=driver: Basis + NVIDIA-Treiber (ggf. mit einem VM-Reboot dazwischen)
# PHASE=app:    venv + tamserve[sam3] + systemd-Dienst (Port $PORT)
# =============================================================================
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

PHASE="${PHASE:-app}"
PORT="${PORT:-8000}"
GPU_INNER="${GPU_MODE:-cuda}"          # cuda | cpu
MODEL="${MODEL:-edgetam}"
BUILD_COMPILE="${COMPILE:-0}"
BUILD_STILL="${STILL:-0}"
TAMSERVE_SPEC="${TAMSERVE_SPEC:-tamserve[sam3]}"
APP_DIR="${TAM_APP_DIR:-/opt/tamserve}"
DATA_DIR="${TAM_DATA_DIR:-/var/lib/tamserve}"
ETC_DIR="${TAM_ETC_DIR:-/etc/tamserve}"
UNIT_DIR="${TAM_SYSTEMD_DIR:-/etc/systemd/system}"
if [[ "$GPU_INNER" == "cuda" ]]; then WORKERS_ARG="cuda:0"; else WORKERS_ARG="cpu"; fi

mkdir -p "$DATA_DIR" "$APP_DIR" "$ETC_DIR" "$UNIT_DIR"

setup_dns() {
    echo ">>> DNS härten (DHCP kann resolv.conf zerschießen) ..."
    mkdir -p /etc/dhcp/dhclient-enter-hooks.d 2>/dev/null || true
    if [[ -d /etc/dhcp/dhclient-enter-hooks.d ]]; then
        printf '# TamServe-VM: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns 2>/dev/null || true
    fi
    if ! getent hosts pypi.org >/dev/null 2>&1; then
        printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\n' "${HOST_DNS:-1.1.1.1}" > /etc/resolv.conf 2>/dev/null || true
    fi
}

enable_nonfree() {
    # NVIDIA-Treiber liegt in non-free (Debian 12/13). Beide Sources-Formate abdecken.
    echo ">>> Debian-Quellen um contrib/non-free(-firmware) ergänzen ..."
    if [[ -f /etc/apt/sources.list.d/debian.sources && -w /etc/apt/sources.list.d/debian.sources ]]; then
        if ! grep -q 'non-free' /etc/apt/sources.list.d/debian.sources; then
            sed -i -E 's/^(Components:.*)$/\1 contrib non-free non-free-firmware/' /etc/apt/sources.list.d/debian.sources
        fi
    elif [[ -f /etc/apt/sources.list && -w /etc/apt/sources.list ]]; then
        if ! grep -q 'non-free' /etc/apt/sources.list; then
            sed -i 's/ main$/ main contrib non-free non-free-firmware/' /etc/apt/sources.list
        fi
    else
        echo "    (Sources nicht schreibbar/gefunden – apt-Mock/Umgebung; Treiberpakete ggf. manuell)"
    fi
}

phase_driver() {
    setup_dns
    enable_nonfree
    echo ">>> Basis-Pakete" 
    apt-get update -qq
    local pkgs="ca-certificates curl python3 python3-venv python3-pip git qemu-guest-agent pciutils"
    if [[ "$GPU_INNER" == "cuda" ]]; then
        pkgs="$pkgs nvidia-driver linux-headers-$(uname -r)"
    fi
    # shellcheck disable=SC2086  # Wortliste ist Absicht
    apt-get install -y -qq $pkgs >/dev/null
    systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

    if [[ "$GPU_INNER" != "cuda" ]]; then
        echo ">>> CPU-Modus: kein NVIDIA-Treiber nötig."
        printf 'cpu\n' > "$DATA_DIR/driver-ok"
        return 0
    fi

    echo ">>> NVIDIA-Treiber prüfen ..."
    modprobe nvidia 2>/dev/null || true
    if nvidia-smi >/dev/null 2>&1; then
        echo "    NVIDIA-Treiber aktiv: $(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)"
        printf 'cuda\n' > "$DATA_DIR/driver-ok"
        return 0
    fi
    local count=0
    count=$(cat "$DATA_DIR/driver-reboots" 2>/dev/null || echo 0)
    if [[ "$count" -lt 1 ]]; then
        echo ">>> nvidia-smi antwortet noch nicht (Treiber frisch installiert) – starte die VM einmal neu ..."
        printf '%s\n' "$((count + 1))" > "$DATA_DIR/driver-reboots"
        systemctl reboot >/dev/null 2>&1 || true
        exit 10
    fi
    echo "FEHLER: NVIDIA-Treiber antwortet auch nach Reboot nicht."
    echo "  Sichtbarkeit der Karte in der VM:"
    lspci -nn 2>/dev/null | grep -i nvidia || echo "  KEINE NVIDIA-Karte in der VM sichtbar – Passthrough prüfen (qm config: hostpci, IOMMU an?)."
    echo "  qm set <ID> --hostpci0 <PCI-Adresse>,pcie=1   (siehe README → Fehlerbehebung)"
    exit 11
}

phase_app() {
    setup_dns
    mkdir -p "$APP_DIR" "$DATA_DIR" "$ETC_DIR" "$UNIT_DIR"
    if ! id -u tamserve >/dev/null 2>&1; then
        useradd -r -m -d "$DATA_DIR" -s /usr/sbin/nologin tamserve
    fi
    chown -R tamserve:tamserve "$APP_DIR" "$DATA_DIR" 2>/dev/null || true

    echo ">>> Python-venv (feste Lage unter $APP_DIR/venv – nie verschieben, Shebangs!)"
    if [[ ! -x "$APP_DIR/venv/bin/pip" ]]; then
        python3 -m venv "$APP_DIR/venv"
    fi

    echo ">>> tamserve installieren: pip install \"$TAMSERVE_SPEC\" (PyTorch-CUDA, dauert Minuten)"
    "$APP_DIR/venv/bin/pip" install --no-cache-dir "$TAMSERVE_SPEC"
    "$APP_DIR/venv/bin/python" -c "from importlib.metadata import version; print('tamserve', version('tamserve'))" || true

    # ── HF-Token verbauchen (Host kopiert ihn nach /root/.hf_token, 0600) ──
    if [[ -f /root/.hf_token ]]; then
        local tok=""
        tok=$(tr -d '\r\n' < /root/.hf_token || true)
        if [[ -n "$tok" ]]; then
            printf 'HF_TOKEN=%s\n' "$tok" > "$ETC_DIR/tamserve.env"
            echo ">>> HF-Token in $ETC_DIR/tamserve.env übernommen (0600)"
        fi
        rm -f /root/.hf_token
        unset tok
    fi
    if [[ ! -f "$ETC_DIR/tamserve.env" ]]; then
        printf '# HF_TOKEN hier nachtragen, um SAM 3 (Namenssuche) zu aktivieren\n' > "$ETC_DIR/tamserve.env"
    fi
    chmod 600 "$ETC_DIR/tamserve.env" 2>/dev/null || true

    local hf_token_val=""
    hf_token_val=$(grep -E '^HF_TOKEN=.+' "$ETC_DIR/tamserve.env" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    export HF_HOME="$DATA_DIR/.cache/huggingface"
    mkdir -p "$HF_HOME"
    # Cache-Pfad auch im Service-Env festnageln, damit der Dienst exakt den
    # vorgeladenen Cache findet (unabhängig vom Dienst-HOME).
    if ! grep -q '^HF_HOME=' "$ETC_DIR/tamserve.env" 2>/dev/null; then
        printf 'HF_HOME=%s\n' "$HF_HOME" >> "$ETC_DIR/tamserve.env"
    fi
    chown -R tamserve:tamserve "$DATA_DIR" 2>/dev/null || true

    if [[ -n "$hf_token_val" ]]; then
        export HF_TOKEN="$hf_token_val"
        echo ">>> SAM-3-Zugang prüfen und Gewichte (3,5 GB) vorladen ..."
        if ! runuser -u tamserve --preserve-environment -- "$APP_DIR/venv/bin/python" -c "from huggingface_hub import HfApi; HfApi().model_info('facebook/sam3'); print('SAM3-Zugriff OK')"; then
            echo "FEHLER: Kein Zugriff auf SAM 3 (facebook/sam3)."
            echo "  1) Lizenz akzeptieren: https://huggingface.co/facebook/sam3"
            echo "  2) Token mit Read-Rechten: https://huggingface.co/settings/tokens"
            echo "  3) Erneut: Installer mit --update --hf-token-file <Datei>"
            exit 12
        fi
        if ! runuser -u tamserve --preserve-environment -- "$APP_DIR/venv/bin/hf" download facebook/sam3 >/dev/null; then
            echo "FEHLER: SAM-3-Gewichte konnten nicht geladen werden."
            echo "  Häufigste Ursache: Lizenz für facebook/sam3 noch nicht akzeptiert"
            echo "  (https://huggingface.co/facebook/sam3) oder Token ohne Read-Recht."
            exit 12
        fi
        echo "    SAM-3-Gewichte bereit."
    else
        echo ">>> WARNUNG: kein HF_TOKEN – SAM-3-Namenssuche AUS. Die Web-UI läuft,"
        echo "    aber Tiere per Namen finden geht erst nach Token-Nachtrag (siehe Summary)."
        unset HF_TOKEN || true
    fi

    if [[ "$GPU_INNER" == "cuda" ]]; then
        echo ">>> PyTorch-CUDA-Check ..."
        if ! runuser -u tamserve -- "$APP_DIR/venv/bin/python" -c "import torch; assert torch.cuda.is_available(), 'CUDA nicht verfuegbar'; print('CUDA OK:', torch.cuda.get_device_name(0))"; then
            echo "FEHLER: PyTorch sieht die GPU nicht (Treiber/Passthrough?)."
            echo "  nvidia-smi: $(nvidia-smi --query-gpu=name --format=csv,noheader 2>&1 | head -1)"
            exit 13
        fi
    fi

    # ── API-Token: einmal erzeugen, danach unverändert (Update-sicher) ──
    if [[ ! -s "$ETC_DIR/token" ]]; then
        openssl rand -hex 32 > "$ETC_DIR/token"
        echo ">>> API-Token erzeugt: $ETC_DIR/token"
    fi
    chown root:tamserve "$ETC_DIR/token" "$ETC_DIR/tamserve.env" 2>/dev/null || true
    chmod 640 "$ETC_DIR/token" 2>/dev/null || true
    chmod 600 "$ETC_DIR/tamserve.env" 2>/dev/null || true
    chown root:tamserve "$ETC_DIR" 2>/dev/null || true
    chmod 750 "$ETC_DIR" 2>/dev/null || true

    # ── systemd-Unit (Platzhalter-Substitution wie in der Vorlage) ──
    local extra_args=""
    if [[ "$BUILD_COMPILE" == "1" ]]; then extra_args="$extra_args --compile"; fi
    if [[ "$BUILD_STILL" == "1" ]]; then extra_args="$extra_args --still"; fi
    cat > "$UNIT_DIR/tamserve.service" <<'UNITEOF'
[Unit]
Description=TamServe – Live-Kamera-Tracking (SAM 3 / EdgeTAM)
After=network.target

[Service]
Type=simple
User=tamserve
WorkingDirectory=__DATA_DIR__
EnvironmentFile=__ETC_DIR__/tamserve.env
ExecStart=__APP_DIR__/venv/bin/tamserve serve --listen 0.0.0.0:__PORT__ --token-file __ETC_DIR__/token --cameras __DATA_DIR__/cameras.json --workers __WORKERS__ --model __MODEL____EXTRA__
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNITEOF
    sed -i "s#__APP_DIR__#$APP_DIR#g; s#__DATA_DIR__#$DATA_DIR#g; s#__ETC_DIR__#$ETC_DIR#g; s#__PORT__#$PORT#g; s#__WORKERS__#$WORKERS_ARG#g; s#__MODEL__#$MODEL#g; s#__EXTRA__#$extra_args#g" "$UNIT_DIR/tamserve.service"
    chown -R tamserve:tamserve "$APP_DIR" "$DATA_DIR" 2>/dev/null || true

    echo ">>> Service aktivieren + starten ..."
    systemctl daemon-reload
    systemctl enable tamserve.service >/dev/null 2>&1
    systemctl restart tamserve.service
    echo ">>> Setup abgeschlossen. Log: /var/log/tamserve-setup.log"
}

case "$PHASE" in
    driver) phase_driver ;;
    app)    phase_app ;;
    *) echo "Unbekannte PHASE: $PHASE"; exit 64 ;;
esac
INNEREOF
}

run_inner_phase() {
    # $1=IP $2=Phase(driver|app) – Rückkehr = Exit-Code (kein set -e-Abbruch hier)
    local ip="$1" phase="$2" rc=0
    local workers_arg="cpu"
    if [[ "$GPU_MODE" == "cuda" ]]; then workers_arg="cuda:0"; fi
    header "⚙️  VM-Setup Phase '$phase' ($ip)"
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    vm_scp "$ip" "$TMP_DIR/setup-inner.sh" "/root/setup-inner.sh"
    if [[ "$phase" == "app" && -n "$HF_TOKEN_FILE" && -f "$HF_TOKEN_FILE" ]]; then
        vm_scp "$ip" "$HF_TOKEN_FILE" "/root/.hf_token"
        vm_ssh "$ip" "chmod 600 /root/.hf_token" 2>/dev/null || true
    fi
    local compile_flag=0 still_flag=0
    if $COMPILE; then compile_flag=1; fi
    if $STILL_MODE; then still_flag=1; fi
    local spec="tamserve[sam3]"
    if [[ -n "$TAMSERVE_VERSION" ]]; then spec="tamserve[sam3]==${TAMSERVE_VERSION}"; fi
    vm_ssh "$ip" "env PHASE=\"$phase\" PORT=\"$PORT\" GPU_MODE=\"$GPU_MODE\" WORKERS_ARG=\"$workers_arg\" \
        MODEL=\"$MODEL\" COMPILE=\"$compile_flag\" STILL=\"$still_flag\" HOST_DNS=\"$HOST_DNS\" \
        TAMSERVE_SPEC=\"$spec\" TAM_APP_DIR=\"$TAM_APP_DIR\" TAM_DATA_DIR=\"$TAM_DATA_DIR\" \
        TAM_ETC_DIR=\"$TAM_ETC_DIR\" TAM_SYSTEMD_DIR=\"$TAM_SYSTEMD_DIR\" \
        bash /root/setup-inner.sh 2>&1 | tee -a /var/log/tamserve-setup.log; exit \${PIPESTATUS[0]}" || rc=$?
    return "$rc"
}

read_api_token() {
    # API-Token aus der VM zurücklesen (für Summary/Status – nie erraten).
    local ip="$1" tok=""
    tok=$(vm_ssh "$ip" "cat $TAM_ETC_DIR/token 2>/dev/null" 2>/dev/null | tr -d '[:space:]' || true)
    API_TOKEN="$tok"
}

check_hf_active() {
    HF_ACTIVE=false
    if vm_ssh "$1" "grep -qE '^HF_TOKEN=..+' $TAM_ETC_DIR/tamserve.env 2>/dev/null" 2>/dev/null; then
        HF_ACTIVE=true
    fi
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ip="$1" tries=0 code=""

    header "✅ Verifikation"

    # Service läuft?
    tries=0
    while true; do
        if vm_ssh "$ip" "systemctl is-active --quiet tamserve.service" 2>/dev/null; then
            ok "Service tamserve.service läuft"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service tamserve.service läuft nicht.
  Debug: qm guest exec $VM_ID -- journalctl -u tamserve -e --no-pager | tail -50"
        fi
        sleep 2
    done

    # NVIDIA sichtbar + Treiber ok (nur CUDA-Modus)
    if [[ "$GPU_MODE" == "cuda" ]]; then
        local gpu_line=""
        gpu_line=$(vm_ssh "$ip" "nvidia-smi --query-gpu=name --format=csv,noheader" 2>/dev/null | head -1 || true)
        if [[ -n "$gpu_line" ]]; then
            ok "NVIDIA-GPU in der VM: $gpu_line"
        else
            die "nvidia-smi in der VM liefert nichts – Passthrough/Treiber prüfen.
  Debug: qm guest exec $VM_ID -- lspci -nn | grep -i nvidia
         qm config $VM_ID | grep hostpci"
        fi
        if vm_ssh "$ip" "runuser -u tamserve -- $TAM_APP_DIR/venv/bin/python -c \"import torch; assert torch.cuda.is_available()\"" 2>/dev/null; then
            ok "PyTorch sieht CUDA (torch.cuda.is_available)"
        else
            warn "PyTorch-CUDA-Check in der Verifikation fehlgeschlagen – Logs: journalctl -u tamserve"
        fi
    fi

    read_api_token "$ip"
    if [[ -z "$API_TOKEN" ]]; then
        die "API-Token konnte nicht gelesen werden ($TAM_ETC_DIR/token in der VM?).
  Debug: qm guest exec $VM_ID -- ls -l $TAM_ETC_DIR/"
    fi

    # API antwortet in der VM (mit Token) – tamserve verlangt Bearer bzw. ?token=
    tries=0
    while true; do
        code=$(vm_ssh "$ip" "curl -sL -o /dev/null -w '%{http_code}' --max-time 5 -H 'Authorization: Bearer $API_TOKEN' http://127.0.0.1:${PORT}/api/cameras" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            ok "tamserve-API antwortet in der VM (HTTP 200 auf Port $PORT, mit Token)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "tamserve-API antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}, HTTP 401 = Token falsch).
  Debug: qm guest exec $VM_ID -- journalctl -u tamserve -e --no-pager | tail -50"
        fi
        sleep 2
    done

    # ... und vom Host/LAN aus
    tries=0
    while true; do
        code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 8 -H "Authorization: Bearer $API_TOKEN" "http://${ip}:${PORT}/api/cameras" || true)
        if [[ "$code" == "200" ]]; then
            ok "tamserve-API vom Proxmox-Host erreichbar (http://${ip}:${PORT}/api/cameras)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 15 ]]; then
            die "tamserve-API vom Host aus nicht erreichbar (HTTP-Code: ${code:-unbekannt}).
  LAN/Firewall prüfen: Port $PORT zur VM-IP freigeben, Bridge korrekt?"
        fi
        sleep 2
    done

    check_hf_active "$ip"
    if $HF_ACTIVE; then
        ok "SAM-3-Login aktiv (HF_TOKEN gesetzt)"
    else
        warn "SAM-3-Login fehlt noch (HF_TOKEN leer) – Namenssuche aus, bis Token gesetzt ist (Summary zeigt den Befehl)"
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🎥  TamServe ist bereit!"

    local ip=""
    ip=$(get_vm_ip "$VM_ID")
    if [[ -z "$ip" ]]; then
        ip="<VM-IP>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:     http://${ip}:${PORT}/?token=${API_TOKEN}${NC}"
    echo -e "  ${GREEN}  🔑 API-Token:  ${API_TOKEN}${NC}"
    echo -e "  ${GREEN}  🖥️  VM:         ${VM_ID} (${VM_HOSTNAME}), GPU-Modus: ${GPU_MODE}${NC}"
    if [[ -n "$VM_ROOT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 VM-Root-PW: ${VM_ROOT_PASSWORD}  (nur für die Rescue-Konsole)${NC}"
    fi
    echo -e "  ${GREEN}  📁 In der VM:  ${TAM_APP_DIR}/venv, ${TAM_DATA_DIR}/cameras.json, ${TAM_ETC_DIR}/token${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte (Stall-Beispiel):${NC}"
    echo "  1. URL oben öffnen (Token steht schon drin – der Browser merkt ihn sich)."
    echo "  2. Kamera hinzufügen: Name z. B. stall1, Adresse = RTSP-Substream der"
    echo "     Kamera (z. B. rtsp://user:passwort@10.0.0.20/stream1 – KEIN Hauptstrom!),"
    echo "     Suchbegriffe z. B.: pig, person     (Rinder: cow, calf, person)"
    echo "  3. Live-Bild + Umrandungen prüfen. Begriffe sind englisch – am besten"
    echo "     die einfachen Wörter testen („pig“/„cow“), dann verfeinern."
    if $HF_ACTIVE; then
        echo "  4. SAM-3-Namenssuche ist aktiv – Tiere werden automatisch gefunden und verfolgt."
    else
        echo -e "  4. ${YELLOW}SAM-3-Login fehlt noch.${NC} Einmalig:"
        echo "       a) Lizenz akzeptieren: https://huggingface.co/facebook/sam3"
        echo "       b) Token erzeugen:      https://huggingface.co/settings/tokens"
        echo "       c) Token-Datei anlegen (Inhalt = nur der Token) und nachtragen:"
        echo "            printf '%s' 'DEIN_TOKEN' > /root/hf-token.txt && chmod 600 /root/hf-token.txt"
        echo "            ${ONE_LINER} --update --hf-token-file /root/hf-token.txt"
    fi
    echo "  5. Events für eigene Auswertung/Alarme (z. B. Skript, Home Assistant):"
    echo "       curl -N -H \"Authorization: Bearer ${API_TOKEN}\" \"http://${ip}:${PORT}/api/events\""
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status --id ${VM_ID}"
    echo "  Update:    ${ONE_LINER} --update --id ${VM_ID}"
    echo "  Deinstall: ${ONE_LINER} --uninstall --id ${VM_ID}"
    echo "  Logs:      qm guest exec ${VM_ID} -- journalctl -u tamserve -e --no-pager"
    echo ""
    warn "Der Token ist ein Passwort für die Kameras – Port ${PORT} nur im LAN/VPN"
    warn "nutzen, NIEMALS ins Internet exposen (tamserve selbst kann kein HTTPS)."
    warn "tamserve zeichnet NICHT auf – für Aufzeichnung läuft parallel eine NVR"
    warn "(z. B. Frigate); tamserve liefert die Tier-Events dazu (siehe README)."
}

# ── Cloud-Image ────────────────────────────────────────────────────────────
# Setzt CLOUD_IMG_FILE (global) – NICHT per $(...) aufrufen, sonst würden die
# Log-Zeilen in die Variable eingesaugt statt ausgegeben.
ensure_cloud_image() {
    header "🧱 Debian-${DEBIAN_VER}-Cloud-Image (vollautomatisch, kein Install-Menü)"
    local img_dir="/var/lib/vz/template/cloud"
    local img_name="debian-${DEBIAN_VER}-generic-amd64.qcow2"
    local codename="bookworm"
    if [[ "$DEBIAN_VER" == "13" ]]; then
        codename="trixie"
    fi
    local base_url="https://cloud.debian.org/images/cloud/${codename}/latest"
    local img_file="${img_dir}/${img_name}"
    CLOUD_IMG_FILE="$img_file"
    mkdir -p "$img_dir"
    if [[ -f "$img_file" ]]; then
        info "Cloud-Image vorhanden – prüfe SHA-512 ..."
        local tmp_sums="" expected="" actual=""
        tmp_sums=$(mktemp)
        if wget -qO "$tmp_sums" "${base_url}/SHA512SUMS" 2>/dev/null \
            && expected=$(grep -F " ${img_name}" "$tmp_sums" | awk '{print $1}') \
            && [[ -n "$expected" ]]; then
            actual=$(sha512sum "$img_file" | awk '{print $1}')
            if [[ "$actual" == "$expected" ]]; then
                ok "Cloud-Image verifiziert (SHA-512)"
                rm -f "$tmp_sums"
                return 0
            fi
            warn "SHA-512 weicht ab – lade das Image neu ..."
            rm -f "$img_file"
        fi
        rm -f "$tmp_sums"
    fi
    info "Lade Cloud-Image (${base_url}/${img_name}) ..."
    wget -qO "${img_file}.part" "${base_url}/${img_name}"
    local expected="" actual=""
    expected=$(wget -qO- "${base_url}/SHA512SUMS" | grep -F " ${img_name}" | awk '{print $1}' || true)
    if [[ -z "$expected" ]]; then
        die "SHA-512-Summe für das Cloud-Image nicht gefunden (${base_url}/SHA512SUMS)."
    fi
    actual=$(sha512sum "${img_file}.part" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        die "Cloud-Image-SHA-512 stimmt NICHT:
  erwartet: $expected
  erhalten: $actual
  Download wiederholen oder Mirror prüfen."
    fi
    mv "${img_file}.part" "$img_file"
    ok "Cloud-Image geladen + SHA-512 verifiziert"
}

# ── VM-Helfer: Treiber-Phase mit Reboot-Schleife ───────────────────────────
run_driver_phase_with_reboot() {
    local ip="$1" rc=0
    run_inner_phase "$ip" driver || rc=$?
    if [[ "$GPU_MODE" == "cpu" ]]; then
        return 0
    fi
    # Marker gesetzt? (rc kann 10 sein = "VM rebootet gerade" – SSH ist dann weg)
    if vm_ssh "$ip" "test -f $TAM_DATA_DIR/driver-ok" 2>/dev/null; then
        return 0
    fi
    warn "NVIDIA-Treiber braucht einen VM-Reboot (Phase meldet: bereit für Neustart) ..."
    vm_ssh "$ip" "systemctl reboot" 2>/dev/null || true
    wait_for_vm_down "$VM_ID"
    wait_for_vm_agent "$VM_ID"
    ip=$(get_vm_ip "$VM_ID")
    wait_for_ssh "$ip"
    rc=0
    run_inner_phase "$ip" driver || rc=$?
    if ! vm_ssh "$ip" "test -f $TAM_DATA_DIR/driver-ok" 2>/dev/null; then
        die "NVIDIA-Treiber antwortet auch nach dem VM-Reboot nicht.
  Debug in der VM:  qm guest exec $VM_ID -- lspci -nn | grep -i nvidia
                    qm guest exec $VM_ID -- nvidia-smi
  Passthrough prüfen: qm config $VM_ID | grep hostpci  (IOMMU im BIOS an?)"
    fi
    return 0
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🎥 Installiere TamServe (VM + GPU-Passthrough, Web/API auf Port ${PORT})"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v qm >/dev/null 2>&1; then
        die "qm nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    if ! command -v ssh >/dev/null 2>&1 || ! command -v scp >/dev/null 2>&1; then
        die "ssh/scp nicht gefunden – openssh-client wird benötigt."
    fi

    # GPU zuerst prüfen (bricht VOR der VM-Erzeugung ab, wenn der Host nicht bereit ist)
    resolve_gpu_mode
    if [[ "$VM_MEMORY" -lt 8192 ]]; then
        warn "Wenig RAM (${VM_MEMORY} MB): Torch-Compile + SAM 3 können in Swap laufen – 12288 MB+ empfohlen."
    fi
    if [[ "$VM_DISK" -lt 35 ]]; then
        warn "Kleine Disk (${VM_DISK} GB): PyTorch-CUDA + SAM-3-Gewichte brauchen ~20 GB plus Reserve."
    fi

    # Bereits vorhanden? (Name-Spalte bei `qm list` ist Feld 2)
    local all_ids existing
    all_ids=$(qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" '$2==h {print $1}' | tr '\n' ' ' | sed 's/ $//')
    if [[ -n "$all_ids" ]]; then
        existing=${all_ids%% *}
        if [[ "$all_ids" == *" "* ]]; then
            warn "MEHRERE VMs mit Hostname '$VM_HOSTNAME': $all_ids"
            warn "--force löscht nur $existing – überzählige vorher manuell räumen:"
            warn "  qm stop <ID> && qm destroy <ID> --purge   (für jede doppelte ID)"
        fi
        if $FORCE_RECREATE; then
            warn "VM $existing ($VM_HOSTNAME) existiert – --force: lösche und lege neu an (nächste freie ID)."
            warn "Alle Daten in dieser VM (Kamerakonfiguration, Token) gehen verloren!"
            qm stop "$existing" 2>/dev/null || true
            qm destroy "$existing" --purge
        else
            die "VM $all_ids mit Hostname '$VM_HOSTNAME' existiert bereits.
  Update (dieselbe VM, Daten bleiben):  ${ONE_LINER} --update --id $existing
  Neu aufsetzen (löscht VM, wählt nächste freie ID):  ${ONE_LINER} --force"
        fi
    fi

    # Explizite --id vorab prüfen (IDs sind systemweit eindeutig – qm create
    # würde sonst erst mitten in der Anlage mit kryptischem Fehler sterben)
    if [[ -n "$VM_ID" ]]; then
        local id_taken=false
        if qm list 2>/dev/null | awk '{print $1}' | grep -qx "$VM_ID"; then id_taken=true; fi
        if ! $id_taken && command -v pct >/dev/null 2>&1 && pct list 2>/dev/null | awk '{print $1}' | grep -qx "$VM_ID"; then id_taken=true; fi
        if $id_taken; then
            die "VM-ID $VM_ID ist bereits belegt (qm list / pct list).
  Entweder ohne --id installieren (nächste freie ID ab 200) oder eine freie ID wählen:  ${ONE_LINER} --id 210"
        fi
    fi

    choose_storage
    choose_bridge
    ensure_cloud_image
    local img_file="$CLOUD_IMG_FILE"

    if [[ -z "$VM_ID" ]]; then
        VM_ID=$(find_free_id)
        info "Nächste freie VM-ID: $VM_ID"
    fi
    ensure_ssh_key
    VM_ROOT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
    if [[ -z "$VM_ROOT_PASSWORD" ]]; then
        VM_ROOT_PASSWORD="ts-$(date +%s)"
    fi
    maybe_prompt_hf_token

    # VM anlegen (q35 + PCIe-Passthrough der GPU, falls CUDA-Modus)
    header "🚀 Erzeuge VM $VM_ID ($VM_HOSTNAME)"
    qm create "$VM_ID" \
        --name "$VM_HOSTNAME" \
        --cores "$VM_CORES" \
        --memory "$VM_MEMORY" \
        --cputype host \
        --machine q35 \
        --net0 "virtio,bridge=${VM_BRIDGE},firewall=0" \
        --agent enabled=1 \
        --ostype l26 \
        --vga std \
        --serial0 socket \
        --onboot 1
    ok "VM $VM_ID angelegt"

    # Disk importieren (Referenz aus der Import-Ausgabe nehmen, nicht raten)
    local imported_ref=""
    imported_ref=$(qm importdisk "$VM_ID" "$img_file" "$VM_STORAGE" 2>&1 \
        | grep -oE "unused0:[^ ']+" | head -1 || true)
    if [[ -z "$imported_ref" ]]; then
        die "Disk-Import fehlgeschlagen – keine unused0-Referenz in der Ausgabe von qm importdisk.
  Log oben ansehen (Storage '$VM_STORAGE' vorhanden?)."
    fi
    qm set "$VM_ID" --scsihw virtio-scsi-pci \
        --scsi0 "${imported_ref#unused0:},discard=on,iothread=1"
    qm disk resize "$VM_ID" scsi0 "${VM_DISK}G"

    # GPU-Passthrough: VGA-Funktion (+ Audio-Funktion derselben Karte)
    if [[ "$GPU_MODE" == "cuda" ]]; then
        qm set "$VM_ID" --hostpci0 "${GPU_ADDR},pcie=1"
        ok "GPU-Passthrough: hostpci0 = $GPU_ADDR (pcie)"
        if $GPU_AUDIO && [[ -n "$GPU_AUDIO_ADDR" ]]; then
            qm set "$VM_ID" --hostpci1 "${GPU_AUDIO_ADDR},pcie=1"
            ok "GPU-Audio mit durchgereicht: hostpci1 = $GPU_AUDIO_ADDR (sauberer Reset)"
        fi
    else
        warn "CPU-Modus (--gpu none): keine GPU durchgereicht – tamserve läuft mit --workers cpu (Demo)."
    fi

    # cloud-init: Root + Installer-SSH-Key + DHCP; Boot-Reihenfolge GEQUOTET
    # mit Semikolon (--boot order= schließt nicht gelistete Devices aus)
    qm set "$VM_ID" \
        --ide2 "local:cloudinit" \
        --boot "order=scsi0;ide2" \
        --ciuser root \
        --cipassword "$VM_ROOT_PASSWORD" \
        --sshkeys "${SSH_KEY}.pub" \
        --ipconfig0 "ip=${VM_IP}${VM_GATEWAY:+,gateway=${VM_GATEWAY}}"
    ok "Cloud-Init konfiguriert (root + SSH-Key, ${VM_DISK} GB Disk)"

    qm start "$VM_ID"
    ok "VM $VM_ID gestartet"

    wait_for_vm_agent "$VM_ID"
    local vm_ip=""
    vm_ip=$(get_vm_ip "$VM_ID")

    wait_for_ssh "$vm_ip"
    verify_vm_dns "$vm_ip"

    # Zwei Phasen: erst Treiber (ggf. VM-Reboot), dann App
    run_driver_phase_with_reboot "$vm_ip"
    vm_ip=$(get_vm_ip "$VM_ID")
    local arc=0
    run_inner_phase "$vm_ip" app || arc=$?
    if [[ "$arc" -ne 0 ]]; then
        die "App-Phase fehlgeschlagen (Exit $arc). Details: VM-Log /var/log/tamserve-setup.log
  Debug: qm guest exec $VM_ID -- tail -n 60 /var/log/tamserve-setup.log"
    fi

    verify_installation "$vm_ip"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update TamServe (Treiber prüfen + tamserve erneuern, Kameras/Token bleiben)"

    local vm_id=""
    if [[ -n "$VM_ID" ]]; then
        vm_id="$VM_ID"
    else
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        die "Keine VM mit Hostname '$VM_HOSTNAME' gefunden.
  Erst installieren:  ${ONE_LINER}"
    fi
    VM_ID="$vm_id"
    ensure_ssh_key

    # GPU-Modus aus der bestehenden VM-Config lesen (hostpci vorhanden?)
    local cfg=""
    cfg=$(qm config "$VM_ID" 2>/dev/null || true)
    if printf '%s' "$cfg" | grep -q 'hostpci'; then
        GPU_MODE="cuda"
    else
        GPU_MODE="cpu"
    fi
    if [[ "$GPU_MODE_OPT" == "none" ]]; then
        GPU_MODE="cpu"
    elif [[ "$GPU_MODE_OPT" != "auto" ]]; then
        # Explizite --gpu auf Update: Passthrough an der VM (neu) setzen
        GPU_ADDR=$(normalize_pci_addr "$GPU_MODE_OPT")
        GPU_MODE="cuda"
        qm set "$VM_ID" --hostpci0 "${GPU_ADDR},pcie=1"
        ok "Passthrough gesetzt: hostpci0 = $GPU_ADDR (VM ggf. neu starten)"
    fi

    ensure_vm_running "$VM_ID"
    local vm_ip=""
    vm_ip=$(get_vm_ip "$VM_ID")
    if [[ -z "$vm_ip" ]]; then
        die "VM $VM_ID hat keine IP (Guest-Agent?).
  Debug: qm guest exec $VM_ID -- hostname -I"
    fi
    wait_for_ssh "$vm_ip"
    verify_vm_dns "$vm_ip"
    maybe_prompt_hf_token

    if [[ "$GPU_MODE" == "cuda" ]] && ! vm_ssh "$vm_ip" "test -f $TAM_DATA_DIR/driver-ok" 2>/dev/null; then
        run_driver_phase_with_reboot "$vm_ip"
        vm_ip=$(get_vm_ip "$VM_ID")
    fi
    local arc=0
    run_inner_phase "$vm_ip" app || arc=$?
    if [[ "$arc" -ne 0 ]]; then
        die "Update fehlgeschlagen (Exit $arc). Details: qm guest exec $VM_ID -- tail -n 60 /var/log/tamserve-setup.log"
    fi

    verify_installation "$vm_ip"
    ok "Update abgeschlossen – Kamerakonfiguration und Token blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere TamServe"

    local vm_id=""
    if [[ -n "$VM_ID" ]]; then
        vm_id="$VM_ID"
    else
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Hostname '$VM_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    VM_ID="$vm_id"

    warn "VM $vm_id ($VM_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "Darin: Kamerakonfiguration (inkl. RTSP-Passwörter), Token und Modell-Caches!"
    warn "Die Host-Vorbereitung (vfio/IOMMU aus --prepare-host) bleibt bestehen –"
    warn "zum Rückgängig-Machen siehe README → Deinstallieren."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer </dev/tty 2>/dev/null; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.
  Erzwingen:  ${ONE_LINER} --uninstall --yes --id $vm_id"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    qm stop "$vm_id" 2>/dev/null || true
    qm destroy "$vm_id" --purge
    ok "VM $vm_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status TamServe"

    local vm_id=""
    if [[ -n "$VM_ID" ]]; then
        vm_id="$VM_ID"
    else
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Hostname '$VM_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    VM_ID="$vm_id"
    ensure_ssh_key

    qm list 2>/dev/null | awk -v id="$vm_id" '$1==id {print "VM:         " $1 " – " $2 " – " $3 " – " $4 " MB RAM – uptime " $5 " min"}'
    # --status startet eine gestoppte VM NICHT – nur melden.
    if ! qm status "$vm_id" 2>/dev/null | grep -q "status: running"; then
        warn "VM ist gestoppt – Web-UI nicht erreichbar."
        info "Starten:  qm start $vm_id   |   Update inkl. Start:  ${ONE_LINER} --update --id $vm_id"
        return 0
    fi

    local ip=""
    ip=$(get_vm_ip "$vm_id")
    if [[ -z "$ip" ]]; then
        warn "VM hat keine IP (läuft der Guest-Agent?)."
        return 0
    fi

    if vm_ssh "$ip" "systemctl is-active --quiet tamserve.service" 2>/dev/null; then
        ok "Service:   tamserve.service läuft"
    else
        err "Service:   tamserve.service läuft NICHT"
        info "Logs:      qm guest exec $vm_id -- journalctl -u tamserve -e --no-pager | tail -30"
    fi

    local gpu_line=""
    gpu_line=$(vm_ssh "$ip" "nvidia-smi --query-gpu=name --format=csv,noheader" 2>/dev/null | head -1 || true)
    if [[ -n "$gpu_line" ]]; then
        echo "GPU:       $gpu_line"
    else
        echo "GPU:       keine (CPU-Modus oder Treiberproblem – nvidia-smi leer)"
    fi

    read_api_token "$ip"
    check_hf_active "$ip"
    if $HF_ACTIVE; then
        ok "SAM-3-Login: aktiv (HF_TOKEN gesetzt)"
    else
        warn "SAM-3-Login: fehlt (Namenssuche aus) – Nachtragen: ${ONE_LINER} --update --hf-token-file /root/hf-token.txt"
    fi

    local code=""
    if [[ -n "$API_TOKEN" ]]; then
        code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 8 -H "Authorization: Bearer $API_TOKEN" "http://${ip}:${PORT}/api/cameras" || true)
        if [[ "$code" == "200" ]]; then
            ok "Web-UI:    http://${ip}:${PORT}/?token=${API_TOKEN}"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von http://${ip}:${PORT}/ (ohne Token nur 127.0.0.1)"
        fi
    else
        warn "Web-UI:    http://${ip}:${PORT}/ (API-Token konnte nicht gelesen werden)"
        code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 8 "http://${ip}:${PORT}/api/cameras" || true)
        warn "API ohne Token: HTTP ${code:-unbekannt} (401 ist bei gesetztem Token normal)"
    fi
    return 0
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $PREPARE_HOST; then
    do_prepare_host
elif $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
