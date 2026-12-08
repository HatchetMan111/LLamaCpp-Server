#!/usr/bin/env bash
# =============================================================================
#  🦙 LlamaCpp – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/LLamaCpp-Server
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  llama.cpp (https://github.com/ggml-org/llama.cpp, MIT): llama-server als
#  reine CPU-Inferenz + eigene React/Vite-Verwaltungs-UI (Chat, Modelle,
#  System, API) auf Port 9931. Alles bleibt lokal – keine Cloud, kein API-Key.
#
#  Zwei Dienste im Container:
#    • llama-server      (127.0.0.1:18080, systemd) – OpenAI-kompatible API
#    • llamacpp-manager  (0.0.0.0:9931,   systemd) – React-UI + Proxy + Modelle
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LLamaCpp-Server/main/install/llamacpp.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 8192 --model https://…/Qwen3-4B-Q4_K_M.gguf
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="llamacpp"
REPO_OWNER="HatchetMan111"
REPO_REPO="LLamaCpp-Server"
REPO_BRANCH="main"
REPO_TARBALL_URL="https://codeload.github.com/${REPO_OWNER}/${REPO_REPO}/tar.gz/refs/heads/${REPO_BRANCH}"

APP_DIR="/opt/llamacpp"             # bin/, models/, manager/, venv/, web-dist/
# Konfig-Ordner ist überschreibbar, damit der Mock-Harness (unshare) ihn in
# einen schreibbaren Pfad legen kann – produktiv bleibt /etc/llamacpp.
CONFIG_DIR="${LLAMACPP_CONFIG_DIR:-/etc/llamacpp}"
WEB_DIR="${APP_DIR}/web-dist"
MANAGER_DIR="${APP_DIR}/manager"
VENV_DIR="${APP_DIR}/venv"
BIN_DIR="${APP_DIR}/bin"
MODELS_DIR="${APP_DIR}/models"
ENV_FILE="${CONFIG_DIR}/llama-server.env"
# Log des In-Container-Setups (im CT); im Harness umbiegbar.
INNER_LOG="${LLAMACPP_INNER_LOG:-/var/log/llamacpp-setup.log}"
# Zielordner für die systemd-Units (im CT /etc/systemd/system).
SYSTEMD_DIR="${LLAMACPP_SYSTEMD_DIR:-/etc/systemd/system}"

CT_ID=""                            # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="llamacpp"
DEFAULT_STORAGE=""                  # leer = automatisch (Rangliste in choose_storage)
CT_ROOTFS=20                        # GB – Modelle (~1–5 GB) + venv + Luft
CT_CORES=4                          # vCPUs – CPU-Inferenz skaliert mit Kernen
CT_MEMORY=4096                      # MB – 1,7B-Modell + Kontext + Manager
CT_SWAP=1024                        # MB
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""                       # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""                      # leer = automatisch generieren
CT_SSHKEY=""                        # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""                     # aufgelöste Key-Datei für pct create

UI_PORT=9931                        # nach außen: React-UI + API-Proxy
LLAMA_PORT=18080                    # llama-server, NUR 127.0.0.1 im CT
CTX_SIZE=8192                       # Token-Fenster
THREADS=""                          # leer = CT_CORES

LLAMA_TAG=""                        # leer = neuestes b-Release via GitHub-API
LLAMA_TAG_FALLBACK="b13074"         # geprüftes Release (ubuntu-x64/arm64)
LLAMA_RELEASES_API="https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10"

MODEL_URL_DEFAULT="https://huggingface.co/ggml-org/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf"
MODEL_URL="$MODEL_URL_DEFAULT"
MODEL_NAME=""                       # leer = aus MODEL_URL ableiten
SKIP_MODEL=false                    # --no-model: kein Download, nur UI
MANAGER_REF="main"                  # Quelle der Manager-UI (Branch, dist ist committed)

UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Fertiger Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar.
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LLamaCpp-Server/main/install/llamacpp.sh)"'

# Host-Architektur bestimmt Template- UND llama.cpp-Binary-Auswahl.
# Ohne diesen Filter wählt `sort -rV` auf amd64-Hosts das arm64-Template,
# `pct create --start` meldet dann Exit 0, der CT bleibt aber stehen.
RAW_ARCH="$(uname -m 2>/dev/null || echo x86_64)"
HOST_ARCH=""; LLAMA_ASSET_ARCH=""
case "$RAW_ARCH" in
    x86_64)          HOST_ARCH="amd64"; LLAMA_ASSET_ARCH="x64" ;;
    aarch64|arm64)   HOST_ARCH="arm64"; LLAMA_ASSET_ARCH="arm64" ;;
    *)               HOST_ARCH="";      LLAMA_ASSET_ARCH="" ;;
esac

# ── Farben & Logging ───────────────────────────────────────────────────────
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
TEE_PID=$!

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den Exit-Status des Scripts.
    local rc=$?
    # tee-Puffer leeren: FDs schließen, DANN auf tee warten (Grube 58:
    # umgekehrt blockiert es ewig). Ohne das fehlen die letzten Zeilen.
    if [[ -n "${TEE_PID:-}" ]]; then
        exec 1>&- 2>&-
        wait "$TEE_PID" 2>/dev/null || true
    fi
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    return "$rc"
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 25 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + llama-server + Manager):"
        pct exec "$CT_ID" -- sh -c "
            tail -n 40 '${INNER_LOG}' 2>/dev/null
            echo '--- journalctl -u llama-server (letzte Zeilen) ---'
            journalctl -u llama-server --no-pager 2>/dev/null | tail -n 30
            echo '--- journalctl -u llamacpp-manager (letzte Zeilen) ---'
            journalctl -u llamacpp-manager --no-pager 2>/dev/null | tail -n 20
        " 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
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
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

ct_exists() {
    pct status "$1" &>/dev/null
}

find_ct_id_by_hostname() {
    # `pct list`-Spalten variieren (Lock-Spalte oft leer) → Name ist IMMER das
    # letzte Feld. Zusätzlich Fallback über die CT-Config, weil $NF auf
    # manchen Hosts nicht greift.
    local id=""
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)
    if [[ -n "$id" ]]; then
        echo "$id"
        return 0
    fi
    local candidate
    for candidate in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
        if pct config "$candidate" 2>/dev/null | grep -qx "hostname: ${CT_HOSTNAME}"; then
            echo "$candidate"
            return 0
        fi
    done
    return 0
}

