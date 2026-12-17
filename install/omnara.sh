#!/usr/bin/env bash
# =============================================================================
#  🤖 Omnara – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/OmnaraServer
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 12/13) und installiert
#  darin Omnara (https://github.com/omnara-ai/omnara, Apache-2.0): die
#  Open-Source-Plattform für verwaltete AI-Agenten – self-hostbare Alternative
#  zu Claude Managed Agents / OpenAI's Agents API.
#
#  Architektur im Container: Docker CE + das offizielle Compose-Set des
#  Upstream-Repos (Profil "app": api, worker, maintenance, migrate, web,
#  gateway + postgres:18-alpine, valkey:9-alpine, rustfs) – Images
#  ghcr.io/omnara-ai/omnara-* gepinnt auf v0.2.41 (Git-Tag cluster-v0.2.41),
#  KEIN Build im CT. DB/Redis/S3 sind nur im internen Compose-Netz bzw. auf
#  127.0.0.1 erreichbar; nur das Gateway ist im LAN offen (0.0.0.0:<PORT>,
#  Default 8000). Der Upstream-Source-Build-Override wird bewusst NICHT
#  geladen (-f compose.yaml + -f compose.installer.yaml).
#  LAN-HTTP-Kompatibilität: Das Gateway injiziert per nginx sub_filter einen
#  kleinen Shim (compat.js) für crypto.randomUUID/navigator.clipboard, die
#  Browser nur in Secure Contexts (HTTPS/localhost) anbieten – sonst crasht
#  die Konsole nach dem Login auf /onboarding („crypto.randomUUID is not a
#  function“). UUID-Bytes kommen weiter aus crypto.getRandomValues().
#
#  Secrets: Der Installer generiert echte Encryption-/Signing-Keys in
#  /opt/omnara/.env (chmod 600). E-Mail läuft standardmäßig über den
#  Console-Driver: der Verifizierungs-Link für die Registrierung erscheint in
#  `docker compose logs api` (Kommando in der Summary). Für reines LAN-HTTP
#  ist OMNARA_ALLOW_INSECURE_DEV_DEFAULTS=1 gesetzt (nötig für Console-Mail +
#  http://-Public-URL); OMNARA_PUBLIC_URL wird automatisch auf
#  http://<CT-IP>:<PORT> gesetzt und bei --update (DHCP-Wechsel) nachgezogen.
#
#  Admin-Auto-Anlage: Nach dem Start legt der Installer über die Auth-API ein
#  verifiziertes Admin-Konto an (Signup -> Console-Mail-Link aus den API-Logs
#  -> E-Mail-Verifizierung mit Passwort -> Login-Test). E-Mail + Passwort
#  stehen am Ende groß in der Summary und root-only in
#  /opt/omnara/admin-credentials.txt (chmod 600). Default-E-Mail ist
#  admin@omnara.local; das Passwort wird zufällig generiert (omnara-Policy:
#  >=12 Zeichen, Klein/Groß/Zahl/Sonderzeichen). --admin-email /
#  --admin-password überschreiben beides. --update lässt die Datei unverändert.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/OmnaraServer/main/install/omnara.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 4096 --port 8000
#    ... " --ip 192.168.1.50/24 --gateway 192.168.1.1
#    ... " --public-url https://omnara.example.com
#
#  Update / Deinstall / Status / Debug:
#    ... " --update   |   ... " --uninstall   |   ... " --status   |   ... " --debug
# =============================================================================

# shellcheck disable=SC1111,SC2016  # deutsche Anführungszeichen + Literal-Einzeiler sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.1.0"
APP_NAME="omnara"
UPSTREAM_OWNER="omnara-ai"
UPSTREAM_REPO="omnara"
OMNARA_RELEASE="v0.2.41"     # Image-Tag + Git-Tag cluster-<release> (Release 2026-12-16);
                             # --version überschreibt; --update zieht den hier gepinnten Stand