get_ct_ip() {
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    # || true INNERHALB der Substitution: unter pipefail killt sonst ein
    # pct-exec-Fehlschlag die ganze Zuweisung.
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_started() {
    # `pct create --start` bzw. `pct start` können Exit 0 liefern, obwohl der
    # Spawn scheitert (falsches Template-Arch, kein Platz). Deshalb aktiv pollen.
    local id="$1" i state=""
    for i in $(seq 1 15); do
        state=$(pct status "$id" 2>/dev/null || true)
        if [[ "$state" == *"running"* ]]; then
            return 0
        fi
        sleep 1
    done
    err "Container $id läuft nach dem Start nicht (Status: ${state:-unbekannt})."
    if [[ -z "$HOST_ARCH" ]]; then
        err "Host-Architektur konnte nicht bestimmt werden (uname -m: $RAW_ARCH) – Template-Arch prüfen."
    else
        err "Erwartete Template-Arch: ${HOST_ARCH}. Prüfe: pveam list | grep debian-13"
    fi
    err "Diagnose: pct config $id | head -20"
    err "Aufräumen:  pct destroy $id --purge"
    return 1
}

verify_ct_dns() {
    # IP allein reicht nicht – Downloads brauchen Namensauflösung. EIN Erfolg
    # ist bei flaky DNS zu wenig: 3 Erfolge in Folge verlangen.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 15 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    # Inhalt per stdin -> keine Quote-/Escaping-Gruben mit Sonderzeichen
    printf 'nameserver %s\n' $ns_list | pct exec "$id" -- sh -c 'cat > /etc/resolv.conf' 
    # dhclient-Hook: verhindert das Überschreiben bei Lease-Erneuerung.
    # Inhalt per stdin – ein printf-Format-String mit "{ :; }" zerbricht sonst.
    printf 'make_resolv_conf() { :; }\n' | pct exec "$id" -- sh -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && cat > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    ok_count=0
    for _ in $(seq 1 3); do
        if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
        else
            ok_count=0
        fi
        sleep 1
    done
    if [[ $ok_count -ge 3 ]]; then
        ok "DNS-Fallback aktiv – Auflösung funktioniert (3x bestätigt)"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # pct exec auf einem GESTOPPTEN CT → Exit 255, unter pipefail zeigt die
    # ERR-Kette dann den letzten Pipeline-Befehl als Täter (kryptisch).
    local ct_id="$1" state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.
  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    verify_ct_started "$ct_id" || die "Container $ct_id startet nicht (siehe oben)."
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Storage-Wahl (Thin-Pools zuerst) ───────────────────────────────────────
# `pvesm status` unterscheidet sich zwischen PVE-Versionen:
#   PVE 8: "157.00 GiB"
#   PVE 9: "157.00 GiB  7.64"   (zusätzliche %-Spalte am Ende)
#   alt:   Bytes als eine Zahl
# Deshalb von HINTEN lesen. LC_ALL=C für jeden awk/sort-Schritt, sonst kommt
# "145,0" heraus und der Zahlenvergleich scheitert.
storage_table() {
    local raw
    raw="$(pvesm status --content rootdir 2>/dev/null || true)"
    [[ -n "$raw" ]] || return 0
    LC_ALL=C awk '
        function to_gb(v,  u, n) {
            n = v + 0
            u = v
            gsub(/[0-9.,]/, "", u)
            u = toupper(u)
            if (u == "") return n / 1073741824
            if (u ~ /^K/) return n / 1048576
            if (u ~ /^M/) return n / 1024
            if (u ~ /^G/) return n
            if (u ~ /^T/) return n * 1024
            if (u ~ /^P/) return n / 1048576
            return n / 1073741824
        }
        NR == 1 { next }
        NF >= 3 && $3 == "active" {
            nf = NF
            if ($(NF - 1) ~ /^[KMGTPE]i?B?$/ && $NF ~ /^[0-9]+([.,][0-9]+)?$/) {
                nf = NF - 1
            }
            unit = $nf
            if (unit ~ /^[KMGTPE]i?B?$/) {
                v = $(nf - 1) unit
            } else {
                v = unit
                sub(/[^0-9.,KMGTPEiB]+$/, "", v)
            }
            printf "%s %s %.1f\n", $1, $2, to_gb(v)
        }
    ' <<<"$raw"
}

# Gibt "Name|Typ|VerfuegbarGB" des gewählten Storages zurück.
choose_storage() {
    local table="$1"
    if [[ -n "${DEFAULT_STORAGE:-}" ]]; then
        if awk -v w="$DEFAULT_STORAGE" '$1 == w { print $1 "|" $2 "|" $3; found = 1 } END { exit !found }' <<<"$table"; then
            return 0
        fi
        err "Storage '$DEFAULT_STORAGE' ist nicht aktiv oder unterstützt keine Container-Disks (Content 'rootdir')."
        err "Verfügbar sind:"
        if [[ -n "$table" ]]; then
            LC_ALL=C awk '{ printf "    %s (%s, %.1f GB frei)\n", $1, $2, $3 }' <<<"$table" >&2
        else
            err "    (keine – pvesm status prüfen)"
        fi
        return 1
    fi
    [[ -n "$table" ]] || return 1
    # Rangliste: 1 lvmthin · 2 zfspool · 3 lvm · 4 zfs · 5 dir (nicht "local")
    #            6 dir "local" (Host-Root-Platte) · 7 sonst.
    # Zu wenig Platz → hinten an. Gleicher Rang: größter freier Platz gewinnt.
    LC_ALL=C awk -v need="$CT_ROOTFS" '
        function rank(name, type) {
            if (type == "lvmthin") return 1
            if (type == "zfspool") return 2
            if (type == "lvm") return 3
            if (type == "zfs") return 4
            if (type == "dir" && name != "local") return 5
            if (type == "dir") return 6
            return 7
        }
        NF < 3 { next }
        $1 == "Name" { next }
        { r = rank($1, $2); if ($3 < need + 1) r += 100; printf "%d %.1f %s|%s|%s\n", r, -$3, $1, $2, $3 }
    ' <<<"$table" | LC_ALL=C sort -k1,1n -k2,2n | awk 'NR == 1 { sub(/^[^ ]+ [^ ]+ /, ""); print }'
}

# Templates liegen NICHT auf dem rootfs-Storage (LVM-Thin kann keine vztmpl
# halten → "lvm name 'vztmpl/…' contains illegal characters"). Separat suchen.
template_storages() {
    local raw
    raw="$(pvesm status --content vztmpl 2>/dev/null || true)"
    [[ -n "$raw" ]] || return 0
    awk 'NR == 1 { next } NF >= 3 && $3 == "active" { print $1 }' <<<"$raw"
}

pick_template_storage() {
    local list first=""
    list="$(template_storages)"
    [[ -n "$list" ]] || return 1
    while IFS= read -r st; do
        [[ -n "$st" ]] || continue
        [[ -z "$first" ]] && first="$st"
        if [[ "$st" == "local" ]]; then
            echo "local"
            return 0
        fi
    done <<<"$list"
    echo "$first"
}

template_pattern() { echo "debian-13-standard[_0-9.-]*_${1}\.tar\.zst"; }

provide_template() {
    local arch="$1" pattern name st
    pattern="$(template_pattern "$arch")"
    # `pveam list` druckt NAME + SIZE → Dateinamen per grep -oE holen,
    # `awk '{print $NF}'` liefert sonst "123.93MB".
    while IFS= read -r st; do
        [[ -n "$st" ]] || continue
        name="$(pveam list "$st" 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
        if [[ -n "$name" ]]; then
            echo "${st}:vztmpl/${name}"
            return 0
        fi
    done <<<"$(template_storages)"
    local tpl_store
    tpl_store="$(pick_template_storage || true)"
    if [[ -z "$tpl_store" ]]; then
        err "Kein Storage mit Content 'vztmpl' gefunden – Templates können nirgends liegen."
        err "Verfügbare Storages:"
        pvesm status 2>/dev/null | sed 's/^/    /' >&2 || true
        return 1
    fi
    info "Kein Debian-13-Template (${arch}) vorhanden – lade es nach ${tpl_store} ..." >&2
    name="$(pveam available 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
    if [[ -z "$name" ]]; then
        err "Kein passendes Debian-13-Template in der pveam-Liste (Arch ${arch})."
        err "Manuell prüfen: pveam update && pveam available | grep debian-13"
        return 1
    fi
    if ! pveam download "$tpl_store" "$name" >&2; then
        err "pveam download ${tpl_store} ${name} fehlgeschlagen."
        return 1
    fi
    echo "${tpl_store}:vztmpl/${name}"
}

# ── llama.cpp-Release ──────────────────────────────────────────────────────
resolve_llama_tag() {
    # Der `latest`-Endpoint liefert seit v1.0.0 nur einen Metadaten-Eintrag
    # ohne Binaries → die Release-Liste lesen und das neueste b-Release nehmen.
    if [[ -n "$LLAMA_TAG" ]]; then
        echo "$LLAMA_TAG"
        return 0
    fi
    local tag=""
    tag=$(curl -s --max-time 15 "$LLAMA_RELEASES_API" 2>/dev/null \
          | grep -o '"tag_name": *"b[0-9]\+"' | head -1 | grep -o 'b[0-9]\+' || true)
    if [[ -z "$tag" ]]; then
        tag="$LLAMA_TAG_FALLBACK"
    fi
    echo "$tag"
}

llama_asset_url() {
    local tag="$1" arch="$2"
    echo "https://github.com/ggml-org/llama.cpp/releases/download/${tag}/llama-${tag}-bin-ubuntu-${arch}.tar.gz"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)              i=$((i+1)) ;;   # Argumenttrenner (bash -c … -- --update)
            --id)            CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)      CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)       DEFAULT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)        CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)         CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)        CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)          CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)        CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)            CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)       CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)      CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)        CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)          UI_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --llama-port)    LLAMA_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ctx)           CTX_SIZE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --threads)       THREADS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --model)         MODEL_URL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --model-name)    MODEL_NAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-model)      SKIP_MODEL=true; i=$((i+1)) ;;
            --llama-tag)     LLAMA_TAG="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)         FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)        ASSUME_YES=true; i=$((i+1)) ;;
            --update)        UPDATE=true; i=$((i+1)) ;;
            --uninstall)     UNINSTALL=true; i=$((i+1)) ;;
            --status)        STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)         set -x; i=$((i+1)) ;;
            --help|-h)       print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (–help zeigt alle Optionen)" ;;
        esac
    done
    # Ports landen direkt in systemd-Units bzw. im Manager → hart prüfen.
    local p
    for p in "$UI_PORT" "$LLAMA_PORT"; do
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [[ "$p" -lt 1 || "$p" -gt 65535 ]]; then
            die "Ungültiger Port: '$p' (1–65535 erwartet)"
        fi
    done
    if [[ "$UI_PORT" == "$LLAMA_PORT" ]]; then
        die "UI-Port und llama-Port müssen unterschiedlich sein (--port vs. --llama-port)."
    fi
    if ! [[ "$CTX_SIZE" =~ ^[0-9]+$ ]] || [[ "$CTX_SIZE" -lt 512 ]]; then
        die "Ungültiger Kontext: '$CTX_SIZE' (>= 512 erwartet, z. B. --ctx 8192)"
    fi
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
        die "Ungültige CT-ID: '$CT_ID' (Zahl erwartet, z. B. --id 210)"
    fi
    if [[ -n "$THREADS" ]] && ! [[ "$THREADS" =~ ^[0-9]+$ ]]; then
        die "Ungültige Thread-Zahl: '$THREADS'"
    fi
    if [[ -z "$MODEL_NAME" ]]; then
        MODEL_NAME="$(basename "${MODEL_URL%%\?*}" 2>/dev/null || echo "modell.gguf")"
    fi
    if [[ "$MODEL_NAME" != *.gguf ]]; then
        MODEL_NAME="${MODEL_NAME}.gguf"
    fi
}

print_help() {
    cat <<'EOF'
🦙 LlamaCpp – Proxmox-Installer (llama.cpp als lokaler OpenAI-kompatibler Server)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LLamaCpp-Server/main/install/llamacpp.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID          Container-ID (Default: nächste freie ab 200)
  --hostname NAME  Container-Hostname (Default: llamacpp)
  --storage NAME   Storage für rootfs (Default: automatisch, Thin-Pool zuerst)
  --rootfs GB      Disk-Größe (Default: 20 – Modelle brauchen Platz)
  --cores N        vCPUs (Default: 4 – CPU-Inferenz skaliert mit Kernen)
  --memory MB      RAM (Default: 4096; --memory 8192 für 4B-Modelle)
  --swap MB        Swap (Default: 1024)
  --bridge BR      Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR        Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW     Gateway für statische IP
  --password PW    Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD    Public-Key-Datei oder URL – ssh-Key-Login als root im CT
  --port PORT      Web-UI/API-Port im LAN (Default: 9931)
  --llama-port P   Interner llama-server-Port, nur 127.0.0.1 (Default: 18080)
  --ctx N          Token-Fenster (Default: 8192; mehr = mehr RAM)
  --threads N      Inferenz-Threads (Default: Anzahl vCPUs)
  --model URL      GGUF-Datei von HuggingFace (Default: Qwen3 1.7B Q4_K_M)
  --model-name N   Dateiname im Container (Default: aus der URL)
  --no-model       Kein Modell herunterladen – Modelle später über die UI
  --llama-tag TAG  llama.cpp-Release pinnen, z. B. b13074 (Default: neuestes b)
  --force          Vorhandenen Container mit gleichem Hostname ersetzen
  --yes / -y       Rückfragen überspringen
  --update         App + UI im bestehenden Container aktualisieren (Modelle bleiben)
  --uninstall      Container stoppen und löschen
  --status         Status anzeigen
  --debug          Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script
# expandiert. Alle Werte kommen als Umgebungsvariablen via `pct exec -- env`.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# LlamaCpp In-Container-Setup (idempotent – Update & Re-Run-safe)
# env: APP_DIR WEB_DIR MANAGER_DIR VENV_DIR BIN_DIR MODELS_DIR ENV_FILE
#      UI_PORT LLAMA_PORT CTX_SIZE THREADS MODEL_URL MODEL_NAME SKIP_MODEL
#      LLAMA_URL LLAMA_TAG HOST_ARCH LLAMA_ASSET_ARCH
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # kein Perl-/Locale-Warning-Dauerfeuer im frischen Debian

err(){ echo "✘ $1" >&2; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${WEB_DIR:?WEB_DIR fehlt (env)}"
: "${MANAGER_DIR:?MANAGER_DIR fehlt (env)}"
: "${VENV_DIR:?VENV_DIR fehlt (env)}"
: "${BIN_DIR:?BIN_DIR fehlt (env)}"
: "${MODELS_DIR:?MODELS_DIR fehlt (env)}"
: "${ENV_FILE:?ENV_FILE fehlt (env)}"
: "${UI_PORT:?UI_PORT fehlt (env)}"
: "${LLAMA_PORT:?LLAMA_PORT fehlt (env)}"
: "${CTX_SIZE:?CTX_SIZE fehlt (env)}"
: "${MODEL_NAME:?MODEL_NAME fehlt (env)}"
: "${LLAMA_URL:?LLAMA_URL fehlt (env)}"
: "${LLAMA_TAG:?LLAMA_TAG fehlt (env)}"
: "${MODEL_URL-}"        # darf leer sein (--no-model)
: "${SKIP_MODEL:-false}"
: "${SYSTEMD_DIR:?SYSTEMD_DIR fehlt (env)}"
: "${INNER_LOG:?INNER_LOG fehlt (env)}"

# Reihenfolge wichtig: curl ist im nackten Debian-Template NICHT vorhanden –
# erst Pakete, dann Downloads (sonst Exit 127).
echo ">>> Basis-Pakete (curl, ca-certificates, python3, venv, tar) ..."
apt-get update -qq
# libgomp1: llama.cpp linkt gegen OpenMP (libgomp.so.1) — im nackten
# Debian-13-Template ist es NICHT enthalten ("llama-server startet nicht").
apt-get install -y -qq --no-install-recommends \
    curl ca-certificates tar python3 python3-venv python3-pip procps \
    libgomp1 libstdc++6

command -v curl >/dev/null || die "curl fehlt nach apt-Installation"
command -v python3 >/dev/null || die "python3 fehlt nach apt-Installation"

echo ">>> Verzeichnisse ..."
# Reste eines abgebrochenen Laufs können als DATEI statt Verzeichnis vorliegen
# (Live-Fund CT 203: `pct push` mit Verzeichnis-Quelle erzeugte Dateien) →
# vor dem Anlegen wegräumen, sonst stirbt mkdir -p mit "File exists".
for d in "$APP_DIR" "$BIN_DIR" "$MODELS_DIR" "$WEB_DIR" "$MANAGER_DIR" "$(dirname "$ENV_FILE")"; do
    if [ -e "$d" ] && [ ! -d "$d" ]; then
        echo ">>> Entferne Datei-Rest anstelle von $d"
        rm -f "$d"
    fi
    mkdir -p "$d" || die "Verzeichnis $d konnte nicht angelegt werden."
done

# ── llama.cpp-Binary ──────────────────────────────────────────────────────
if [[ -x "$BIN_DIR/llama-server" ]]; then
    echo ">>> llama.cpp bereits vorhanden: $("$BIN_DIR/llama-server" --version 2>/dev/null | head -1 || echo "$LLAMA_TAG")"
else
    echo ">>> llama.cpp-Release ${LLAMA_TAG} laden ($LLAMA_URL) ..."
    TMP_TGZ="$(mktemp)"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 "$LLAMA_URL" -o "$TMP_TGZ" \
        || die "Download fehlgeschlagen: $LLAMA_URL"
    tar -xzf "$TMP_TGZ" -C "$BIN_DIR" --strip-components=1 || die "Entpacken fehlgeschlagen ($TMP_TGZ)"
    rm -f "$TMP_TGZ"
    chmod +x "$BIN_DIR/llama-server"
    [[ -x "$BIN_DIR/llama-server" ]] || die "llama-server nach Entpacken nicht ausführbar"
fi
# Startfähigkeit prüfen UND bei Fehlschlag die echte Ursache zeigen
# (nie nur "startet nicht" – die Ausgabe + ldd sind der eigentliche Hinweis).
VERSION_OUT="$(LD_LIBRARY_PATH="$BIN_DIR" "$BIN_DIR/llama-server" --version 2>&1 || true)"
if ! grep -q "^version:" <<<"$VERSION_OUT"; then
    err "llama-server startet nicht. Ausgabe:"
    printf '%s\n' "$VERSION_OUT" | sed 's/^/    /' >&2
    err "Fehlende Bibliotheken (ldd):"
    LD_LIBRARY_PATH="$BIN_DIR" ldd "$BIN_DIR/llama-server" 2>&1 | grep -E "not found|=> not found" | sed 's/^/    /' >&2 || true
    err "Installiertes Release: ${LLAMA_TAG} (${LLAMA_ASSET_ARCH}), glibc: $(ldd --version 2>/dev/null | head -1)"
    die "llama.cpp-Binary ist nicht lauffähig – Pakete/Release prüfen (libgomp1, libstdc++6, glibc)."
fi
echo ">>> llama.cpp bereit: $(head -1 <<<"$VERSION_OUT")"

# ── GGUF-Modell ───────────────────────────────────────────────────────────
GGUF_FILE="$MODELS_DIR/$MODEL_NAME"
if [[ "$SKIP_MODEL" == "true" ]]; then
    echo ">>> Modell-Download übersprungen (--no-model)"
elif [[ -f "$GGUF_FILE" && "$(stat -c%s "$GGUF_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]]; then
    echo ">>> GGUF bereits vorhanden: $GGUF_FILE ($(du -h "$GGUF_FILE" | cut -f1))"
else
    echo ">>> GGUF-Modell laden ($MODEL_NAME) ..."
    echo "    Quelle: $MODEL_URL"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 "$MODEL_URL" -o "${GGUF_FILE}.part" \
        || die "Modell-Download fehlgeschlagen: $MODEL_URL"
    SIZE="$(stat -c%s "${GGUF_FILE}.part" 2>/dev/null || echo 0)"
    if [[ "$SIZE" -lt 1048576 ]]; then
        rm -f "${GGUF_FILE}.part"
        die "Download zu klein (${SIZE} Bytes) – vermutlich eine Fehlerseite statt GGUF."
    fi
    mv -f "${GGUF_FILE}.part" "$GGUF_FILE"
    echo ">>> GGUF geladen: $(du -h "$GGUF_FILE" | cut -f1)"
fi

# ── Manager (FastAPI) ─────────────────────────────────────────────────────
echo ">>> Python-venv + Abhängigkeiten ..."
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
    python3 -m venv "$VENV_DIR" || die "venv-Erstellung fehlgeschlagen (python3-venv installiert?)"
fi
"$VENV_DIR/bin/pip" install --quiet --upgrade pip >/dev/null 2>&1 || true
"$VENV_DIR/bin/pip" install --quiet -r "$MANAGER_DIR/requirements.txt" \
    || die "pip-Installation fehlgeschlagen (Fehler oben lesen)."
[[ -x "$VENV_DIR/bin/uvicorn" ]] || die "uvicorn fehlt im venv nach pip-Installation"

echo ">>> Manager-Code + Web-UI übernehmen ..."
if [[ ! -f "$MANAGER_DIR/app.py" ]]; then
    die "Manager-Code fehlt ($MANAGER_DIR/app.py) – pct push im Host-Script prüfen."
fi
if [[ ! -f "$WEB_DIR/index.html" ]]; then
    die "Web-UI fehlt ($WEB_DIR/index.html) – dist im Repo vorhanden?"
fi

# ── Konfiguration ─────────────────────────────────────────────────────────
THREADS_EFF="${THREADS:-$(nproc)}"
ENV_TMP="$(mktemp)"
cat > "$ENV_TMP" <<ENVEOF
# LLamaCpp-Server – vom Installer erzeugt (Modellwechsel über die UI)
MODEL_FILE=${GGUF_FILE}
MODEL_NAME=${MODEL_NAME%.gguf}
CTX=${CTX_SIZE}
THREADS=${THREADS_EFF}
LLAMA_HOST=127.0.0.1
LLAMA_PORT=${LLAMA_PORT}
ENVEOF
install -m 0644 "$ENV_TMP" "$ENV_FILE"
rm -f "$ENV_TMP"
echo ">>> Konfig: $ENV_FILE"

# ── systemd-Units ─────────────────────────────────────────────────────────
echo ">>> systemd-Units schreiben nach $SYSTEMD_DIR ..."
mkdir -p "$SYSTEMD_DIR"
LLAMA_UNIT_FILE="$SYSTEMD_DIR/llama-server.service"
MGR_UNIT_FILE="$SYSTEMD_DIR/llamacpp-manager.service"
cat > "$LLAMA_UNIT_FILE" <<UNITEOF
[Unit]
Description=llama.cpp Server – lokale LLM-Inferenz (CPU)
Documentation=https://github.com/ggml-org/llama.cpp
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
WorkingDirectory=${APP_DIR}
Environment=LD_LIBRARY_PATH=${BIN_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${BIN_DIR}/llama-server --host 127.0.0.1 --port ${LLAMA_PORT} -m \${MODEL_FILE} --ctx-size \${CTX} -t \${THREADS}
Restart=always
RestartSec=5
TimeoutStartSec=300
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
UNITEOF

cat > "$MGR_UNIT_FILE" <<UNITEOF
[Unit]
Description=llama.cpp Manager – Web-UI + Modellverwaltung + API-Proxy
Documentation=https://github.com/HatchetMan111/LLamaCpp-Server
Wants=network-online.target llama-server.service
After=network-online.target llama-server.service

[Service]
Type=simple
WorkingDirectory=${MANAGER_DIR}
Environment=LLAMACPP_APP_DIR=${APP_DIR}
Environment=LLAMACPP_MODELS_DIR=${MODELS_DIR}
Environment=LLAMACPP_WEB_DIR=${WEB_DIR}
Environment=LLAMACPP_BIN_DIR=${BIN_DIR}
Environment=LLAMACPP_CONFIG_DIR=$(dirname "$ENV_FILE")
Environment=LLAMACPP_ENV_FILE=${ENV_FILE}
Environment=LLAMACPP_LLAMA_PORT=${LLAMA_PORT}
Environment=LLAMACPP_CTX=${CTX_SIZE}
ExecStart=${VENV_DIR}/bin/uvicorn app:app --host 0.0.0.0 --port ${UI_PORT}
Restart=always
RestartSec=3
TimeoutStartSec=60

[Install]
WantedBy=multi-user.target
UNITEOF

systemctl daemon-reload
systemctl enable llamacpp-manager >/dev/null 2>&1 || true

# llama-server nur starten, wenn ein Modell vorhanden ist (sonst startet er
# mit leerem -m und stirbt in einer Restart-Schleife).
if [[ -s "$GGUF_FILE" ]]; then
    echo ">>> llama-server starten (Modell-Ladezeit) ..."
    systemctl enable llama-server >/dev/null 2>&1 || true
    systemctl restart llama-server
    HEALTH_OK=""
    for _ in $(seq 1 60); do
        CODE="$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${LLAMA_PORT}/health" || true)"
        if [[ "$CODE" == "200" ]]; then HEALTH_OK=1; break; fi
        sleep 2
    done
    if [[ -z "$HEALTH_OK" ]]; then
        err "llama-server antwortet nicht mit 200 auf /health (letzter Code: ${CODE:-keiner})."
        err "journalctl -u llama-server -n 40 --no-pager:"
        journalctl -u llama-server -n 40 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
        die "llama-server wurde nicht gesund. GGUF prüfen: ls -lh ${GGUF_FILE}"
    fi
    echo ">>> llama-server gesund (Modell geladen)"
else
    echo ">>> Kein Modell vorhanden – llama-server bleibt gestoppt (UI lädt später eines)"
    systemctl disable llama-server >/dev/null 2>&1 || true
fi

echo ">>> Manager starten ..."
systemctl restart llamacpp-manager
UI_OK=""
for _ in $(seq 1 30); do
    CODE="$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/api/health" || true)"
    if [[ "$CODE" == "200" ]]; then UI_OK=1; break; fi
    sleep 2
done
if [[ -z "$UI_OK" ]]; then
    err "Manager antwortet nicht (letzter Code: ${CODE:-keiner})."
    journalctl -u llamacpp-manager -n 40 --no-pager 2>/dev/null | sed 's/^/    /' >&2 || true
    die "llamacpp-manager wurde nicht gesund."
fi
echo ">>> Manager gesund (UI auf Port ${UI_PORT})"

echo "INNER_DONE"
INNEREOF
}