APP_DIR="/opt/omnara"        # Checkout + .env (Docker-Volumes: omnara_*)
SERVICE_NAME="omnara"
REPO_OWNER="HatchetMan111"
REPO_NAME="OmnaraServer"
REPO_REF="main"
CT_ID="${CTID:-}"            # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="omnara"
CT_STORAGE="${STORAGE:-}"    # leer = automatisch (Thin-Pool bevorzugt)
CT_ROOTFS="${DISK:-20}"      # GB – ~2 GB Images + Postgres-/RustFS-/Memory-Daten
CT_CORES="${CPU:-4}"         # vCPU – api + worker (Kapazität 4) + maintenance + DB
CT_MEMORY="${RAM:-4096}"     # MB – Go-Services + Postgres 18 + Valkey + RustFS + Docker
CT_SWAP="${SWAP:-1024}"      # MB Puffer für Pull/Entpack-Spitzen
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-dhcp}"   # "dhcp" oder statisch als CIDR, z. B. 192.168.1.50/24
CT_GATEWAY="${GATEWAY:-}"    # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD="${CT_PASSWORD:-}"  # leer = automatisch generieren
CT_SSHKEY="${SSHKEY:-}"      # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""
UI_PORT="${PORT:-8000}"      # Gateway-/Web-UI-Port (Default der offiziellen Compose)
PORT_GIVEN=false
[[ -n "${PORT:-}" ]] && PORT_GIVEN=true
PUBLIC_URL="${PUBLIC_URL:-}" # z. B. https://omnara.example.com; leer = automatisch CT-IP
PUBLIC_URL_GIVEN=false
[[ -n "${PUBLIC_URL:-}" ]] && PUBLIC_URL_GIVEN=true
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@omnara.local}"  # Login-E-Mail des automatisch angelegten Admin-Kontos
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"              # leer = automatisch generiert (Omnara-Policy)
FORCE_RECREATE=false
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
ASSUME_YES=false
NON_INTERACTIVE=0
TMP_DIR=""
CURRENT_STAGE="Initialisierung"
CT_IP_ADDR=""
TEMPLATE_VOLID=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/OmnaraServer/main/install/omnara.sh)"'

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
touch "$LOG_FILE" 2>/dev/null || true
chmod 600 "$LOG_FILE" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    trap - ERR
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    err "Phase: ${CURRENT_STAGE:-unbekannt} | CTID: ${CT_ID:-<noch nicht gesetzt>}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/omnara-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose -f /opt/omnara/compose.yaml -f /opt/omnara/compose.installer.yaml --project-directory /opt/omnara -p omnara --profile app ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 25 Zeilen) ---"
            docker compose -f /opt/omnara/compose.yaml -f /opt/omnara/compose.installer.yaml --project-directory /opt/omnara -p omnara --profile app logs --tail 25 2>/dev/null || true
            echo "--- journalctl -u omnara -u docker ---"
            journalctl -u omnara --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    local args=("$@")
    # bash -c "$(wget ...)" --id 210 → Option landet in $0, nicht in $1.
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)           CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)     CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)      CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs|--disk) CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores|--cpu)  CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory|--ram) CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)         CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)       CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)           CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)      CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)     CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)       CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)         UI_PORT="${args[$((i+1))]:-}"; PORT_GIVEN=true; i=$((i+2)) ;;
            --version|--release) OMNARA_RELEASE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --public-url)   PUBLIC_URL="${args[$((i+1))]:-}"; PUBLIC_URL_GIVEN=true; i=$((i+2)) ;;
            --admin-email)  ADMIN_EMAIL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-password) ADMIN_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)        FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)       ASSUME_YES=true; i=$((i+1)) ;;
            --non-interactive) NON_INTERACTIVE=1; i=$((i+1)) ;;
            --update)       UPDATE=true; i=$((i+1)) ;;
            --uninstall)    UNINSTALL=true; i=$((i+1)) ;;
            --status)       STATUS_CHECK=true; i=$((i+1)) ;;
            --debug|-x)     set -x; i=$((i+1)) ;;
            --)             i=$((i+1)) ;;
            --help|-h)      print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done

    if ! [[ "$UI_PORT" =~ ^[0-9]+$ ]] || (( UI_PORT < 1 || UI_PORT > 65535 )); then
        die "Ungültiger Port: '${UI_PORT}' (1–65535 erwartet, z. B. --port 8000)"
    fi
    if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || (( CT_CORES < 1 || CT_CORES > 64 )); then
        die "Ungültige CPU-Anzahl: '${CT_CORES}' (1–64 erwartet)"
    fi
    if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || (( CT_MEMORY < 1024 || CT_MEMORY > 262144 )); then
        die "Ungültiger RAM-Wert: '${CT_MEMORY}' MB (mindestens 1024 erwartet)"
    fi
    if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || (( CT_ROOTFS < 8 || CT_ROOTFS > 4096 )); then
        die "Ungültige Disk-Größe: '${CT_ROOTFS}' GB (mindestens 8 erwartet)"
    fi
    if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]]; then
        die "Ungültiger Swap-Wert: '${CT_SWAP}' MB"
    fi
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
        die "Ungültige Container-ID: '${CT_ID}'"
    fi
    if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        die "Ungültiger Hostname: '${CT_HOSTNAME}' (nur a-z, 0-9, '-')"
    fi
    local rel="${OMNARA_RELEASE#v}"
    if ! [[ "$rel" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
        die "Ungültige Versions-Pin-Angabe: '${OMNARA_RELEASE}' (erwartet z. B. v0.2.41)"
    fi
    OMNARA_RELEASE="v${rel}"
    if $PUBLIC_URL_GIVEN; then
        PUBLIC_URL="${PUBLIC_URL%/}"
        if ! [[ "$PUBLIC_URL" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]]; then
            die "Ungültige --public-url: '${PUBLIC_URL}' (Origin erwartet, z. B. https://omnara.example.com)"
        fi
    fi
    if ! [[ "$ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        die "Ungültige --admin-email: '${ADMIN_EMAIL}' (z. B. admin@example.org)"
    fi
    if [[ -n "$ADMIN_PASSWORD" ]]; then
        if ! [[ "$ADMIN_PASSWORD" =~ ^[A-Za-z0-9!@#%_+=.,:@-]+$ ]]; then
            die "Ungültiges --admin-password: erlaubt sind Buchstaben, Zahlen und !@#%_+=.,:@- (keine Leerzeichen/Anführungszeichen)."
        fi
        if (( ${#ADMIN_PASSWORD} < 12 )); then
            die "Ungültiges --admin-password: mindestens 12 Zeichen (Omnara-Policy)."
        fi
        local has_lower=false has_upper=false has_digit=false has_symbol=false
        if [[ "$ADMIN_PASSWORD" =~ [a-z] ]]; then has_lower=true; fi
        if [[ "$ADMIN_PASSWORD" =~ [A-Z] ]]; then has_upper=true; fi
        if [[ "$ADMIN_PASSWORD" =~ [0-9] ]]; then has_digit=true; fi
        if [[ "$ADMIN_PASSWORD" =~ [^A-Za-z0-9] ]]; then has_symbol=true; fi
        if ! $has_lower || ! $has_upper || ! $has_digit || ! $has_symbol; then
            die "Ungültiges --admin-password: braucht Klein- und Großbuchstaben, Zahl und Sonderzeichen (Omnara-Policy)."
        fi
        local email_lower="${ADMIN_EMAIL,,}" pw_lower="${ADMIN_PASSWORD,,}"
        if [[ "$pw_lower" == *"$email_lower"* ]]; then
            die "Ungültiges --admin-password: darf die E-Mail-Adresse nicht enthalten (Omnara-Policy)."
        fi
    fi
}

print_help() {
    cat <<EOF
🤖 Omnara – Proxmox-Installer (omnara-ai/omnara im LXC, Docker-in-LXC)

Installation:   ${ONE_LINER}
Installer-Repo: https://github.com/${REPO_OWNER}/${REPO_NAME} (${REPO_REF})

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID             Container-ID (Default: nächste freie via pvesh nextid)
  --hostname NAME     Container-Hostname (Default: omnara)
  --storage NAME      Storage für rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB         Disk-Größe (Default: 20)
  --cores N           vCPUs (Default: 4)
  --memory MB         RAM (Default: 4096)
  --swap MB           Swap (Default: 1024)
  --bridge BR         Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR           Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW        Gateway für statische IP
  --password PW       Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD       Public-Key-Datei oder URL (ssh-key-Login als root im CT)
  --port PORT         Gateway/Web-UI-Port (Default: 8000)
  --version V         Omnara-Release-Pin überschreiben (Default: ${OMNARA_RELEASE}; Tag cluster-V)
  --public-url URL    Öffentliche URL (Origin, z. B. https://omnara.example.com);
                      Default: automatisch http://<CT-IP>:<PORT> (bei --update nachgezogen)
  --admin-email MAIL  Login-E-Mail des automatisch angelegten Admin-Kontos
                      (Default: admin@omnara.local)
  --admin-password PW Passwort dafür (Default: zufällig generiert; Omnara-Policy:
                      >=12 Zeichen, Klein/Groß/Zahl/Sonderzeichen, nicht die E-Mail)
  --force             Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y          Rückfragen überspringen
  --non-interactive   Keine Rückfragen (Defaults + Umgebungsvariablen)
  --update            Omnara im bestehenden Container aktualisieren (.env/Secrets/Daten bleiben)
  --uninstall         Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status            Status anzeigen
  --debug             Vollständiges bash -x-Trace

Umgebungsvariablen: CTID CPU RAM DISK SWAP BRIDGE STATIC_IP GATEWAY STORAGE
                    CT_PASSWORD SSHKEY PORT PUBLIC_URL ADMIN_EMAIL ADMIN_PASSWORD

Erst-Setup: der Installer legt am Ende automatisch ein verifiziertes Admin-Konto
an und zeigt E-Mail + Passwort in der Summary (Anmeldung unter <URL>, danach
Organisation anlegen). Weitere Nutzer können sich per 'Sign up' registrieren;
der Verifizierungs-Link erscheint im Console-Mail-Log der API.
EOF
}

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
host_arch() {
    case "$(uname -m 2>/dev/null || echo unbekannt)" in
        x86_64)        echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "" ;;
    esac
}

gen_admin_password() {
    local lower='abcdefghjkmnpqrstuvwxyz'
    local upper='ABCDEFGHJKMNPQRSTUVWXYZ'
    local digits='23456789'
    local symbols='!@#%_-='
    local all="${lower}${upper}${digits}${symbols}"
    local -a rnd=()
    local b
    for b in $(openssl rand 64 2>/dev/null | od -An -tu1); do
        rnd+=("$b")
    done
    (( ${#rnd[@]} >= 64 )) || return 1
    local out="" i=0 idx k s
    for s in "$lower" "$upper" "$digits" "$symbols"; do
        idx=$(( rnd[i] % ${#s} )); i=$((i+1))
        out+="${s:idx:1}"
    done
    for ((k=0; k<20; k++)); do
        idx=$(( rnd[i] % ${#all} )); i=$((i+1))
        out+="${all:idx:1}"
    done
    local -a arr=()
    for ((k=0; k<${#out}; k++)); do arr+=("${out:k:1}"); done
    local n=${#arr[@]} tmp j
    for ((k=n-1; k>0; k--)); do
        j=$(( rnd[i] % (k+1) )); i=$((i+1))
        tmp="${arr[$k]}"; arr[$k]="${arr[$j]}"; arr[$j]="$tmp"
    done
    printf '%s' "${arr[@]}"
}

find_free_id() {
    local id=""
    if command -v pvesh >/dev/null 2>&1; then
        id=$(pvesh get /cluster/nextid 2>/dev/null | tr -cd '0-9' || true)
    fi
    [[ "$id" =~ ^[0-9]+$ ]] || id="$ID_SCAN_START"
    while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
        id=$((id + 1))
    done
    echo "$id"
}

validate_ctid() {
    local id=$1
    [[ "$id" =~ ^[0-9]+$ ]] || { err "CTID muss numerisch sein: '${id}'"; return 1; }
    (( id >= 100 && id <= 999999999 )) || { err "CTID muss zwischen 100 und 999999999 liegen: ${id}"; return 1; }
    if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
        err "ID ${id} ist bereits belegt (CT oder VM)."
        return 1
    fi
    return 0
}

find_ct_id_by_hostname() {
    local id
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $NF==h {print $1; exit}' || true)
    if [[ -n "$id" ]]; then
        echo "$id"; return 0
    fi
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
        if pct config "$id" 2>/dev/null | grep -q "^hostname: ${CT_HOSTNAME}$"; then
            echo "$id"; return 0
        fi
    done
    return 1
}

get_ct_ip() {
    local id="$1"
    if [[ -n "$CT_IP" && "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"; return 0
    fi
    pct exec "$id" -- ip -4 -o addr show dev eth0 2>/dev/null \
        | awk '{print $4}' | cut -d/ -f1 | head -n1 || true
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while (( tries < 60 )); do
        ip=$(pct exec "$id" -- ip -4 -o addr show dev eth0 2>/dev/null \
             | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
        if [[ -n "$ip" ]]; then
            CT_IP_ADDR="$ip"
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        sleep 1
    done
    err "Container hat nach 60 s keine IP bekommen."
    info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
    return 1
}

verify_ct_dns() {
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while (( tries < 10 )); do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if (( ok_count >= 3 )); then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    [[ -n "$host_ns" ]] && ns_list="$host_ns $ns_list"
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- chmod 0644 /etc/resolv.conf 2>/dev/null || true
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- getent hosts get.docker.com\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local id="$1" state
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        return 0
    fi
    warn "Container $id läuft nicht (Status: ${state:-unbekannt}) – starte ihn ..."
    if ! pct start "$id" 2>&1 | tail -2; then
        die "Container $id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $id && pct status $id"
    fi
    wait_for_ct_network "$id"
}

verify_ct_started() {
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do echo "    $line"; done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)).\n  Manuell prüfen: pct start $id && pct status $id && journalctl -u pveproxy -n 50"
}

select_storage() {
    CURRENT_STAGE="Storage"
    if [[ -n "$CT_STORAGE" ]]; then
        pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
            | grep -qx "$CT_STORAGE" \
            || die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
        ok "Storage (manuell): ${CT_STORAGE}"
        return
    fi

    local -a thin=() other=()
    local name type
    while read -r name type; do
        case "$type" in
            lvmthin|zfspool|btrfs) thin+=("$name") ;;
            dir|lvm)               other+=("$name") ;;
        esac
    done < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1, $2}')

    if ((${#thin[@]})); then
        CT_STORAGE="${thin[0]}"
        info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool)"
    elif ((${#other[@]})); then
        CT_STORAGE="${other[0]}"
        warn "Kein Thin-Pool verfügbar – nutze '${CT_STORAGE}'. Freien Platz prüfen!"
    else
        die "Kein Storage mit rootdir-Unterstützung gefunden."
    fi
}

select_template() {
    CURRENT_STAGE="Template"
    local arch tpl=""
    arch=$(host_arch)
    [[ -n "$arch" ]] || die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"
    info "Aktualisiere Template-Liste (pveam update)"
    pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – nutze vorhandene Liste."

    # Nur Templates passend zur Host-Architektur (Grube: neueres Fremd-Arch-Template).
    tpl=$(pveam list local 2>/dev/null | awk '{print $1}' \
        | grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar[^ ]*" | sort -rV | head -n1 || true)
    if [[ -z "$tpl" ]]; then
        tpl=$(pveam available --section system 2>/dev/null | awk '{print $2}' \
            | grep -E "^debian-1[23]-standard_.*_${arch}\.tar" | sort -rV | head -n1 || true)
        [[ -n "$tpl" ]] || die "Kein Debian-12/13-Standard-Template für ${arch} verfügbar."
        info "Lade Template ${tpl}"
        pveam download local "$tpl" >/dev/null 2>&1 || true
        tpl=$(pveam list local 2>/dev/null | awk '{print $1}' \
            | grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar[^ ]*" | sort -rV | head -n1 || true)
    fi
    [[ -n "$tpl" ]] || die "Template für ${arch} wurde nicht in 'local' gefunden."
    TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)
    [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde nicht in 'local' gefunden."
    [[ "$tpl" == *_"${arch}".tar* ]] || die "Template '${tpl}' passt nicht zur Host-Architektur ($(uname -m) → ${arch})."
    ok "Template: ${TEMPLATE_VOLID}"
}

create_container() {
    CURRENT_STAGE="Container-Erstellung"
    local net="name=eth0,bridge=${CT_BRIDGE}"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_IP" ]]; then
        net+=",ip=${CT_IP}"
        [[ -n "$CT_GATEWAY" ]] && net+=",gw=${CT_GATEWAY}"
    else
        net+=",ip=dhcp"
    fi
    net+=",firewall=0"

    local -a ssh_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        [[ -s "$TMP_DIR/sshkey.pub" ]] || die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ssh_args=(--ssh-public-keys "$SSH_KEY_FILE")
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
    fi

    local -a args=(
        "$CT_ID" "$TEMPLATE_VOLID"
        --hostname "$CT_HOSTNAME"
        --cores "$CT_CORES"
        --memory "$CT_MEMORY"
        --swap "$CT_SWAP"
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
        --net0 "$net"
        --unprivileged 1
        --features "nesting=1,keyctl=1"
        --onboot 1
        --start 1
        --password "$CT_PASSWORD"
        --description "Omnara – ${UPSTREAM_OWNER}/${UPSTREAM_REPO} (managed agent platform)"
    )
    if ((${#ssh_args[@]})); then
        args+=("${ssh_args[@]}")
    fi

    info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB, ${CT_STORAGE}"
    pct create "${args[@]}"
    ok "Container ${CT_ID} erstellt und gestartet"
}

# ── In-Container-Setup-Script (identisch zu deploy/setup-inner.sh) ─────────
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
#  Omnara – In-Container-Setup (läuft im LXC, idempotent für Install + Update)
#  Variablen via env:
#    APP_DIR, OMNARA_RELEASE, UPSTREAM_OWNER, UPSTREAM_REPO, UI_PORT,
#    PUBLIC_URL, PUBLIC_URL_GIVEN (0|1), HOST_DNS, ACTION (install|update)
#
#  Klont omnara-ai/omnara (Git-Tag cluster-<release>), erzeugt/aktualisiert
#  /opt/omnara/.env mit generierten Secrets und startet das offizielle
#  Compose-Set (Profil "app") über systemd. Daten liegen in Docker-Volumes
#  und überleben Updates; .env wird nie überschrieben, nur ergänzt.
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${OMNARA_RELEASE:?OMNARA_RELEASE fehlt (env)}"
: "${UI_PORT:?UI_PORT fehlt (env)}"
: "${PUBLIC_URL:?PUBLIC_URL fehlt (env)}"
UPSTREAM_OWNER="${UPSTREAM_OWNER:-omnara-ai}"
UPSTREAM_REPO="${UPSTREAM_REPO:-omnara}"
ACTION="${ACTION:-install}"
PUBLIC_URL_GIVEN="${PUBLIC_URL_GIVEN:-0}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@omnara.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
COMPOSE_PROJECT="omnara"
TAG="cluster-${OMNARA_RELEASE}"

compose() {
    docker compose -f "${APP_DIR}/compose.yaml" -f "${APP_DIR}/compose.installer.yaml" \
        --project-directory "${APP_DIR}" -p "${COMPOSE_PROJECT}" --profile app "$@"
}

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Omnara: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS:-1.1.1.1}" > /etc/resolv.conf
chmod 0644 /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/hostname 2>/dev/null || true

echo ">>> apt-Sandbox prüfen (Grube: _apt kann im unprivilegierten LXC nicht resolven) ..."
APT_OPTS=(-o Acquire::Retries=3)
if command -v runuser >/dev/null 2>&1 && id _apt >/dev/null 2>&1; then
    if ! runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
        echo "    _apt kann nicht auflösen – korrigiere Dateirechte ..."
        chmod 0644 /etc/resolv.conf /etc/hosts /etc/nsswitch.conf 2>/dev/null || true
        if runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
            ok "Benutzer _apt löst jetzt auf (Rechte korrigiert)"
        else
            echo "    _apt löst weiterhin nicht – apt-Methoden laufen als root (APT::Sandbox::User=root)"
            APT_OPTS+=(-o APT::Sandbox::User=root)
            mkdir -p /etc/apt/apt.conf.d
            printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99omnara-sandbox
        fi
    else
        ok "apt-Sandbox (_apt) resolvt korrekt"
    fi
fi

echo ">>> Basis-Pakete (curl, git, openssl, ca-certificates) ..."
if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    apt-get "${APT_OPTS[@]}" update -qq
    apt-get "${APT_OPTS[@]}" install -y -qq ca-certificates curl git openssl >/dev/null
fi
command -v curl >/dev/null 2>&1 || die "curl fehlt nach der Paketinstallation."
command -v git >/dev/null 2>&1 || die "git fehlt nach der Paketinstallation."
command -v openssl >/dev/null 2>&1 || die "openssl fehlt nach der Paketinstallation."

echo ">>> Docker CE installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 --retry-delay 2 https://get.docker.com -o /tmp/get-docker.sh \
        || die "get.docker.com nicht ladbar."
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
fi
command -v docker >/dev/null 2>&1 || die "docker fehlt nach der Installation."
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com sollte es mitinstallieren.\n  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
ok "Docker bereit: $(docker --version 2>/dev/null | head -1)"
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
        docker info >/dev/null 2>&1 && break
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht (LXC-Features nesting=1,keyctl=1 prüfen).\n  Debug: journalctl -u docker -e"
fi

echo ">>> Omnara-Repo klonen (${UPSTREAM_OWNER}/${UPSTREAM_REPO} @ ${TAG}) ..."
repo_url="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
if [[ -d "${APP_DIR}/.git" ]]; then
    echo "    Bestehendes Repo – hole Stand ${TAG} ..."
    git -C "${APP_DIR}" fetch --depth 1 --force origin "refs/tags/${TAG}:refs/tags/${TAG}" \
        || git -C "${APP_DIR}" fetch --depth 1 --force origin "tags/${TAG}" \
        || die "Git-Tag ${TAG} konnte nicht geholt werden (Upstream-Release prüfen: --version)."
    git -C "${APP_DIR}" checkout -f "${TAG}" 2>/dev/null \
        || git -C "${APP_DIR}" checkout -f "tags/${TAG}" \
        || die "Git-Checkout ${TAG} fehlgeschlagen."
else
    if [[ -e "${APP_DIR}" ]]; then
        die "${APP_DIR} existiert, ist aber kein Git-Checkout – bitte manuell prüfen."
    fi
    mkdir -p "$(dirname "${APP_DIR}")"
    git clone --depth 1 --branch "${TAG}" "${repo_url}" "${APP_DIR}" \
        || die "git clone ${repo_url} @ ${TAG} fehlgeschlagen (Version/Tag prüfen)."
fi
[[ -f "${APP_DIR}/compose.yaml" ]] || die "compose.yaml fehlt im Checkout (${TAG})."
[[ -f "${APP_DIR}/gateway.nginx.conf" ]] || die "gateway.nginx.conf fehlt im Checkout (${TAG})."
ok "Omnara-Repo bereit (${TAG})"

echo ">>> LAN-HTTP-Kompatibilitäts-Shim installieren (crypto.randomUUID/Clipboard) ..."
cat > "${APP_DIR}/compat.js" <<'COMPATEOF'
/* Omnara LAN-HTTP compatibility shim (injected by the Proxmox installer).
 * Browsers expose crypto.randomUUID() and navigator.clipboard only in secure
 * contexts (HTTPS or localhost). On a plain-HTTP LAN origin the console would
 * crash after login with "crypto.randomUUID is not a function". The bytes for
 * UUIDs still come from crypto.getRandomValues(), which is available in
 * insecure contexts and remains CSPRNG-backed. For internet exposure use
 * HTTPS via --public-url instead.
 */
(function () {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID !== 'function') {
    var uuid = function () {
      var bytes = new Uint8Array(16);
      crypto.getRandomValues(bytes);
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      var hex = [];
      for (var i = 0; i < 16; i++) {
        hex.push((bytes[i] + 0x100).toString(16).slice(1));
      }
      return (
        hex.slice(0, 4).join('') + '-' +
        hex.slice(4, 6).join('') + '-' +
        hex.slice(6, 8).join('') + '-' +
        hex.slice(8, 10).join('') + '-' +
        hex.slice(10, 16).join('')
      );
    };
    try {
      Object.defineProperty(crypto, 'randomUUID', { value: uuid, configurable: true });
    } catch (e) {
      try { crypto.randomUUID = uuid; } catch (e2) { /* ignore */ }
    }
  }
  if (typeof navigator !== 'undefined' && navigator.clipboard === undefined) {
    try {
      navigator.clipboard = {
        writeText: function (text) {
          return new Promise(function (resolve) {
            try {
              var ta = document.createElement('textarea');
              ta.value = String(text);
              ta.setAttribute('readonly', '');
              ta.style.position = 'fixed';
              ta.style.top = '-1000px';
              ta.style.opacity = '0';
              document.body.appendChild(ta);
              ta.select();
              document.execCommand('copy');
              document.body.removeChild(ta);
            } catch (e) { /* ignore */ }
            resolve();
          });
        }
      };
    } catch (e) { /* ignore */ }
  }
})();
COMPATEOF
cat > "${APP_DIR}/compose.installer.yaml" <<'EXTRAEOF'
# Vom Omnara-Installer ergänzt (nicht Teil des Upstream-Repos):
# Mountet den LAN-HTTP-Kompatibilitäts-Shim in das Gateway (nginx).
# Wird zusammen mit compose.yaml genutzt:
#   docker compose -f compose.yaml -f compose.installer.yaml --profile app up -d
services:
  gateway:
    volumes:
      - ./compat.js:/etc/nginx/compat.js:ro
EXTRAEOF
chmod 0644 "${APP_DIR}/compat.js" "${APP_DIR}/compose.installer.yaml"

# Gateway-nginx: Shim-Script vor </head> injizieren (sub_filter) und als
# same-origin-Datei ausliefern. Idempotent über die Marker-Zeile.
if ! grep -q '__omnara-compat' "${APP_DIR}/gateway.nginx.conf"; then
    gw_tmp="${APP_DIR}/gateway.nginx.conf.tmp"
    awk '
    function print_compat() {
        print "    location = /__omnara-compat.js {"
        print "        alias /etc/nginx/compat.js;"
        print "        default_type application/javascript;"
        print "        add_header Cache-Control \"no-cache\";"
        print "    }"
        print ""
        print "    location / {"
        print "        proxy_set_header Accept-Encoding \"\";"
        # HTML-Cache-Validatoren entfernen: sonst liefert web/nginx bei
        # vorhandenem ETag im Browser-Cache 304 (ohne injizierten Shim).
        print "        proxy_set_header If-None-Match \"\";"
        print "        proxy_set_header If-Modified-Since \"\";"
        print "        proxy_hide_header ETag;"
        print "        proxy_hide_header Last-Modified;"
        print "        sub_filter_once on;"
        print "        sub_filter '\''</head>'\'' '\''<script src=\"/__omnara-compat.js\"></script></head>'\'';"
    }
    /^[[:space:]]*location \/ \{/ && !done { print_compat(); done=1; next }
    { print }
    END { if (!done) exit 3 }
    ' "${APP_DIR}/gateway.nginx.conf" > "$gw_tmp" \
        && mv "$gw_tmp" "${APP_DIR}/gateway.nginx.conf" \
        || { rm -f "$gw_tmp"; die "gateway.nginx.conf konnte nicht gepatcht werden (Upstream-Format geändert?)."; }
    grep -q '__omnara-compat' "${APP_DIR}/gateway.nginx.conf" \
        || die "gateway.nginx.conf-Patch fehlgeschlagen."
fi
ok "LAN-HTTP-Kompatibilitäts-Shim aktiv (crypto.randomUUID/Clipboard)"

cd "${APP_DIR}"

dotenv_get() {
    local key=$1 line sq dq val
    sq=$'\''
    dq='"'
    [[ -f .env ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key="*)
                val=${line#*=}
                val=${val#"$sq"}
                val=${val%"$sq"}
                val=${val#"$dq"}
                val=${val%"$dq"}
                printf '%s' "$val"
                return 0 ;;
        esac
    done < .env
    return 0
}

dotenv_set() {
    local key=$1 value=$2 tmp=".env.tmp.$$" line updated=false
    if [[ -f .env ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                "$key="*) printf '%s=%s\n' "$key" "$value"; updated=true ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < .env > "$tmp"
        if [[ "$updated" != "true" ]]; then
            printf '%s=%s\n' "$key" "$value" >> "$tmp"
        fi
    else
        printf '%s=%s\n' "$key" "$value" > "$tmp"
    fi
    mv -f "$tmp" .env
}

# Legt ein verifiziertes Admin-Konto über die öffentliche Auth-API an:
# Signup → Console-Mail-Link (Token) aus den API-Logs → E-Mail-Verifizierung
# mit Passwort → Login-Test. Schreibt die Zugangsdaten nach
# ${APP_DIR}/admin-credentials.txt (chmod 600); vorhandene Datei bleibt bei
# --update unangetastet.
provision_admin_account() {
    local cred_file="${APP_DIR}/admin-credentials.txt"
    local admin_email="${ADMIN_EMAIL:-admin@omnara.local}"
    local admin_password="${ADMIN_PASSWORD:-}"
    local public_url admin_host api signup_code verify_code login_code tries block token
    local signup_out="/tmp/omnara-admin-signup.out"
    local verify_out="/tmp/omnara-admin-verify.out"

    if [[ -f "$cred_file" ]]; then
        echo "    Admin-Zugang bereits vorhanden (${cred_file}) – bleibt unverändert"
        return 0
    fi
    if [[ -z "$admin_password" ]]; then
        warn "ADMIN_PASSWORD fehlt – kein Admin-Konto angelegt."
        return 1
    fi
    public_url="$(dotenv_get OMNARA_PUBLIC_URL)"
    [[ -n "$public_url" ]] || public_url="${PUBLIC_URL}"
    admin_host="${public_url#*://}"
    admin_host="${admin_host%%/*}"
    api="http://127.0.0.1:${UI_PORT}"

    echo ">>> Admin-Konto anlegen (${admin_email}) ..."
    signup_code="$(curl -sS -o "$signup_out" -w '%{http_code}' \
        -X POST "${api}/api/auth/signup" \
        -H "Host: ${admin_host}" -H "Origin: ${public_url}" \
        -H 'Content-Type: application/json' \
        --data "{\"email\":\"${admin_email}\"}" || true)"
    if [[ "${signup_code}" != "202" ]]; then
        warn "Signup-API antwortete mit HTTP ${signup_code:-?} ($(cat "$signup_out" 2>/dev/null || true))"
        return 1
    fi

    token=""
    for tries in $(seq 1 30); do
        block="$(compose logs --no-color api 2>&1 | awk -v target="To: ${admin_email}" '
            /--- Omnara auth email ---/ { inblock=1; matchto=0; buf=""; next }
            /--- end Omnara auth email ---/ {
                if (inblock && matchto && buf ~ /verify-email#token=/) last=buf;
                inblock=0; next
            }
            inblock && index($0, target) { matchto=1 }
            inblock { buf = buf "\n" $0 }
            END { if (last != "") print last }
        ' 2>/dev/null || true)"
        token="$(printf '%s\n' "$block" | grep -oE 'verify-email#token=[a-f0-9]+' | tail -n1 | cut -d= -f2 || true)"
        if [[ -n "$token" ]]; then
            break
        fi
        sleep 1
    done
    if [[ -z "$token" ]]; then
        warn "Kein Verifizierungs-Token in den API-Logs gefunden (E-Mail evtl. schon registriert?)."
        return 1
    fi

    verify_code="$(curl -sS -o "$verify_out" -w '%{http_code}' \
        -X POST "${api}/api/auth/email/verify" \
        -H "Host: ${admin_host}" -H "Origin: ${public_url}" \
        -H 'Content-Type: application/json' \
        --data "{\"token\":\"${token}\",\"password\":\"${admin_password}\",\"display_name\":\"Administrator\"}" || true)"
    if [[ "${verify_code}" != "200" ]]; then
        warn "E-Mail-Verifizierung fehlgeschlagen (HTTP ${verify_code:-?}: $(cat "$verify_out" 2>/dev/null || true))"
        return 1
    fi

    login_code="$(curl -sS -o /dev/null -w '%{http_code}' \
        -X POST "${api}/api/auth/login" \
        -H "Host: ${admin_host}" -H "Origin: ${public_url}" \
        -H 'Content-Type: application/json' \
        --data "{\"email\":\"${admin_email}\",\"password\":\"${admin_password}\"}" || true)"
    if [[ "${login_code}" != "200" ]]; then
        warn "Login-Test mit dem Admin-Konto fehlgeschlagen (HTTP ${login_code:-?})."
        return 1
    fi

    ( umask 077; printf 'OMNARA_ADMIN_EMAIL=%s\nOMNARA_ADMIN_PASSWORD=%s\n' \
        "$admin_email" "$admin_password" > "$cred_file" )
    chmod 600 "$cred_file" 2>/dev/null || true
    rm -f "$signup_out" "$verify_out"
    ok "Admin-Konto angelegt und Login getestet: ${admin_email}"
    return 0
}

echo ">>> .env erzeugen / aktualisieren (Secrets bleiben bei Update erhalten) ..."
fresh_env=0
if [[ ! -f .env ]]; then
    fresh_env=1
    : > .env
fi

# Envelope-Encryption-Keyring (32-Byte-Keys, openssl rand -base64 32).
if [[ -z "$(dotenv_get OMNARA_SECRET_ENCRYPTION_KEYS)" ]]; then
    key_id="key-$(date +%Y%m)"
    key_b64="$(openssl rand -base64 32 | tr -d '\n')"
    dotenv_set OMNARA_SECRET_ENCRYPTION_KEYS "'{\"${key_id}\":\"${key_b64}\"}'"
    dotenv_set OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID "${key_id}"
    echo "    OMNARA_SECRET_ENCRYPTION_KEYS erzeugt (Key-ID ${key_id})"
fi
if [[ -z "$(dotenv_get OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID)" ]]; then
    first_id="$(dotenv_get OMNARA_SECRET_ENCRYPTION_KEYS | sed -n 's/^{"\([^"]*\)".*/\1/p')"
    [[ -n "$first_id" ]] || die "OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID fehlt und konnte nicht aus dem Keyring abgeleitet werden."
    dotenv_set OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID "${first_id}"
fi
if [[ -z "$(dotenv_get OMNARA_SKILL_DOWNLOAD_SIGNING_KEY)" ]]; then
    dotenv_set OMNARA_SKILL_DOWNLOAD_SIGNING_KEY "'$(openssl rand -base64 32 | tr -d '\n')'"
    echo "    OMNARA_SKILL_DOWNLOAD_SIGNING_KEY erzeugt"
fi
if [[ -z "$(dotenv_get OMNARA_SAFETY_IDENTIFIER_KEY)" ]]; then
    dotenv_set OMNARA_SAFETY_IDENTIFIER_KEY "'$(openssl rand -base64 32 | tr -d '\n')'"
fi

# OMNARA_PUBLIC_URL: manuell (--public-url) gewinnt; sonst automatisch an
# CT-IP/Port gekoppelt (DHCP-IP-Wechsel überlebt --update). Ein einmal manuell
# gesetzter Wert bleibt bei --update erhalten (Marker AUTO=0).
existing_public="$(dotenv_get OMNARA_PUBLIC_URL)"
existing_auto="$(dotenv_get OMNARA_INSTALLER_AUTO_PUBLIC_URL)"
if [[ "${PUBLIC_URL_GIVEN}" == "1" ]]; then
    dotenv_set OMNARA_PUBLIC_URL "${PUBLIC_URL}"
    dotenv_set OMNARA_INSTALLER_AUTO_PUBLIC_URL 0
    echo "    OMNARA_PUBLIC_URL (manuell): ${PUBLIC_URL}"
elif [[ "${fresh_env}" == "0" && "${existing_auto}" == "0" && -n "${existing_public}" ]]; then
    echo "    OMNARA_PUBLIC_URL bleibt (manuell gesetzt): ${existing_public}"
else
    dotenv_set OMNARA_PUBLIC_URL "${PUBLIC_URL}"
    dotenv_set OMNARA_INSTALLER_AUTO_PUBLIC_URL 1
    echo "    OMNARA_PUBLIC_URL (automatisch): ${PUBLIC_URL}"
fi

dotenv_set OMNARA_RELEASE "${OMNARA_RELEASE}"
dotenv_set GATEWAY_HOST_PORT "${UI_PORT}"
if [[ "${fresh_env}" == "1" ]]; then
    dotenv_set OMNARA_ALLOW_INSECURE_DEV_DEFAULTS 1
    dotenv_set OMNARA_EMAIL_DRIVER console
    dotenv_set OMNARA_AUTH_SIGNUP_ENABLED 1
    dotenv_set OMNARA_AUTH_PASSWORD_RESET_ENABLED 1
    dotenv_set OMNARA_LOG_LEVEL info
else
    [[ -n "$(dotenv_get OMNARA_LOG_LEVEL)" ]] || dotenv_set OMNARA_LOG_LEVEL info
    [[ -n "$(dotenv_get OMNARA_ALLOW_INSECURE_DEV_DEFAULTS)" ]] || dotenv_set OMNARA_ALLOW_INSECURE_DEV_DEFAULTS 1
    [[ -n "$(dotenv_get OMNARA_EMAIL_DRIVER)" ]] || dotenv_set OMNARA_EMAIL_DRIVER console
    [[ -n "$(dotenv_get OMNARA_AUTH_SIGNUP_ENABLED)" ]] || dotenv_set OMNARA_AUTH_SIGNUP_ENABLED 1
    [[ -n "$(dotenv_get OMNARA_AUTH_PASSWORD_RESET_ENABLED)" ]] || dotenv_set OMNARA_AUTH_PASSWORD_RESET_ENABLED 1
fi
chmod 600 .env
ok ".env bereit (chmod 600)"

echo ">>> Compose-Konfiguration validieren ..."
compose config -q || die "docker compose config meldet Fehler (.env/Compose prüfen).\n  Debug: cd ${APP_DIR} && docker compose -f compose.yaml -f compose.installer.yaml --profile app config"
ok "Compose-Konfiguration gültig"

echo ">>> systemd-Unit omnara.service schreiben ..."
mkdir -p /etc/systemd/system
cat > /etc/systemd/system/omnara.service <<'UNITEOF'
[Unit]
Description=Omnara – managed agent platform (Docker Compose, omnara-ai/omnara)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/omnara
ExecStart=/usr/bin/docker compose -f /opt/omnara/compose.yaml -f /opt/omnara/compose.installer.yaml --project-directory /opt/omnara -p omnara --profile app up -d
ExecStop=/usr/bin/docker compose -f /opt/omnara/compose.yaml -f /opt/omnara/compose.installer.yaml --project-directory /opt/omnara -p omnara --profile app down
Restart=no
TimeoutStartSec=900
TimeoutStopSec=180

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable omnara.service >/dev/null 2>&1 || true
ok "systemd-Unit omnara.service aktiviert"

echo ">>> Docker-Images ziehen (5 Omnara-Images + Postgres 18, Valkey, RustFS – dauert einige Minuten) ..."
pull_ok=0
for attempt in 1 2 3; do
    if compose pull; then
        pull_ok=1
        break
    fi
    echo "    Pull-Versuch ${attempt}/3 fehlgeschlagen – warte 10 s und retry ..."
    sleep 10
done
[[ "${pull_ok}" -eq 1 ]] || die "docker compose pull nach 3 Versuchen fehlgeschlagen.\n  Debug: cd ${APP_DIR} && docker compose -f compose.yaml -f compose.installer.yaml --profile app pull\n  (Exit 137 = OOM: CT-RAM erhöhen, z. B. --memory 6144)"
ok "Images gepullt"

echo ">>> Omnara-Stack starten (systemctl restart omnara → docker compose up -d) ..."
systemctl restart omnara

echo ">>> Warte auf API-Healthcheck (http://127.0.0.1:${UI_PORT}/healthz) ..."
health_ok=0
code="000"
for _ in $(seq 1 120); do
    code="$(curl -s -o /tmp/omnara-healthz.out --max-time 3 -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/healthz" || true)"
    if [[ "${code}" == "200" ]] && grep -q '"status":"ok"' /tmp/omnara-healthz.out 2>/dev/null; then
        health_ok=1
        break
    fi
    sleep 3
done
[[ "${health_ok}" -eq 1 ]] || die "API antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml --project-directory ${APP_DIR} -p omnara --profile app ps -a\n         docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml --project-directory ${APP_DIR} -p omnara --profile app logs --tail 60 api migrate postgres"
ok "API-Healthcheck OK (HTTP 200 auf /healthz)"

echo ">>> Warte auf Web-UI (http://127.0.0.1:${UI_PORT}/) ..."
ui_ok=0
code="000"
for _ in $(seq 1 60); do
    code="$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${UI_PORT}/" || true)"
    if [[ "${code}" =~ ^(200|301|302)$ ]]; then
        ui_ok=1
        break
    fi
    sleep 2
done
[[ "${ui_ok}" -eq 1 ]] || die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml --project-directory ${APP_DIR} -p omnara --profile app ps -a\n         docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml --project-directory ${APP_DIR} -p omnara --profile app logs --tail 60 web gateway"
ok "Web-UI antwortet (HTTP ${code})"

if ! provision_admin_account; then
    if [[ "${ACTION}" == "install" ]]; then
        die "Admin-Konto konnte nicht angelegt werden – bitte API-Logs prüfen:\n  docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml --project-directory ${APP_DIR} -p omnara --profile app logs --tail 80 api"
    fi
    warn "Admin-Konto nicht automatisch angelegt – bestehende Zugänge bleiben nutzbar."
fi

rm -f /tmp/omnara-healthz.out

echo ">>> Setup abgeschlossen (${ACTION})."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1" action="$2"
    header "⚙️  ${action} Omnara im Container ${ct_id} (Repo + ~8 Images – ca. 5–15 min)"
    local host_dns public_given_flag="0"
    host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    [[ -n "$host_dns" ]] || host_dns="1.1.1.1"
    if $PUBLIC_URL_GIVEN; then
        public_given_flag="1"
    fi
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    pct exec "$ct_id" -- env \
        APP_DIR="$APP_DIR" \
        OMNARA_RELEASE="$OMNARA_RELEASE" \
        UPSTREAM_OWNER="$UPSTREAM_OWNER" \
        UPSTREAM_REPO="$UPSTREAM_REPO" \
        UI_PORT="$UI_PORT" \
        PUBLIC_URL="$PUBLIC_URL" \
        PUBLIC_URL_GIVEN="$public_given_flag" \
        ADMIN_EMAIL="$ADMIN_EMAIL" \
        ADMIN_PASSWORD="$ADMIN_PASSWORD" \
        HOST_DNS="$host_dns" \
        ACTION="$action" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/omnara-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    CURRENT_STAGE="Verifikation"
    header "✅ Verifikation"
    CT_IP_ADDR="${CT_IP_ADDR:-$(get_ct_ip "$CT_ID")}"

    local tries=0
    while ! pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; do
        tries=$((tries + 1))
        if (( tries >= 30 )); then
            err "Service ${SERVICE_NAME} läuft nicht."
            pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>/dev/null || true
            pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 50 --no-pager 2>/dev/null || true
            die "Verifikation fehlgeschlagen – siehe Ausgabe oben."
        fi
        sleep 1
    done
    ok "Service ${SERVICE_NAME} ist aktiv (systemctl is-active)"

    local ps_out="" missing=""
    ps_out=$(pct exec "$CT_ID" -- docker compose -f "$APP_DIR/compose.yaml" -f "$APP_DIR/compose.installer.yaml" --project-directory "$APP_DIR" \
             -p omnara --profile app ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    local svc
    for svc in postgres redis rustfs api worker maintenance web gateway; do
        if ! grep -q "^${svc} " <<<"$ps_out"; then
            missing+="${svc} "
        fi
    done
    if [[ -n "$missing" ]]; then
        warn "Compose-Services fehlen/noch nicht oben: ${missing}"
        info "Debug: pct exec $CT_ID -- docker compose -f $APP_DIR/compose.yaml -f $APP_DIR/compose.installer.yaml -p omnara --profile app ps -a"
    else
        ok "Compose-Services laufen (postgres, redis, rustfs, api, worker, maintenance, web, gateway)"
    fi

    local code="000" body="" health_ok=0
    tries=0
    while true; do
        code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' \
               "http://${CT_IP_ADDR}:${UI_PORT}/healthz" 2>/dev/null || true)
        body=$(curl -s --max-time 5 "http://${CT_IP_ADDR}:${UI_PORT}/healthz" 2>/dev/null || true)
        if [[ "$code" == "200" ]] && grep -q '"status":"ok"' <<<"$body"; then
            health_ok=1
            break
        fi
        tries=$((tries + 1))
        if (( tries >= 30 )); then
            break
        fi
        sleep 2
    done
    if (( health_ok == 1 )); then
        ok "API-Healthcheck vom Host: HTTP 200 auf http://${CT_IP_ADDR}:${UI_PORT}/healthz"
    else
        warn "API-Healthcheck vom Host fehlgeschlagen (letzter Code: ${code:-unbekannt}; Body: ${body:-leer})"
        info "Prüfe CT-Firewall / Bridge: pct config $CT_ID | grep -E 'net0|firewall'"
        die "Installation unvollständig – API ist vom Proxmox-Host nicht erreichbar."
    fi

    local ui_code="000"
    ui_code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' \
              "http://${CT_IP_ADDR}:${UI_PORT}/" 2>/dev/null || true)
    if [[ "$ui_code" =~ ^(200|301|302)$ ]]; then
        ok "Web-UI vom Host erreichbar: http://${CT_IP_ADDR}:${UI_PORT}/ (HTTP ${ui_code})"
    else
        warn "Web-UI vom Host: HTTP ${ui_code:-unbekannt} (Gateway/Web-Container prüfen)"
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🤖  Omnara ist bereit!"

    local ct_ip="${CT_IP_ADDR:-$(get_ct_ip "$CT_ID")}"
    [[ -z "$ct_ip" ]] && ct_ip="<IP-ADRESSE>"
    local public_url=""
    public_url=$(pct exec "$CT_ID" -- sed -n 's/^OMNARA_PUBLIC_URL=//p' "$APP_DIR/.env" 2>/dev/null \
                 | head -1 | tr -d "'\"" || true)
    [[ -z "$public_url" ]] && public_url="http://${ct_ip}:${UI_PORT}"
    local env_release=""
    env_release=$(pct exec "$CT_ID" -- sed -n 's/^OMNARA_RELEASE=//p' "$APP_DIR/.env" 2>/dev/null \
                 | head -1 | tr -d "'\"" || true)
    [[ -z "$env_release" ]] && env_release="$OMNARA_RELEASE"
    local admin_email="" admin_password=""
    admin_email=$(pct exec "$CT_ID" -- sed -n 's/^OMNARA_ADMIN_EMAIL=//p' "$APP_DIR/admin-credentials.txt" 2>/dev/null \
                  | head -1 | tr -d "'\"" || true)
    admin_password=$(pct exec "$CT_ID" -- sed -n 's/^OMNARA_ADMIN_PASSWORD=//p' "$APP_DIR/admin-credentials.txt" 2>/dev/null \
                     | head -1 | tr -d "'\"" || true)

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:    ${public_url}${NC}"
    echo -e "  ${GREEN}  💻 LAN-URL:   http://${ct_ip}:${UI_PORT}${NC}"
    if [[ -n "$admin_email" && -n "$admin_password" ]]; then
        echo -e "  ${GREEN}  👤 Login:     ${admin_email}${NC}"
        echo -e "  ${GREEN}  🔐 Passwort:  ${admin_password}${NC}"
    fi
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Release:   ${env_release}${NC}"
    echo -e "  ${GREEN}  💾 Daten:     Docker-Volumes (postgres18-data, rustfs-data, memory-data) in ${APP_DIR}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    if [[ -n "$admin_email" && -n "$admin_password" ]]; then
        echo "  1. ${public_url} im Browser öffnen und mit den Login-Daten oben anmelden"
        echo "     (E-Mail + Passwort) – danach in der Onboarding-Konsole eine Organisation anlegen."
        echo "  2. Weitere Nutzer können sich per 'Sign up' registrieren; der Verifizierungs-Link"
        echo "     steht im Console-Mail-Log der API:"
        echo "     pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml -p omnara --profile app logs api | grep -A8 'Omnara auth email'"
        echo "  3. In der Konsole: Model Provider + Modelle anlegen (eigene Keys:"
        echo "     OpenAI/Anthropic/OpenRouter/Ollama), unter Machines den Daemon"
        echo "     verbinden (omnarad) bzw. Sandbox-Pool nutzen, beides mit dem Projekt teilen."
        echo "  4. CLI (Node 22+): npx omnara config --api-url ${public_url}/api/v1 --issuer-url ${public_url}"
        echo "                     npx omnara login"
    else
        echo "  1. ${public_url} im Browser öffnen und 'Sign up' wählen (E-Mail + Passwort)."
        echo "  2. Verifizierungs-Link aus den API-Logs holen (Console-Mail-Driver):"
        echo "     pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml -p omnara --profile app logs api | grep -A8 'Omnara auth email'"
        echo "     (oder live: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml -p omnara --profile app logs -f api)"
        echo "  3. In der Konsole: Model Provider + Modelle anlegen (eigene Keys:"
        echo "     OpenAI/Anthropic/OpenRouter/Ollama), unter Machines den Daemon"
        echo "     verbinden (omnarad) bzw. Sandbox-Pool nutzen, beides mit dem Projekt teilen."
        echo "  4. CLI (Node 22+): npx omnara config --api-url ${public_url}/api/v1 --issuer-url ${public_url}"
        echo "                     npx omnara login"
    fi
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:     ${ONE_LINER} --status"
    echo "  Update:     ${ONE_LINER} --update"
    echo "  Deinstall:  ${ONE_LINER} --uninstall"
    echo "  Stack-Logs: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yaml -f ${APP_DIR}/compose.installer.yaml --project-directory ${APP_DIR} -p omnara --profile app logs -f"
    echo ""
    warn "E-Mail läuft über den Console-Driver (OMNARA_EMAIL_DRIVER=console) und die"
    warn "Public-URL per LAN-HTTP – dafür ist OMNARA_ALLOW_INSECURE_DEV_DEFAULTS=1 gesetzt."
    warn "Die Secrets (Encryption-Keyring, Skill-Signing-Key) sind echtes, generiertes"
    warn "Material in ${APP_DIR}/.env (chmod 600). Für Internet-Exposition: HTTPS-Domain"
    warn "per --public-url setzen, SMTP statt Console in .env konfigurieren (siehe"
    warn "docs/self-hosting/configuration.mdx) und OMNARA_ALLOW_INSECURE_DEV_DEFAULTS entfernen."
    if [[ -n "$admin_email" ]]; then
        warn "Admin-Zugang liegt root-only in ${APP_DIR}/admin-credentials.txt (chmod 600)."
        warn "Passwort nach dem Erst-Login in der UI ändern, falls gewünscht."
    fi
    warn "Daten liegen in Docker-Volumes – --update erhält sie, pct destroy löscht sie."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – empfohlen: DHCP-Reservierung im Router (stabile IP)."
    fi
    warn "Erster Start braucht 4 GB RAM (Default); bei OOM (Exit 137) --memory erhöhen."
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    CURRENT_STAGE="Installation"
    header "🤖 Installiere Omnara (LXC, Docker-in-LXC, omnara-ai/omnara)"
    info "Installer-Version: v${INSTALLER_VERSION} | Omnara-Pin: ${OMNARA_RELEASE}"

    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    if [[ -n "$CT_ID" ]]; then
        validate_ctid "$CT_ID" || exit 1
    else
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi

    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD="omnara-$(date +%s)"
    fi

    select_storage
    select_template
    create_container
    verify_ct_started "$CT_ID"
    wait_for_ct_network "$CT_ID"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_IP" ]]; then
        CT_IP_ADDR="${CT_IP%%/*}"
    fi
    verify_ct_dns "$CT_ID"

    if ! $PUBLIC_URL_GIVEN; then
        PUBLIC_URL="http://${CT_IP_ADDR}:${UI_PORT}"
    fi
    run_inner_setup "$CT_ID" "install"
    verify_installation
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    CURRENT_STAGE="Update"
    header "🔄 Update Omnara (Pin ${OMNARA_RELEASE}; .env/Secrets/Daten bleiben)"

    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"
    CT_IP_ADDR=$(get_ct_ip "$ct_id")
    [[ -n "$CT_IP_ADDR" ]] || die "Container-IP konnte nicht ermittelt werden."

    if ! $PORT_GIVEN; then
        local env_port
        env_port=$(pct exec "$ct_id" -- sed -n 's/^GATEWAY_HOST_PORT=//p' "$APP_DIR/.env" 2>/dev/null \
                   | head -1 | tr -d "'\"" || true)
        if [[ "$env_port" =~ ^[0-9]+$ ]]; then
            UI_PORT="$env_port"
        fi
    fi
    if ! $PUBLIC_URL_GIVEN; then
        PUBLIC_URL="http://${CT_IP_ADDR}:${UI_PORT}"
    fi

    run_inner_setup "$ct_id" "update"
    verify_installation

    ok "Update abgeschlossen – .env, Secrets und Docker-Volumes (Daten) blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    CURRENT_STAGE="Uninstall"
    header "🗑️  Deinstalliere Omnara"

    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Agents, Postgres, RustFS-Blobs, Memory (Docker-Volumes)."
    if ! $ASSUME_YES; then
        if (( NON_INTERACTIVE )); then
            die "Nicht-interaktiv ohne --yes – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        [[ "$answer" != "ja" ]] && { info "Abgebrochen – nichts gelöscht."; return 0; }
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    CURRENT_STAGE="Status"
    header "📊 Status Omnara"
    info "Installer-Version: v${INSTALLER_VERSION} | Omnara-Pin: ${OMNARA_RELEASE}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    printf '  CTID       : %s\n  Status     : %s\n' "$CT_ID" "${state:-unbekannt}"
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Stack/Web-UI nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    CT_IP_ADDR=$(get_ct_ip "$ct_id")
    local env_port env_public
    env_port=$(pct exec "$ct_id" -- sed -n 's/^GATEWAY_HOST_PORT=//p' "$APP_DIR/.env" 2>/dev/null \
               | head -1 | tr -d "'\"" || true)
    if [[ "$env_port" =~ ^[0-9]+$ ]]; then
        UI_PORT="$env_port"
    fi
    env_public=$(pct exec "$ct_id" -- sed -n 's/^OMNARA_PUBLIC_URL=//p' "$APP_DIR/.env" 2>/dev/null \
                 | head -1 | tr -d "'\"" || true)

    printf '  IP         : %s\n' "${CT_IP_ADDR:-unbekannt}"
    printf '  URL        : %s\n' "${env_public:-http://${CT_IP_ADDR:-<ip>}:${UI_PORT}}"

    local admin_email=""
    admin_email=$(pct exec "$ct_id" -- sed -n 's/^OMNARA_ADMIN_EMAIL=//p' "$APP_DIR/admin-credentials.txt" 2>/dev/null \
                  | head -1 | tr -d "'\"" || true)
    if [[ -n "$admin_email" ]]; then
        printf '  Admin      : %s (Passwort in %s/admin-credentials.txt)\n' "$admin_email" "$APP_DIR"
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet omnara 2>/dev/null; then
        ok "Service:   omnara läuft (systemctl is-active)"
    else
        err "Service:   omnara läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u omnara -e"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose -f "$APP_DIR/compose.yaml" -f "$APP_DIR/compose.installer.yaml" --project-directory "$APP_DIR" \
             -p omnara --profile app ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | wc -l) Container – $(echo "$ps_out" | awk '{print $1}' | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    local code="000"
    if [[ -n "${CT_IP_ADDR:-}" ]]; then
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
               "http://${CT_IP_ADDR}:${UI_PORT}/healthz" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            ok "Health:    http://${CT_IP_ADDR}:${UI_PORT}/healthz (HTTP 200)"
        else
            warn "Health:    HTTP ${code:-unbekannt} von http://${CT_IP_ADDR}:${UI_PORT}/healthz"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi

    local env_release=""
    env_release=$(pct exec "$ct_id" -- sed -n 's/^OMNARA_RELEASE=//p' "$APP_DIR/.env" 2>/dev/null \
                 | head -1 | tr -d "'\"" || true)
    info "Release:   ${env_release:-unbekannt} (Installer-Pin ${OMNARA_RELEASE})"
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"
if ! $UNINSTALL && ! $STATUS_CHECK && [[ -z "$ADMIN_PASSWORD" ]]; then
    ADMIN_PASSWORD=$(gen_admin_password) || die "Admin-Passwort konnte nicht generiert werden (openssl fehlt?) – bitte --admin-password setzen."
fi
TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