push_and_run_inner() {
    local ct_id="$1" tag="$2" arch="$3"
    # Manager-Quellen + gebaute UI als EIN Tarball in den Container schieben.
    # Live-Fund ProxSmartHome (CT 203, PVE 9.1): `pct push` mit einem
    # VERZEICHNIS als Quelle legt am Ziel eine DATEI an → danach scheitert
    # `mkdir -p` mit "File exists". Eine einzelne Datei ist zuverlässig.
    pct exec "$ct_id" -- mkdir -p /root/llamacpp-src
    pct push "$ct_id" "$TMP_DIR/src.tar.gz" /root/llamacpp-src.tar.gz
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh

    pct exec "$ct_id" -- bash -c '
        set -e
        app="$1"
        rm -rf /root/llamacpp-src
        mkdir -p /root/llamacpp-src
        tar -xzf /root/llamacpp-src.tar.gz -C /root/llamacpp-src
        rm -f /root/llamacpp-src.tar.gz
        # Alte Installation sauber ersetzen (Reste früherer, kaputter Läufe
        # können als Datei statt Verzeichnis vorliegen -> rm -f vor mkdir).
        for d in manager web-dist; do
            rm -rf "$app/$d"
            rm -f "$app/$d"
        done
        mkdir -p "$app"
        cp -a /root/llamacpp-src/manager "$app"/manager
        cp -a /root/llamacpp-src/web-dist "$app"/web-dist
        [ -f "$app/manager/app.py" ] || { echo "manager/app.py fehlt nach dem Push" >&2; exit 1; }
        [ -f "$app/web-dist/index.html" ] || { echo "web-dist/index.html fehlt nach dem Push" >&2; exit 1; }
    ' _ "$APP_DIR"

    local threads_env="${THREADS}"
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner darf nicht durch
    # `tee` (Exit 0) maskiert werden.
    pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" WEB_DIR="$WEB_DIR" MANAGER_DIR="$MANAGER_DIR" \
        VENV_DIR="$VENV_DIR" BIN_DIR="$BIN_DIR" MODELS_DIR="$MODELS_DIR" \
        ENV_FILE="$ENV_FILE" UI_PORT="$UI_PORT" LLAMA_PORT="$LLAMA_PORT" \
        CTX_SIZE="$CTX_SIZE" THREADS="$threads_env" \
        MODEL_URL="$MODEL_URL" MODEL_NAME="$MODEL_NAME" SKIP_MODEL="$SKIP_MODEL" \
        LLAMA_URL="$LLAMA_TAG_URL" LLAMA_TAG="$tag" \
        HOST_ARCH="$HOST_ARCH" LLAMA_ASSET_ARCH="$arch" \
        SYSTEMD_DIR="$SYSTEMD_DIR" INNER_LOG="$INNER_LOG" \
        bash -c "set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee \"$INNER_LOG\"" 

    # Zusätzlich harter Marker-Check: pipefail reicht nicht, wenn das Inner
    # selbst mit 0 endet, ohne fertig geworden zu sein.
    if ! pct exec "$ct_id" -- grep -q "^INNER_DONE$" "$INNER_LOG" 2>/dev/null; then
        die "In-Container-Setup hat keinen Abschluss-Marker geschrieben.
  Log: pct exec ${ct_id} -- tail -60 ${INNER_LOG}"
    fi
    rm -f "$TMP_DIR/setup-inner.sh"
}

# ── Quellen vom Host ins TMP holen ─────────────────────────────────────────
fetch_sources() {
    info "Lade Installer-Quellen (${MANAGER_REF}) von GitHub ..."
    local tgz="$TMP_DIR/repo.tar.gz" extract="$TMP_DIR/repo"
    if ! curl -fsSL --retry 3 --connect-timeout 20 "$REPO_TARBALL_URL" -o "$tgz"; then
        die "Repo-Tarball konnte nicht geladen werden: $REPO_TARBALL_URL
  Prüfe: curl -sI ${REPO_TARBALL_URL}
  (Repo privat? Dann Installer mit lokalem Checkout ausführen.)"
    fi
    mkdir -p "$extract"
    if ! tar -xzf "$tgz" -C "$extract" --strip-components=1; then
        die "Tarball konnte nicht entpackt werden ($tgz)"
    fi
    rm -f "$tgz"
    [[ -f "$extract/manager/app.py" ]] || die "manager/app.py fehlt im Repo-Tarball."
    [[ -f "$extract/manager/requirements.txt" ]] || die "manager/requirements.txt fehlt im Repo-Tarball."
    [[ -f "$extract/web/dist/index.html" ]] \
        || die "web/dist/index.html fehlt im Repo-Tarball – UI-Build (npm run build) nicht committet?"
    # Als EIN Tarball bündeln: `pct push` mit einem Verzeichnis als Quelle ist
    # auf manchen PVE-Versionen unzuverlässig (legt am Ziel eine Datei an).
    local stage="$TMP_DIR/src-stage"
    mkdir -p "$stage"
    cp -a "$extract/manager" "$stage/manager"
    cp -a "$extract/web/dist" "$stage/web-dist"
    [[ -f "$stage/manager/app.py" ]] || die "manager/app.py fehlt nach dem Staging."
    [[ -f "$stage/web-dist/index.html" ]] || die "web-dist/index.html fehlt nach dem Staging."
    if ! tar -czf "$TMP_DIR/src.tar.gz" -C "$stage" manager web-dist; then
        die "Quellen konnten nicht gepackt werden ($TMP_DIR/src.tar.gz)."
    fi
    ok "Quellen bereit (Manager + Web-UI, $(du -h "$TMP_DIR/src.tar.gz" | cut -f1))"
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code=""

    header "✅ Verifikation"

    # Manager-Service
    tries=0
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet llamacpp-manager 2>/dev/null; then
            ok "Service llamacpp-manager läuft (Port $UI_PORT)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service llamacpp-manager läuft nicht.
  Debug: pct exec $ct_id -- journalctl -u llamacpp-manager -n 40 --no-pager"
        fi
        sleep 1
    done

    # Web-UI antwortet
    tries=0
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 5 -w '%{http_code}' \
               "http://127.0.0.1:${UI_PORT}/" || true)
        if [[ "$code" == "200" ]]; then
            ok "Web-UI antwortet (HTTP 200 auf http://127.0.0.1:${UI_PORT}/)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).
  Debug: pct exec $ct_id -- journalctl -u llamacpp-manager -n 50 --no-pager"
        fi
        sleep 1
    done

    # llama-server (nur wenn ein Modell aktiv ist – Datei muss existieren)
    if pct exec "$ct_id" -- bash -c '
           f="$(sed -n "s/^MODEL_FILE=//p" "$1" 2>/dev/null | head -1)"
           [ -n "$f" ] && [ -s "$f" ]
       ' _ "$ENV_FILE" 2>/dev/null; then
        tries=0
        while true; do
            if pct exec "$ct_id" -- systemctl is-active --quiet llama-server 2>/dev/null; then
                ok "Service llama-server läuft (Port $LLAMA_PORT, nur localhost)"
                break
            fi
            tries=$((tries + 1))
            if [[ $tries -ge 30 ]]; then
                die "Service llama-server läuft nicht.
  Debug: pct exec $ct_id -- journalctl -u llama-server -n 40 --no-pager"
            fi
            sleep 1
        done
    else
        warn "Kein Modell aktiv – llama-server ist gestoppt (Modell über die UI nachladen)."
    fi

    # Erreichbarkeit vom Proxmox-Host (die Nutzer-URL läuft über die CT-IP;
    # im Container-Loopback kann alles OK sein, während draußen etwas blockt).
    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${UI_PORT}/api/health" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${UI_PORT} (HTTP 200)"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000}).
  Prüfe: pct config $ct_id | grep -E 'net0|firewall' und die Bridge ($CT_BRIDGE)."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🦙  LlamaCpp ist bereit!"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    [[ -n "$ct_ip" ]] || ct_ip="<IP-ADRESSE>"

    local active_model="" version=""
    active_model=$(pct exec "$CT_ID" -- sed -n 's/^MODEL_FILE=//p' "$ENV_FILE" 2>/dev/null | tail -1 || true)
    version=$(pct exec "$CT_ID" -- bash -c 'LD_LIBRARY_PATH=/opt/llamacpp/bin /opt/llamacpp/bin/llama-server --version 2>/dev/null | head -1' 2>/dev/null | tail -1 || true)

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI + Chat:   http://${ct_ip}:${UI_PORT}${NC}"
    echo -e "  ${GREEN}  🔌 OpenAI-API:      http://${ct_ip}:${UI_PORT}/v1${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:        pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-Passwort:   ${CT_PASSWORD}${NC}"
    fi
    if [[ -n "$active_model" ]]; then
        echo -e "  ${GREEN}  🧠 Modell:          ${active_model}${NC}"
    fi
    if [[ -n "$version" ]]; then
        echo -e "  ${GREEN}  📦 llama.cpp:       ${version}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:       v${INSTALLER_VERSION}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. Web-UI öffnen → Tab „Chat“ → losschreiben (alles bleibt im Container)."
    echo "  2. Tab „Modelle“: weitere GGUFs laden und mit einem Klick aktivieren."
    echo "  3. Tab „API“: Base-URL für Open WebUI, SillyTavern & Co. kopieren."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- journalctl -u llama-server -f"
    echo ""
    if [[ -n "$active_model" ]]; then
        echo -e "  ${YELLOW}Hinweis:${NC} größere Modelle brauchen mehr RAM – ${CT_MEMORY} MB sind für ein"
        echo "  1,7B-Q4-Modell ausgelegt. Für 4B+: ${ONE_LINER} --update --memory 8192"
    else
        echo -e "  ${YELLOW}Hinweis:${NC} Es ist noch kein Modell aktiv. Im Tab „Modelle“ eines laden"
        echo "  (oder neu installieren: ${ONE_LINER} --force)."
    fi
    echo ""
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🦙 Installiere LlamaCpp (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    if [[ -z "$HOST_ARCH" || -z "$LLAMA_ASSET_ARCH" ]]; then
        die "Host-Architektur '$RAW_ARCH' wird nicht unterstützt (amd64/arm64 erwartet)."
    fi

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        warn "Es gibt bereits einen Container '$CT_HOSTNAME' (ID $existing)."
        if [[ "$FORCE_RECREATE" == "true" ]]; then
            # --force IST die Bestätigung ("alle Daten weg" steht in --help) –
            # ohne TTY (Einzeiler/SSH-Pipe) darf hier nichts hängen bleiben.
            warn "Ersetze Container $existing (--force): alle Modelle/Daten im CT gehen verloren."
            pct stop "$existing" >/dev/null 2>&1 || true
            pct destroy "$existing" --purge 2>/dev/null || pct destroy "$existing" 2>/dev/null || true
            ok "Container $existing gelöscht."
        elif [[ "$UPDATE" != "true" ]]; then
            # Ist die App im Container noch NICHT installiert (abgebrochener
            # Lauf), ist ein --update der richtige Weg – das sagen.
            local has_app="false"
            if pct exec "$existing" -- test -f "$MANAGER_DIR/app.py" >/dev/null 2>&1; then
                has_app="true"
            fi
            if [[ "$has_app" == "true" ]]; then
                die "Bitte '--update' (aktualisieren), '--force' (ersetzen) oder '--id <NEU>' wählen."
            fi
            die "Container $existing existiert, enthält aber noch keine fertige Installation
  (abgebrochener Lauf). Weiter mit:
    ${ONE_LINER} --id $existing --force     # neu aufsetzen
    ${ONE_LINER} --update                   # im vorhandenen CT weitermachen"
        fi
    fi

    fetch_sources
    local llama_tag llama_url
    llama_tag="$(resolve_llama_tag)"
    llama_url="$(llama_asset_url "$llama_tag" "$LLAMA_ASSET_ARCH")"
    LLAMA_TAG_URL="$llama_url"
    ok "llama.cpp-Release: ${llama_tag} (${LLAMA_ASSET_ARCH})"

    header "Storage"
    local table choice
    table="$(storage_table)"
    if [[ -z "$DEFAULT_STORAGE" ]]; then
        choice="$(choose_storage "$table" || true)"
        [[ -n "$choice" ]] || die "Kein Storage mit Content 'rootdir' und genug Platz gefunden.
  Prüfe: pvesm status --content rootdir   oder --storage NAME setzen."
        DEFAULT_STORAGE="${choice%%|*}"
        ok "Storage automatisch: ${DEFAULT_STORAGE} ($(cut -d'|' -f2 <<<"$choice"), $(cut -d'|' -f3 <<<"$choice") GB frei)"
    else
        choice="$(choose_storage "$table")" || die "Storage '$DEFAULT_STORAGE' ist nicht nutzbar."
        ok "Storage: ${DEFAULT_STORAGE} ($(cut -d'|' -f2 <<<"$choice"), $(cut -d'|' -f3 <<<"$choice") GB frei)"
    fi

    header "Container anlegen"
    local tpl
    local tpl_log="$TMP_DIR/template.log"
    if ! tpl="$(provide_template "$HOST_ARCH" 2>"$tpl_log")"; then
        [[ -s "$tpl_log" ]] && sed 's/^/  /' "$tpl_log" >&2
        die "Kein passendes Debian-13-Template gefunden (Details oben)."
    fi
    if [[ -s "$tpl_log" ]]; then
        # Fortschritt (Download) ausgeben, aber nicht als Fehler behandeln
        sed 's/^/  /' "$tpl_log"
    fi
    ok "Template: $tpl"

    if [[ -z "$CT_ID" ]]; then
        CT_ID="$(find_free_id)"
        ok "Nächste freie CT-ID: $CT_ID"
    else
        if ct_exists "$CT_ID"; then
            die "CT-ID $CT_ID ist bereits vergeben.
  Andere ID wählen (--id N) oder den Container mit --update aktualisieren."
        fi
        ok "CT-ID: $CT_ID (explizit)"
    fi

    if [[ -z "$CT_PASSWORD" ]]; then
        # openssl statt `tr -dc </dev/urandom | head -c N` (SIGPIPE/141 unter pipefail)
        CT_PASSWORD="$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | cut -c1-16)"
        [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD="llama$(date +%s)"
    fi

    if [[ -n "$CT_SSHKEY" ]]; then
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        if [[ "$CT_SSHKEY" == http* ]]; then
            curl -fsSL --connect-timeout 15 "$CT_SSHKEY" -o "$SSH_KEY_FILE" || die "SSH-Key konnte nicht geladen werden: $CT_SSHKEY"
        else
            cp "$CT_SSHKEY" "$SSH_KEY_FILE" || die "SSH-Key nicht lesbar: $CT_SSHKEY"
        fi
    fi

    local pct_args=(
        "$CT_ID" "$tpl"
        --hostname "$CT_HOSTNAME"
        --cores "$CT_CORES"
        --memory "$CT_MEMORY"
        --swap "$CT_SWAP"
        --rootfs "${DEFAULT_STORAGE}:${CT_ROOTFS}"
        --unprivileged 1
        --features nesting=1
        --onboot 1
        --cores "$CT_CORES"
        --description "LlamaCpp ${llama_tag} – llama.cpp + React-UI (${REPO_OWNER}/${REPO_REPO})"
        --password "$CT_PASSWORD"
    )
    if [[ -n "$CT_BRIDGE" ]]; then
        if [[ "$CT_IP" != "dhcp" ]]; then
            local gw="${CT_GATEWAY}"
            if [[ -z "$gw" ]]; then
                gw="$(awk -F'[./]' '{printf "%s.%s.%s.1", $1, $2, $3}' <<<"$CT_IP")"
            fi
            pct_args+=(--net0 "name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},gw=${gw},firewall=0")
        else
            pct_args+=(--net0 "name=eth0,bridge=${CT_BRIDGE},ip=dhcp,firewall=0")
        fi
    fi
    if [[ -n "$SSH_KEY_FILE" ]]; then
        pct_args+=(--ssh-public-keys "$SSH_KEY_FILE")
    fi

    info "pct create ${CT_ID} (${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB, ${DEFAULT_STORAGE}) ..."
    if ! pct create "${pct_args[@]}"; then
        # Ein gescheitertes pct create kann eine halbe CT-Config hinterlassen →
        # die ID ist danach für jeden Re-Run blockiert.
        err "pct create fehlgeschlagen (Template ${tpl}, rootfs ${DEFAULT_STORAGE}:${CT_ROOTFS})."
        if ct_exists "$CT_ID"; then
            warn "Räume unvollständigen Container ${CT_ID} auf ..."
            pct stop "$CT_ID" >/dev/null 2>&1 || true
            pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID" 2>/dev/null || \
                warn "Konnte ${CT_ID} nicht aufräumen – bitte manuell: pct destroy ${CT_ID} --purge"
        fi
        die "Container ${CT_ID} wurde nicht angelegt."
    fi
    ok "Container ${CT_ID} angelegt."

    info "Starte Container ..."
    if ! pct start "$CT_ID" 2>&1 | tail -2; then
        warn "pct start meldete einen Fehler – prüfe den Status."
    fi
    if ! verify_ct_started "$CT_ID"; then
        # Frisch erzeugter CT bleibt sonst als Leiche liegen und blockiert die ID.
        warn "Räume nicht startbaren Container ${CT_ID} auf ..."
        pct stop "$CT_ID" >/dev/null 2>&1 || true
        pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID" 2>/dev/null || true
        die "Container ${CT_ID} startet nicht (siehe Diagnose oben) – wurde aufgeräumt."
    fi
    ok "Container läuft."

    wait_for_ct_network "$CT_ID" || die "Kein Netzwerk im Container – Bridge/DHCP prüfen."
    verify_ct_dns "$CT_ID"

    # Root-Passwort im CT ablegen, damit --status es zeigen kann.
    printf '%s\n' "$CT_PASSWORD" | pct exec "$CT_ID" -- bash -c 'umask 077; cat > /root/llamacpp-root-pw.txt'

    header "App installieren (im Container)"
    write_inner_script
    push_and_run_inner "$CT_ID" "$llama_tag" "$LLAMA_ASSET_ARCH"
    ok "In-Container-Setup abgeschlossen"

    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Aktualisiere LlamaCpp"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."
    command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – auf dem Proxmox-Host ausführen."

    local ct_id="${CT_ID}"
    if [[ -z "$ct_id" ]]; then
        ct_id="$(find_ct_id_by_hostname || true)"
    fi
    [[ -n "$ct_id" ]] || die "Kein Container '$CT_HOSTNAME' gefunden.
  Mit --id <ID> explizit angeben (Liste: pct list)."

    info "Ziel-Container: $ct_id"
    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # Gespeichertes Root-Passwort übernehmen (nicht neu setzen).
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(pct exec "$ct_id" -- cat /root/llamacpp-root-pw.txt 2>/dev/null | tail -1 || true)
    fi

    fetch_sources
    local llama_tag llama_url
    llama_tag="$(resolve_llama_tag)"
    llama_url="$(llama_asset_url "$llama_tag" "$LLAMA_ASSET_ARCH")"
    LLAMA_TAG_URL="$llama_url"
    ok "llama.cpp-Release: ${llama_tag} (${LLAMA_ASSET_ARCH})"

    header "App aktualisieren (im Container)"
    write_inner_script
    push_and_run_inner "$ct_id" "$llama_tag" "$LLAMA_ASSET_ARCH"
    ok "In-Container-Update abgeschlossen"

    # Hostname/CT-ID für Summary/Verify
    CT_ID="$ct_id"
    verify_installation "$ct_id"
    print_summary
}

# ── Deinstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere LlamaCpp"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."

    local ct_id="${CT_ID}"
    if [[ -z "$ct_id" ]]; then
        ct_id="$(find_ct_id_by_hostname || true)"
    fi
    [[ -n "$ct_id" ]] || die "Kein Container '$CT_HOSTNAME' gefunden (--id <ID> angeben)."

    warn "Container $ct_id ('$CT_HOSTNAME') wird gestoppt und gelöscht – inklusive aller Modelle."
    if [[ "$ASSUME_YES" != "true" ]]; then
        confirm "Wirklich löschen?" || die "Abgebrochen."
    fi
    pct stop "$ct_id" >/dev/null 2>&1 || true
    pct destroy "$ct_id" --purge 2>/dev/null || pct destroy "$ct_id" || die "Container $ct_id konnte nicht gelöscht werden."
    ok "Container $ct_id gelöscht."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 LlamaCpp-Status"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."

    local ct_id="${CT_ID}"
    if [[ -z "$ct_id" ]]; then
        ct_id="$(find_ct_id_by_hostname || true)"
    fi
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container '$CT_HOSTNAME' gefunden."
        return 0
    fi

    local state ip
    state=$(pct status "$ct_id" 2>/dev/null || echo "unbekannt")
    ip=$(get_ct_ip "$ct_id")
    echo "  CT-ID:      $ct_id"
    echo "  Hostname:   $CT_HOSTNAME"
    echo "  Status:     $state"
    echo "  IP:         ${ip:-<keine>}"

    if [[ "$state" == *"running"* ]]; then
        local mgr llama_state
        mgr=$(pct exec "$ct_id" -- systemctl is-active llamacpp-manager 2>/dev/null || true)
        llama_state=$(pct exec "$ct_id" -- systemctl is-active llama-server 2>/dev/null || true)
        local ui_code health_code active
        ui_code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/" 2>/dev/null || true)
        health_code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://127.0.0.1:${LLAMA_PORT}/health" 2>/dev/null || true)
        active=$(pct exec "$ct_id" -- sed -n 's/^MODEL_FILE=//p' "$ENV_FILE" 2>/dev/null | tail -1 || true)
        echo "  Manager:    ${mgr:-unbekannt}   (UI HTTP ${ui_code:-000})"
        echo "  llama:      ${llama_state:-unbekannt}   (health HTTP ${health_code:-000})"
        echo "  Modell:     ${active:-<keines>}"
        if [[ -n "$ip" ]]; then
            echo "  Web-UI:     http://${ip}:${UI_PORT}"
            echo "  OpenAI-API: http://${ip}:${UI_PORT}/v1"
        fi
    fi
    local pw
    pw=$(pct exec "$ct_id" -- cat /root/llamacpp-root-pw.txt 2>/dev/null | tail -1 || true)
    [[ -n "$pw" ]] && echo "  Root-PW:    $pw"
    return 0
}

# ── Rückfrage ──────────────────────────────────────────────────────────────
confirm() {
    local prompt="$1"
    if [[ "$ASSUME_YES" == "true" ]]; then
        return 0
    fi
    # /dev/tty kann existieren und trotzdem nicht lesbar sein (kein
    # Control-Terminal) → erst LESEN, den Fehler als "kein Terminal" werten.
    local answer=""
    if ! IFS= read -r -p "$prompt [j/N] " answer </dev/tty 2>/dev/null; then
        err "Kein Terminal für die Rückfrage – mit --yes bzw. --force erneut ausführen."
        return 1
    fi
    [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"
TMP_DIR="$(mktemp -d)"

if [[ "$UNINSTALL" == "true" ]]; then
    do_uninstall
elif [[ "$UPDATE" == "true" ]]; then
    do_update
elif [[ "$STATUS_CHECK" == "true" ]]; then
    do_status
else
    do_install
fi
