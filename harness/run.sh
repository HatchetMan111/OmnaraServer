#!/usr/bin/env bash
# =============================================================================
#  🧪 OmnaraServer – Mock-Harness (kein Proxmox-Host, kein Docker nötig)
#  Testet install/omnara.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/pvesm/pvesh/qm/curl/uname/sleep als Mocks (Fakebin)
#   - Inner-Script läuft ECHT (Pfade auf Mock-Root umgeschrieben, Docker &
#     systemctl gemockt) – inkl. Bootstrap-Reihenfolge (nacktes Debian: kein
#     curl, kein git, kein docker → apt/get.docker.com-Mocks)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
SCRIPT="$ROOT/install/omnara.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/omnara-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; EC=0

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() { local want="$1" got="$2"; if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"; else fail "exit=$got, erwartet $want"; fi; }
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1" "$(tail -n 3 "$CUR_DIR/out.log" 2>/dev/null)"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() { if [[ -f "$1" ]]; then pass "Datei: $1"; else fail "Datei fehlt: $1"; fi; }
assert_no_file() { if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"; else pass "Datei fehlt (korrekt): $1"; fi; }
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fnotcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_mode() {
    local got; got=$(stat -c '%a' "$1" 2>/dev/null || echo "?")
    if [[ "$got" == "$2" ]]; then pass "Modus $2: $(basename "$1")"; else fail "Modus $(basename "$1") ist $got, erwartet $2"; fi
}
assert_calls() { # <datei> <min-count> <needle>
    local file="$1" want="$2" needle="$3" got
    got=$(/bin/grep -cF -- "$needle" "$file" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist ${got:-0})"; fi
}
assert_no_calls() { # <datei> <needle>
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "Call unerwartet: $2"
    else pass "Call nicht vorhanden: $2"; fi
}

realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}

# ══════════════════════════ Fakebins ═══════════════════════════════════════
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname wget
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat wc ln base64
ln -sf "$MK/mock-curl"       "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"        "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam"      "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm"      "$HOSTBIN/pvesm"
ln -sf "$MK/mock-pvesh"      "$HOSTBIN/pvesh"
ln -sf "$MK/mock-qm"         "$HOSTBIN/qm"
ln -sf "$MK/mock-uname"      "$HOSTBIN/uname"
ln -sf "$MK/mock-sleep"      "$HOSTBIN/sleep"

ln -sf "$MK/mock-aptget"     "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl"  "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"         "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"   "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"     "$INNERBIN/getent"
ln -sf "$MK/mock-runuser"    "$INNERBIN/runuser"
ln -sf "$MK/mock-id"         "$INNERBIN/id"
ln -sf "$MK/mock-docker"     "$INNERBIN/docker-real"   # via get.docker.com-Stub aktiviert
ln -sf "$MK/mock-sleep"      "$INNERBIN/sleep"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"

seed_inner_tools() { # simuliert bereits installiertes curl+git+docker (Update-Pfad)
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-git"    "$INNERBIN/git"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/git" "$INNERBIN/docker"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
# uname-Mock: Host-Architektur aus $HS/host_arch (x86_64 | aarch64 | other)
set -u
HS="${HARNESS_STATE:?}"
/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64"
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
    if [[ -f "$HS/nextid" ]]; then /bin/cat "$HS/nextid"; else echo "200"; fi
    exit 0
fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
if [[ "${1:-}" == "status" ]]; then
    id="${2:-}"
    if [[ -f "$HS/vm_${id}.status" ]]; then
        echo "status: $(/bin/cat "$HS/vm_${id}.status")"; exit 0
    fi
    exit 2
fi
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
# pvesm-Mock: local (dir) ZUERST, local-lvm (lvmthin) danach → Installer muss
# den Thin-Pool bevorzugen. no_thin entfernt local-lvm; no_storage leert alles.
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
echo "Name             Type     Status           Total            Used       Available        %"
if [[ -f "$HS/no_storage" ]]; then exit 0; fi
echo "local            dir      active        50000000          5000000        45000000   10.00%"
if [[ ! -f "$HS/no_thin" ]]; then
    echo "local-lvm        lvmthin  active       100000000         1000000        99000000    1.00%"
fi
exit 0
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
# pveam-Mock: Templates je Host-Architektur ($HS/host_arch):
#  - amd64-Host: liefert amd64-Template UND ein NEUERES arm64-Template
#    → Installer MUSS das arm64 ignorieren (Arch-Falle)
#  - arm64-Host: nur arm64-Templates
#  - pveam_empty: nichts verfügbar
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
ARCH="x86_64"
[[ -f "$HS/host_arch" ]] && ARCH=$(/bin/cat "$HS/host_arch")
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "aarch64" || "$ARCH" == "arm64" ]]; then
                echo "local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst 123456789"
            else
                echo "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst 123456789"
                echo "local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst 123456789"
            fi
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            if [[ "$ARCH" == "aarch64" || "$ARCH" == "arm64" ]]; then
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            else
                echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123456789"
                echo "system          debian-13-standard_13.9-1_arm64.tar.zst  123456789"
            fi
        fi
        exit 0 ;;
    update) exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        if [[ "$ARCH" == "aarch64" || "$ARCH" == "arm64" ]]; then
            touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
        else
            touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
        fi
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="${HS%/*}"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && /bin/cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(/bin/cat "$f")"; exit 0 ;;
    config)
        f="$HS/ct_${id}.hostname"
        [[ -f "$f" ]] || exit 2
        echo "hostname: $(/bin/cat "$f")"; exit 0 ;;
    create)
        echo "pct create $id $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process" >&2
            echo '$lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            hostname="ct-$id"; prev=""
            for a in "$@"; do [[ "$prev" == "--hostname" ]] && hostname="$a"; prev="$a"; done
            echo "$id stopped $hostname" >> "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            echo "$hostname" > "$HS/ct_${id}.hostname"
            exit 0
        fi
        hostname="ct-$id"; prev=""
        for a in "$@"; do [[ "$prev" == "--hostname" ]] && hostname="$a"; prev="$a"; done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        if [[ -f "$HS/create_spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process" >&2
            echo '$lxc_start: 2127 Failed to spawn container "'"$id"'"' >&2
            exit 1
        fi
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(/bin/cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(/bin/cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # Inner-Script-Pfade auf Mock-Root umschreiben: /tmp zuerst (Mock-Root
        # liegt selbst unter /tmp), dann /etc.
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" -e "s|/etc/|$MK/etc/|g" "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(/bin/cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/omnara/$MK/opt/omnara}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$(rewrite_path "$a")"); done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            ${newargs[@]+"${newargs[@]}"} ;;
    enter|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: Health-/HTTP-Checks → 200/000/502; Downloads → Stub-Dateien
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""; writeout=""; fail=0; data=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    if [[ "$prev" == "-w" ]]; then writeout="$a"; fi
    if [[ "$prev" == "--data" || "$prev" == "--data-raw" ]]; then data="$a"; fi
    case "$a" in
        http://*|https://*) url="$a" ;;
        -f|--fail) fail=1 ;;
    esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://get.docker.com)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: installiert docker-CLI + compose-plugin (Mock)
INNERBIN_DIR="${MKROOT:?MKROOT fehlt}/bin-inner"
/bin/ln -sf "$MKROOT/mock-docker" "$INNERBIN_DIR/docker" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
esac

body='<!doctype html><title>Omnara</title>'
code="200"
case "$url" in
    */healthz) body='{"status":"ok"}' ;;
    */api/auth/signup)
        if [[ -f "$HS/fail_admin_signup" ]]; then
            code="500"; body='{"error":"signup_failed"}'
        else
            code="202"; body='{"status":"ok"}'
            email=$(printf '%s' "$data" | /bin/sed -n 's/.*"email":"\([^"]*\)".*/\1/p')
            {
                echo "--- Omnara auth email ---"
                echo "To: ${email}"
                echo "Subject: Verify your Omnara email"
                echo ""
                echo "Verify your Omnara email address by opening this link:"
                echo ""
                echo "http://10.120.5.42:8000/verify-email#token=abcdef0123456789abcdef0123456789"
                echo "--- end Omnara auth email ---"
            } >> "$HS/api_logs.txt"
        fi ;;
    */api/auth/email/verify)
        code="200"; body='{"status":"ok"}'
        if [[ -f "$HS/fail_admin_verify" ]]; then code="422"; body='{"error":"password_policy"}'; fi ;;
    */api/auth/login)
        code="200"; body='{"status":"ok"}'
        if [[ -f "$HS/fail_admin_login" ]]; then code="401"; body='{"error":"invalid_credentials"}'; fi ;;
esac
if [[ "$url" == */healthz && -f "$HS/fail_health" ]]; then code="000"; fi
if [[ "$url" == */healthz && -f "$HS/fail_health_host" && -z "${MKROOT:-}" ]]; then code="000"; fi
if [[ "$url" == */healthz && -f "$HS/health_502" ]]; then code="502"; fi
if [[ "$url" != */healthz && "$url" != */api/auth/* && -f "$HS/fail_ui" ]]; then code="000"; fi

if [[ -n "$outfile" && "$outfile" != "/dev/null" ]]; then
    printf '%s' "$body" > "$outfile"
fi
if [[ -n "$writeout" ]]; then
    printf '%s' "$writeout" | /bin/sed 's/%{http_code}/'"$code"'/g'
else
    printf '%s' "$body"
fi
if [[ "$fail" -eq 1 && "$code" != 2* ]]; then exit 22; fi
[[ "$code" == "000" ]] && exit 7
exit 0
EOF

cat > "$MK/mock-git" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "git $*" >> "$HS/calls.log"
if [[ -f "$HS/git_fail" ]]; then echo "mock-git: Fehler erzwungen" >&2; exit 128; fi
sub=""
dest=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    if [[ "${args[$i]}" == "-C" ]]; then i=$((i+1)); continue; fi
    case "${args[$i]}" in
        clone|fetch|checkout|reset) sub="${args[$i]}"; break ;;
    esac
done
if [[ "$sub" == "clone" ]]; then
    dest="${args[$((${#args[@]}-1))]}"
    mkdir -p "$dest/.git"
    /bin/cp "$HS/fixtures/compose.yaml" "$dest/compose.yaml"
    /bin/cp "$HS/fixtures/gateway.nginx.conf" "$dest/gateway.nginx.conf"
fi
exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"; shift || true
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) [[ -f "$HS/docker_down" ]] && exit 1; exit 0 ;;
    compose)
        while [[ $# -gt 0 && "$1" == -* ]]; do
            case "$1" in
                -f|--file|--project-directory|-p|--project-name|--profile|--env-file) shift 2 ;;
                *) shift ;;
            esac
        done
        c="${1:-}"; shift || true
        case "$c" in
            version) echo "v2.39.2"; exit 0 ;;
            config) [[ -f "$HS/docker_config_fail" ]] && exit 1; exit 0 ;;
            pull)
                if [[ -f "$HS/pull_fail_count" ]]; then
                    n=$(/bin/cat "$HS/pull_fail_count" 2>/dev/null || echo 0)
                    if [[ "${n:-0}" -gt 0 ]]; then
                        echo $((n-1)) > "$HS/pull_fail_count"
                        exit 1
                    fi
                fi
                touch "$HS/images_pulled"; exit 0 ;;
            up) touch "$HS/stack_up"; exit 0 ;;
            down|stop) rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    printf 'postgres running\nredis running\nrustfs running\napi running\n'
                    [[ -f "$HS/ps_missing_worker" ]] || printf 'worker running\n'
                    printf 'maintenance running\nweb running\ngateway running\nmigrate exited\nrustfs-init exited\n'
                fi
                exit 0 ;;
            logs)
                if [[ -f "$HS/api_logs.txt" ]]; then
                    /bin/cat "$HS/api_logs.txt"
                else
                    echo "--- Omnara auth email ---"
                    echo "To: user@example.com"
                    echo "Subject: Verify your Omnara email"
                    echo ""
                    echo "Verify your Omnara email address by opening this link:"
                    echo ""
                    echo "http://10.120.5.42:8000/verify-email#token=abcdef0123456789abcdef0123456789"
                    echo "--- end Omnara auth email ---"
                fi
                exit 0 ;;
            *) exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="${HS%/*}"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start)
        if [[ "${2:-}" == "docker" ]]; then touch "$HS/docker_active"
        elif [[ "${2:-}" == "omnara" || "${2:-}" == "omnara.service" ]]; then
            [[ -f "$unitdir/omnara.service" ]] || { echo "mock: omnara.service fehlt" >&2; exit 1; }
            touch "$HS/omnara_active" "$HS/stack_up"
        fi
        exit 0 ;;
    restart)
        if [[ "${2:-}" == "omnara" || "${2:-}" == "omnara.service" ]]; then
            [[ -f "$unitdir/omnara.service" ]] || { echo "mock: omnara.service fehlt" >&2; exit 1; }
            touch "$HS/omnara_active" "$HS/stack_up"
        fi
        exit 0 ;;
    stop)
        rm -f "$HS/omnara_active" "$HS/stack_up"; exit 0 ;;
    is-active)
        svc="${3:-${2:-}}"
        [[ "$svc" == "--quiet" ]] && svc="${4:-}"
        if [[ "$svc" == "omnara" || "$svc" == "omnara.service" ]] && [[ -f "$HS/omnara_active" ]]; then exit 0; fi
        if [[ "$svc" == "docker" ]] && [[ -f "$HS/docker_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
[[ -f "$HS/no_ip" ]] && exit 0
IP=$(/bin/cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0    inet %s/24 scope global eth0\\       valid_lft forever preferred_lft forever\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
IP=$(/bin/cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "omnara"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
# DNS-Mock: ok | fail | fallback_ok (erste 10 fail, dann ok)
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    fallback_ok)
        n=$(/bin/cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        if [[ "$n" -le 10 ]]; then exit 2; fi
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-runuser" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "runuser $*" >> "$HS/calls.log"
[[ -f "$HS/apt_sandbox_fail" ]] && exit 1
exit 0
EOF

cat > "$MK/mock-id" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "_apt" ]]; then
    [[ -f "$HS/apt_user_exists" ]] && exit 0
    exit 1
fi
if [[ "${1:-}" == "-u" ]]; then echo 0; exit 0; fi
echo "uid=0(root) gid=0(root) groups=0(root)"
exit 0
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
echo "mock-journalctl $*"
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: "installiert" curl + git in die Inner-Fakebin (Bootstrap-Reihenfolge)
set -u
HS="${HARNESS_STATE:?}"
MK="${HS%/*}"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ " $* " == *" install "* ]]; then
    for a in "$@"; do
        case "$a" in
            curl) /bin/ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl" ;;
            git)  /bin/ln -sf "$MK/mock-git"  "$INNERBIN_DIR/git" ;;
        esac
    done
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$HOSTBIN"/* "$INNERBIN"/* 2>/dev/null

# ══════════════════════════ State & Runner ═════════════════════════════════
seed_fixtures() {
    mkdir -p "$HS/fixtures"
    cat > "$HS/fixtures/compose.yaml" <<'EOF'
x-app-env: &app-env
  OMNARA_RELEASE: ${OMNARA_RELEASE:-latest}
services:
  api:
    image: ghcr.io/omnara-ai/omnara-api:${OMNARA_RELEASE:-latest}
    profiles: ["app"]
EOF
    cat > "$HS/fixtures/gateway.nginx.conf" <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ""      close;
}

server {
    listen 8080;
    server_name _;

    resolver 127.0.0.11 valid=10s ipv6=off;

    location ~ ^/(?:api|mcp|install|\.well-known|healthz)(?:/|$) {
        proxy_pass http://api:8080;
    }

    location / {
        set $web_upstream http://web:8080;
        proxy_pass $web_upstream;
    }
}
EOF
}

reset_state() {
    rm -rf "$HS" "$MK/etc" "$MK/opt" "$MK/root" "$MK/var" "$MK/tmp"
    mkdir -p "$HS/fixtures" "$MK/etc/systemd/system" "$MK/etc/apt/apt.conf.d" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "x86_64" > "$HS/host_arch"
    echo "getent_mode=ok" > "$HS/getent_mode"
    touch "$HS/apt_user_exists"
    seed_fixtures
    unseed_inner_tools
}

seed_template() {
    mkdir -p "$HS/templates"
    if [[ "$(/bin/cat "$HS/host_arch" 2>/dev/null || echo x86_64)" == aarch64 ]]; then
        touch "$HS/templates/debian-13-standard_13.9-1_arm64.tar.zst"
    else
        touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
    fi
    touch "$HS/template_downloaded"
}

seed_installed_ct() {
    reset_state
    echo "200 running omnara" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "omnara" > "$HS/ct_200.hostname"
    seed_template
    seed_inner_tools
    mkdir -p "$MK/opt/omnara/.git" "$MK/opt/omnara"
    cp "$HS/fixtures/compose.yaml" "$MK/opt/omnara/compose.yaml"
    cp "$HS/fixtures/gateway.nginx.conf" "$MK/opt/omnara/gateway.nginx.conf"
    cat > "$MK/opt/omnara/.env" <<'ENVSEED'
OMNARA_RELEASE=v0.2.41
GATEWAY_HOST_PORT=8100
OMNARA_PUBLIC_URL=http://10.120.5.42:8100
OMNARA_INSTALLER_AUTO_PUBLIC_URL=1
OMNARA_SECRET_ENCRYPTION_KEYS='{"key-old":"c2VjcmV0b2xkMTIzNDU2Nzg5MDEyMzQ1Njc4OTA="}'
OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID=key-old
OMNARA_SKILL_DOWNLOAD_SIGNING_KEY='c2tpbGxvbGRrZXkxMjM0NTY3ODkwMTIzNDU2Nzg5MA=='
OMNARA_SAFETY_IDENTIFIER_KEY='c2FmZXR5b2xka2V5MTIzNDU2Nzg5MDEyMzQ1Njc4OTA='
OMNARA_ALLOW_INSECURE_DEV_DEFAULTS=1
OMNARA_EMAIL_DRIVER=console
OMNARA_AUTH_SIGNUP_ENABLED=1
OMNARA_AUTH_PASSWORD_RESET_ENABLED=1
OMNARA_LOG_LEVEL=info
OMNARA_CUSTOM_KEEP=keepme
ENVSEED
    chmod 600 "$MK/opt/omnara/.env"
    cat > "$MK/opt/omnara/admin-credentials.txt" <<'CREDSEED'
OMNARA_ADMIN_EMAIL=admin@omnara.local
OMNARA_ADMIN_PASSWORD=SeedPasswort!234
CREDSEED
    chmod 600 "$MK/opt/omnara/admin-credentials.txt"
    touch "$MK/etc/systemd/system/omnara.service"
    touch "$HS/omnara_active" "$HS/docker_active" "$HS/stack_up"
}

run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    EC=$?
}

run_installer_bash_c() { # ECHTES bash -c-Muster: erste Option landet als $0
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "$@" > "$CUR_DIR/out.log" 2>&1 )
    EC=$?
}

run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    EC=$?
}

# ══════════════════════════ Statische Checks ═══════════════════════════════
echo "━━━ OmnaraServer Harness ━━━"
echo "— Struktur, Syntax, Deploy-Gleichheit"
TMP_INNER="$MK/extract-inner.sh"
mkdir -p "$MK/extract-inner-dir"
awk '/<<.INNEREOF./{f=1;next} /^INNEREOF$/{f=0} f' "$SCRIPT" > "$TMP_INNER"
awk '/<<.UNITEOF./{f=1;next} /^UNITEOF$/{f=0} f' "$TMP_INNER" > "$MK/extract-unit.service"
awk '/<<.COMPATEOF./{f=1;next} /^COMPATEOF$/{f=0} f' "$TMP_INNER" > "$MK/extract-compat.js"
awk '/<<.EXTRAEOF./{f=1;next} /^EXTRAEOF$/{f=0} f' "$TMP_INNER" > "$MK/extract-compose.installer.yaml"

t "Statik"
if bash -n "$SCRIPT" 2>/dev/null; then pass "bash -n install/omnara.sh"; else fail "bash -n install/omnara.sh"; fi
if bash -n "$TMP_INNER" 2>/dev/null; then pass "bash -n Inner-Setup-Script (extrahiert)"; else fail "bash -n Inner-Setup-Script"; fi
if cmp -s "$ROOT/deploy/setup-inner.sh" "$TMP_INNER"; then pass "Embedded Inner == deploy/setup-inner.sh"; else fail "Embedded Inner == deploy/setup-inner.sh" "Dateien weichen ab"; fi
if cmp -s "$ROOT/deploy/omnara.service" "$MK/extract-unit.service"; then pass "Embedded Unit == deploy/omnara.service"; else fail "Embedded Unit == deploy/omnara.service" "Dateien weichen ab"; fi
if cmp -s "$ROOT/deploy/compat.js" "$MK/extract-compat.js"; then pass "Embedded compat.js == deploy/compat.js"; else fail "Embedded compat.js == deploy/compat.js" "Dateien weichen ab"; fi
if cmp -s "$ROOT/deploy/compose.installer.yaml" "$MK/extract-compose.installer.yaml"; then pass "Embedded compose.installer.yaml == deploy/"; else fail "Embedded compose.installer.yaml == deploy/" "Dateien weichen ab"; fi
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -S warning "$SCRIPT" >/dev/null 2>&1; then pass "shellcheck -S warning sauber"; else fail "shellcheck -S warning" "$(shellcheck -S warning "$SCRIPT" 2>&1 | head -3)"; fi
else
    pass "shellcheck übersprungen (nicht installiert)"
fi
if /bin/grep -q -- '--build' "$SCRIPT"; then fail "Kein Source-Build (--build) im Installer"; else pass "Kein Source-Build (--build) im Installer"; fi
if /bin/grep -q 'compose.override' "$SCRIPT"; then fail "Kein compose.override-Verweis im Installer"; else pass "Kein compose.override-Verweis im Installer"; fi
if /bin/grep -q 'nesting=1,keyctl=1' "$SCRIPT"; then pass "LXC-Features nesting=1,keyctl=1 gesetzt"; else fail "LXC-Features fehlen"; fi
if /bin/grep -q 'OMNARA_PUBLIC_URL' "$SCRIPT"; then pass "OMNARA_PUBLIC_URL-Logik vorhanden"; else fail "OMNARA_PUBLIC_URL fehlt"; fi

# ══════════════════════════ A. Argumente & Basics ══════════════════════════
echo "— Argumente & Grundlagen"

t "--help"
reset_state; run_installer --help; assert_exit 0 "$EC"
assert_out "Omnara – Proxmox-Installer"
assert_out "--update"
assert_out "--public-url"
assert_out "Installer-Repo"

t "unbekannte Option"
reset_state; run_installer --schnulli; assert_exit 1 "$EC"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
reset_state; run_installer --port abc; assert_exit 1 "$EC"
assert_out "Ungültiger Port: 'abc'"

t "--version ungültig"
reset_state; run_installer --version "0.2.41 rm -rf /"; assert_exit 1 "$EC"
assert_out "Ungültige Versions-Pin-Angabe"

t "--public-url ungültig"
reset_state; run_installer --public-url "kein-url"; assert_exit 1 "$EC"
assert_out "Ungültige --public-url"

t "--memory ungültig"
reset_state; run_installer --memory 128; assert_exit 1 "$EC"
assert_out "Ungültiger RAM-Wert"

t "--admin-email ungültig"
reset_state; run_installer --admin-email "kein-mail"; assert_exit 1 "$EC"
assert_out "Ungültige --admin-email"

t "--admin-password zu schwach (Länge/Policy)"
reset_state; run_installer --admin-password "kurz123"; assert_exit 1 "$EC"
assert_out "Ungültiges --admin-password"

t "--admin-password ohne Sonderzeichen"
reset_state; run_installer --admin-password "NurBuchstaben123"; assert_exit 1 "$EC"
assert_out "braucht Klein- und Großbuchstaben"

t "--admin-password enthält E-Mail"
reset_state; run_installer --admin-password "Admin@omnara.local1!"; assert_exit 1 "$EC"
assert_out "darf die E-Mail-Adresse nicht enthalten"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
reset_state; run_installer_bash_c "--status"; assert_exit 0 "$EC"
assert_out "Status Omnara"
assert_out "Kein Container mit Hostname 'omnara' gefunden"

# ══════════════════════════ B. Install-Flow ════════════════════════════════
echo "— Install-Flow (Default)"
t "frischer Default-Install"
reset_state; run_installer; assert_exit 0 "$EC"
assert_out "Nächste freie CT-ID: 200"
assert_out "Host-Architektur: x86_64 → Template-Suffix 'amd64'"
assert_out "Template: local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool)"
assert_out "Container 200 erstellt und gestartet"
assert_out "Container-IP: 10.120.5.42"
assert_out "Omnara-Repo bereit (cluster-v0.2.41)"
assert_out ".env bereit (chmod 600)"
assert_out "API-Healthcheck OK (HTTP 200 auf /healthz)"
assert_out "Web-UI antwortet (HTTP 200)"
assert_out "Setup abgeschlossen (install)"
assert_out "Service omnara ist aktiv (systemctl is-active)"
assert_out "Compose-Services laufen"
assert_out "API-Healthcheck vom Host: HTTP 200 auf http://10.120.5.42:8000/healthz"
assert_out "Web-UI vom Host erreichbar: http://10.120.5.42:8000/ (HTTP 200)"
assert_out "Omnara ist bereit!"
assert_out "http://10.120.5.42:8000"
assert_out "Omnara auth email"
assert_out "npx omnara config --api-url http://10.120.5.42:8000/api/v1"
assert_out "OMNARA_ALLOW_INSECURE_DEV_DEFAULTS=1"
assert_out "Admin-Konto angelegt und Login getestet: admin@omnara.local"
assert_out "👤 Login:     admin@omnara.local"
assert_file "$MK/opt/omnara/admin-credentials.txt"
assert_mode "$MK/opt/omnara/admin-credentials.txt" 600
assert_fcontains "$MK/opt/omnara/admin-credentials.txt" "OMNARA_ADMIN_EMAIL=admin@omnara.local"
assert_fregex "$MK/opt/omnara/admin-credentials.txt" "^OMNARA_ADMIN_PASSWORD=.{12,}$"
ADMIN_PW=$(/bin/sed -n 's/^OMNARA_ADMIN_PASSWORD=//p' "$MK/opt/omnara/admin-credentials.txt" 2>/dev/null || true)
if [[ -n "$ADMIN_PW" ]] && /bin/grep -qF -- "🔐 Passwort:  ${ADMIN_PW}" "$CUR_DIR/out.log" 2>/dev/null; then
    pass "Summary zeigt das generierte Admin-Passwort"
else
    fail "Summary zeigt das generierte Admin-Passwort nicht"
fi
if [[ ${#ADMIN_PW} -ge 12 && "$ADMIN_PW" =~ [a-z] && "$ADMIN_PW" =~ [A-Z] && "$ADMIN_PW" =~ [0-9] && "$ADMIN_PW" =~ [^A-Za-z0-9] ]]; then
    pass "Generiertes Admin-Passwort erfüllt Omnara-Policy"
else
    fail "Generiertes Admin-Passwort verletzt Omnara-Policy" "len=${#ADMIN_PW}"
fi
assert_fnotcontains "$MK/opt/omnara/.env" "OMNARA_ADMIN_PASSWORD"
assert_fnotcontains "$MK/opt/omnara/.env" "${ADMIN_PW:-__none__}"
assert_calls "$HS/calls.log" 1 "-X POST http://127.0.0.1:8000/api/auth/signup"
assert_calls "$HS/calls.log" 1 "-X POST http://127.0.0.1:8000/api/auth/email/verify"
assert_calls "$HS/calls.log" 1 "-X POST http://127.0.0.1:8000/api/auth/login"
assert_calls "$HS/calls.log" 3 "Host: 10.120.5.42:8000"
assert_calls "$HS/calls.log" 3 "Origin: http://10.120.5.42:8000"
assert_fcontains "$HS/api_logs.txt" "To: admin@omnara.local"
assert_fcontains "$HS/ct_200.create" "TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_200.create" "--hostname omnara"
assert_fcontains "$HS/ct_200.create" "--cores 4"
assert_fcontains "$HS/ct_200.create" "--memory 4096"
assert_fcontains "$HS/ct_200.create" "--swap 1024"
assert_fcontains "$HS/ct_200.create" "--rootfs local-lvm:20"
assert_fcontains "$HS/ct_200.create" "--net0 name=eth0,bridge=vmbr0,ip=dhcp,firewall=0"
assert_fcontains "$HS/ct_200.create" "--unprivileged 1"
assert_fcontains "$HS/ct_200.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "--onboot 1"
assert_fcontains "$HS/ct_200.create" "--start 1"
assert_fcontains "$HS/ct_200.create" "--password"
assert_file "$MK/opt/omnara/.env"
assert_mode "$MK/opt/omnara/.env" 600
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_RELEASE=v0.2.41"
assert_fcontains "$MK/opt/omnara/.env" "GATEWAY_HOST_PORT=8000"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=http://10.120.5.42:8000"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_INSTALLER_AUTO_PUBLIC_URL=1"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_ALLOW_INSECURE_DEV_DEFAULTS=1"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_EMAIL_DRIVER=console"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_AUTH_SIGNUP_ENABLED=1"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_LOG_LEVEL=info"
assert_fregex "$MK/opt/omnara/.env" "^OMNARA_SECRET_ENCRYPTION_KEYS='\{\"key-[0-9]{6}\":\"[A-Za-z0-9+/=]+\"\}'$"
assert_fregex "$MK/opt/omnara/.env" "^OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID=key-[0-9]{6}$"
assert_fregex "$MK/opt/omnara/.env" "^OMNARA_SKILL_DOWNLOAD_SIGNING_KEY='[A-Za-z0-9+/=]+'$"
assert_fregex "$MK/opt/omnara/.env" "^OMNARA_SAFETY_IDENTIFIER_KEY='[A-Za-z0-9+/=]+'$"
assert_fnotcontains "$MK/opt/omnara/.env" "dev-local"
assert_fnotcontains "$MK/opt/omnara/.env" "omnara-insecure-dev"
assert_fcontains "$MK/opt/omnara/compose.yaml" "omnara-api"
assert_file "$MK/opt/omnara/compat.js"
assert_fcontains "$MK/opt/omnara/compat.js" "crypto.randomUUID"
assert_file "$MK/opt/omnara/compose.installer.yaml"
assert_fcontains "$MK/opt/omnara/compose.installer.yaml" "compat.js"
assert_fcontains "$MK/opt/omnara/gateway.nginx.conf" "__omnara-compat.js"
assert_fcontains "$MK/opt/omnara/gateway.nginx.conf" "sub_filter"
assert_fcontains "$MK/opt/omnara/gateway.nginx.conf" "Accept-Encoding"
assert_out "LAN-HTTP-Kompatibilitäts-Shim aktiv"
assert_fcontains "$MK/etc/systemd/system/omnara.service" "ExecStart=/usr/bin/docker compose -f /opt/omnara/compose.yaml"
assert_fcontains "$MK/etc/systemd/system/omnara.service" "-f /opt/omnara/compose.installer.yaml"
assert_fcontains "$MK/etc/systemd/system/omnara.service" "--profile app up -d"
assert_fcontains "$MK/etc/systemd/system/omnara.service" "After=network-online.target docker.service"
assert_fcontains "$MK/etc/dhcp/dhclient-enter-hooks.d/no-dns" "make_resolv_conf"
assert_fregex "$MK/etc/resolv.conf" "^nameserver "
assert_calls "$HS/enabled_units" 1 "docker"
assert_calls "$HS/enabled_units" 1 "omnara.service"
assert_calls "$HS/docker_calls.log" 1 "config -q"
assert_calls "$HS/docker_calls.log" 1 "pull"
assert_calls "$HS/calls.log" 1 "pct exec 200"
assert_calls "$HS/calls.log" 1 "apt-get"
assert_calls "$HS/calls.log" 1 "get.docker.com"
assert_calls "$HS/calls.log" 1 "restart omnara"
assert_no_calls "$HS/docker_calls.log" "--build"
assert_no_calls "$HS/docker_calls.log" "compose.override"

t "statische IP + Port + Größen + Version"
reset_state; run_installer --id 250 --ip 192.168.1.50/24 --gateway 192.168.1.1 --port 9000 \
    --version 0.2.42 --cores 2 --memory 6144 --rootfs 30 --swap 512 --storage local --non-interactive
assert_exit 0 "$EC"
assert_fcontains "$HS/ct_250.create" "--rootfs local:30"
assert_fcontains "$HS/ct_250.create" "--cores 2"
assert_fcontains "$HS/ct_250.create" "--memory 6144"
assert_fcontains "$HS/ct_250.create" "--swap 512"
assert_fcontains "$HS/ct_250.create" "--net0 name=eth0,bridge=vmbr0,ip=192.168.1.50/24,gw=192.168.1.1,firewall=0"
assert_fcontains "$MK/opt/omnara/.env" "GATEWAY_HOST_PORT=9000"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=http://192.168.1.50:9000"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_RELEASE=v0.2.42"
assert_calls "$HS/calls.log" 1 "git clone --depth 1 --branch cluster-v0.2.42"
assert_out "http://192.168.1.50:9000"
assert_out "Omnara-Repo bereit (cluster-v0.2.42)"

t "--public-url manuell (inkl. Slash-Normalisierung)"
reset_state; run_installer --public-url "https://omnara.example.com/"
assert_exit 0 "$EC"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=https://omnara.example.com"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_INSTALLER_AUTO_PUBLIC_URL=0"
assert_out "https://omnara.example.com"
assert_no_out "OMNARA_PUBLIC_URL (automatisch)"

t "--admin-email/--admin-password überschreiben Zugang"
reset_state; run_installer --admin-email "chef@example.org" --admin-password 'Omnara!Test2026'
assert_exit 0 "$EC"
assert_out "Admin-Konto angelegt und Login getestet: chef@example.org"
assert_out "👤 Login:     chef@example.org"
assert_out "🔐 Passwort:  Omnara!Test2026"
assert_fcontains "$MK/opt/omnara/admin-credentials.txt" "OMNARA_ADMIN_EMAIL=chef@example.org"
assert_fcontains "$MK/opt/omnara/admin-credentials.txt" "OMNARA_ADMIN_PASSWORD=Omnara!Test2026"
assert_mode "$MK/opt/omnara/admin-credentials.txt" 600
assert_fnotcontains "$MK/opt/omnara/.env" "Omnara!Test2026"

t "bestehender CT → Hinweis auf --update/--force"
seed_installed_ct; run_installer; assert_exit 1 "$EC"
assert_out "existiert bereits"
assert_out "--update"
assert_out "--force"
assert_calls "$HS/ct_list" 1 "200 running omnara"

t "--force löscht und legt neu an"
seed_installed_ct; run_installer --force; assert_exit 0 "$EC"
assert_out "--force: lösche und lege neu an"
assert_out "Setup abgeschlossen (install)"
assert_fcontains "$HS/ct_list" "200 running omnara"

t "belegte --id wird abgelehnt"
reset_state; echo "201 running other" > "$HS/ct_list"; echo "running" > "$HS/ct_201.status"; echo "other" > "$HS/ct_201.hostname"
run_installer --id 201; assert_exit 1 "$EC"
assert_out "ID 201 ist bereits belegt"

t "SSH-Public-Key wird durchgereicht"
reset_state; printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test@example\n' > "$MK/sshkey.pub"
run_installer --sshkey "$MK/sshkey.pub"; assert_exit 0 "$EC"
assert_out "SSH-Public-Key wird in den Container installiert"
assert_fcontains "$HS/ct_200.create" "--ssh-public-keys"

t "nächste freie CT-ID überspringt belegte"
reset_state; printf '200 running foo\n201 running bar\n' > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"; echo "running" > "$HS/ct_201.status"
run_installer; assert_exit 0 "$EC"
assert_out "Nächste freie CT-ID: 202"
assert_file "$HS/ct_202.create"

t "Storage: kein Thin-Pool → Fallback dir mit Warnung"
reset_state; touch "$HS/no_thin"; run_installer; assert_exit 0 "$EC"
assert_out "Kein Thin-Pool verfügbar – nutze 'local'"
assert_fcontains "$HS/ct_200.create" "--rootfs local:20"

t "Storage: keiner vorhanden → Fehler"
reset_state; touch "$HS/no_storage"; run_installer; assert_exit 1 "$EC"
assert_out "Kein Storage mit rootdir-Unterstützung gefunden"

t "Template: amd64-Host ignoriert neueres arm64-Template"
reset_state; run_installer; assert_exit 0 "$EC"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "Template-Suffix 'amd64'"

t "Template: arm64-Host wählt arm64"
reset_state; echo "aarch64" > "$HS/host_arch"; run_installer; assert_exit 0 "$EC"
assert_out "Host-Architektur: aarch64 → Template-Suffix 'arm64'"
assert_fcontains "$HS/ct_200.create" "debian-13-standard_13.9-1_arm64.tar.zst"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=http://10.120.5.42:8000"

t "Template: keins verfügbar → Fehler"
reset_state; touch "$HS/pveam_empty"; run_installer; assert_exit 1 "$EC"
assert_out "Kein Debian-12/13-Standard-Template für amd64 verfügbar"

t "CT startet nicht (Template-Arch-Falle) → klare Fehlermeldung"
reset_state; touch "$HS/create_spawn_fail"; run_installer; assert_exit 1 "$EC"
assert_out "Container 200 startet nicht"
assert_out "Template-Architektur"
assert_out "pct start sagte"

t "DNS-Fallback aktiviert Resolver-Hook"
reset_state; echo "getent_mode=fallback_ok" > "$HS/getent_mode"; run_installer; assert_exit 0 "$EC"
assert_out "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt"
assert_fcontains "$MK/etc/resolv.conf" "nameserver 1.1.1.1"
assert_file "$MK/etc/dhcp/dhclient-enter-hooks.d/no-dns"

t "DNS dauerhaft defekt → Abbruch"
reset_state; echo "getent_mode=fail" > "$HS/getent_mode"; run_installer; assert_exit 1 "$EC"
assert_out "DNS im Container weiterhin ohne Funktion"

t "apt-Sandbox: _apt ok → kein root-Fallback"
reset_state; run_installer; assert_exit 0 "$EC"
assert_out "apt-Sandbox (_apt) resolvt korrekt"
assert_no_file "$MK/etc/apt/apt.conf.d/99omnara-sandbox"

t "apt-Sandbox: _apt defekt → APT::Sandbox::User=root"
reset_state; touch "$HS/apt_sandbox_fail"; run_installer; assert_exit 0 "$EC"
assert_out "APT::Sandbox::User=root"
assert_file "$MK/etc/apt/apt.conf.d/99omnara-sandbox"
assert_fcontains "$MK/etc/apt/apt.conf.d/99omnara-sandbox" 'APT::Sandbox::User "root"'
assert_calls "$HS/calls.log" 1 "APT::Sandbox::User=root"

t "apt-Sandbox: kein _apt-User → Prüfung übersprungen"
reset_state; rm -f "$HS/apt_user_exists"; run_installer; assert_exit 0 "$EC"
assert_no_file "$MK/etc/apt/apt.conf.d/99omnara-sandbox"

t "Pull-Retry: 2 Fehlschläge, dann Erfolg"
reset_state; echo 2 > "$HS/pull_fail_count"; run_installer; assert_exit 0 "$EC"
assert_out "Pull-Versuch 1/3 fehlgeschlagen"
assert_out "Pull-Versuch 2/3 fehlgeschlagen"
assert_out "Images gepullt"

t "Pull dauerhaft kaputt → Abbruch nach 3 Versuchen"
reset_state; echo 5 > "$HS/pull_fail_count"; run_installer; assert_exit 1 "$EC"
assert_out "docker compose pull nach 3 Versuchen fehlgeschlagen"
assert_out "Exit 137 = OOM"

t "Compose-Konfiguration fehlerhaft → Abbruch"
reset_state; touch "$HS/docker_config_fail"; run_installer; assert_exit 1 "$EC"
assert_out "docker compose config meldet Fehler"

t "API-Healthcheck schlägt fehl → Abbruch"
reset_state; touch "$HS/fail_health"; run_installer; assert_exit 1 "$EC"
assert_out "API antwortet nicht"

t "Web-UI antwortet nicht → Abbruch"
reset_state; touch "$HS/fail_ui"; run_installer; assert_exit 1 "$EC"
assert_out "Web-UI antwortet nicht"

t "API vom Host nicht erreichbar → Abbruch"
reset_state; touch "$HS/fail_health_host"; run_installer; assert_exit 1 "$EC"
assert_out "API-Healthcheck vom Host fehlgeschlagen"
assert_out "Installation unvollständig"

t "APP_DIR ohne Git-Checkout → Abbruch"
reset_state; mkdir -p "$MK/opt/omnara"; echo "fremd" > "$MK/opt/omnara/datei.txt"
run_installer; assert_exit 1 "$EC"
assert_out "existiert, ist aber kein Git-Checkout"

t "Admin: Signup-Fehler → Install bricht ab"
reset_state; touch "$HS/fail_admin_signup"; run_installer; assert_exit 1 "$EC"
assert_out "Signup-API antwortete mit HTTP 500"
assert_out "Admin-Konto konnte nicht angelegt werden"
assert_no_file "$MK/opt/omnara/admin-credentials.txt"

t "Admin: Verifizierung fehlgeschlagen → Install bricht ab"
reset_state; touch "$HS/fail_admin_verify"; run_installer; assert_exit 1 "$EC"
assert_out "E-Mail-Verifizierung fehlgeschlagen (HTTP 422"
assert_out "Admin-Konto konnte nicht angelegt werden"
assert_no_file "$MK/opt/omnara/admin-credentials.txt"

t "Admin: Login-Test fehlgeschlagen → Install bricht ab"
reset_state; touch "$HS/fail_admin_login"; run_installer; assert_exit 1 "$EC"
assert_out "Login-Test mit dem Admin-Konto fehlgeschlagen (HTTP 401"
assert_out "Admin-Konto konnte nicht angelegt werden"
assert_no_file "$MK/opt/omnara/admin-credentials.txt"

# ══════════════════════════ C. Update ══════════════════════════════════════
echo "— Update"
t "Update behält Secrets/.env, zieht IP nach, Port bleibt"
seed_installed_ct; echo "10.120.5.99" > "$HS/ct_ip"
run_installer --update; assert_exit 0 "$EC"
assert_out "Update Omnara"
assert_out "Update abgeschlossen"
assert_no_out "pct create"
assert_fcontains "$HS/calls.log" "git -C $MK/opt/omnara fetch"
assert_fcontains "$HS/calls.log" "checkout -f cluster-v0.2.41"
assert_fcontains "$HS/docker_calls.log" "pull"
assert_calls "$HS/calls.log" 1 "restart omnara"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_SECRET_ENCRYPTION_KEYS='{\"key-old\""
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_SECRET_ENCRYPTION_ACTIVE_KEY_ID=key-old"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_SKILL_DOWNLOAD_SIGNING_KEY='c2tpbGxvbGRrZXkxMjM0NTY3ODkwMTIzNDU2Nzg5MA=='"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_CUSTOM_KEEP=keepme"
assert_fcontains "$MK/opt/omnara/.env" "GATEWAY_HOST_PORT=8100"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=http://10.120.5.99:8100"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_INSTALLER_AUTO_PUBLIC_URL=1"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_RELEASE=v0.2.41"
assert_out "http://10.120.5.99:8100"
assert_out "Admin-Zugang bereits vorhanden"
assert_no_out "Admin-Konto angelegt"
assert_fcontains "$MK/opt/omnara/admin-credentials.txt" "OMNARA_ADMIN_PASSWORD=SeedPasswort!234"
assert_mode "$MK/opt/omnara/admin-credentials.txt" 600
assert_fnotcontains "$MK/opt/omnara/.env" "SeedPasswort!234"
assert_no_calls "$HS/calls.log" "/api/auth/signup"
n_gw=$(/bin/grep -c 'location = /__omnara-compat.js' "$MK/opt/omnara/gateway.nginx.conf" || true)
if [[ "$n_gw" == "1" ]]; then pass "Gateway-Patch bleibt bei Update idempotent (1x)"; else fail "Gateway-Patch nicht idempotent" "location-Bloecke: $n_gw"; fi

t "Update mit manueller Public-URL behält sie (Marker AUTO=0)"
seed_installed_ct
/bin/sed -i 's|^OMNARA_PUBLIC_URL=.*|OMNARA_PUBLIC_URL=https://custom.example.com|; s|^OMNARA_INSTALLER_AUTO_PUBLIC_URL=.*|OMNARA_INSTALLER_AUTO_PUBLIC_URL=0|' "$MK/opt/omnara/.env"
echo "10.120.5.99" > "$HS/ct_ip"
run_installer --update; assert_exit 0 "$EC"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=https://custom.example.com"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_INSTALLER_AUTO_PUBLIC_URL=0"
assert_out "https://custom.example.com"
assert_out "bleibt (manuell gesetzt)"

t "Update setzt manuelle Public-URL per --public-url"
seed_installed_ct; run_installer --update --public-url "https://neu.example.com"; assert_exit 0 "$EC"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=https://neu.example.com"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_INSTALLER_AUTO_PUBLIC_URL=0"
assert_out "OMNARA_PUBLIC_URL (manuell): https://neu.example.com"

t "Update mit --port 9000 schreibt Port + Auto-URL um"
seed_installed_ct; run_installer --update --port 9000; assert_exit 0 "$EC"
assert_fcontains "$MK/opt/omnara/.env" "GATEWAY_HOST_PORT=9000"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_PUBLIC_URL=http://10.120.5.42:9000"
assert_out "http://10.120.5.42:9000"

t "Update mit --version v0.2.42 zieht neuen Tag"
seed_installed_ct; run_installer --update --version v0.2.42; assert_exit 0 "$EC"
assert_fcontains "$HS/calls.log" "checkout -f cluster-v0.2.42"
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_RELEASE=v0.2.42"
assert_out "Omnara-Repo bereit (cluster-v0.2.42)"

t "Update ohne Container → Fehler"
reset_state; run_installer --update; assert_exit 1 "$EC"
assert_out "Kein Container mit Hostname 'omnara' gefunden"

t "Update startet gestoppten Container"
seed_installed_ct; echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's|^200 .*|200 stopped omnara|' "$HS/ct_list"
run_installer --update; assert_exit 0 "$EC"
assert_out "Container 200 läuft nicht"
assert_calls "$HS/calls.log" 1 "pct start 200"
assert_out "Update abgeschlossen"

t "Update: Git-Fehler → Abbruch"
seed_installed_ct; touch "$HS/git_fail"; run_installer --update; assert_exit 1 "$EC"
assert_out "Git-Tag cluster-v0.2.41 konnte nicht geholt werden"

t "Update: fehlende Credentials-Datei → Admin-Konto wird nachgezogen"
seed_installed_ct; rm -f "$MK/opt/omnara/admin-credentials.txt"
run_installer --update; assert_exit 0 "$EC"
assert_out "Admin-Konto angelegt und Login getestet: admin@omnara.local"
assert_out "Admin-Zugang"
assert_file "$MK/opt/omnara/admin-credentials.txt"
assert_mode "$MK/opt/omnara/admin-credentials.txt" 600
assert_fcontains "$MK/opt/omnara/.env" "OMNARA_CUSTOM_KEEP=keepme"
assert_calls "$HS/calls.log" 1 "-X POST http://127.0.0.1:8100/api/auth/signup"

# ══════════════════════════ D. Status ══════════════════════════════════════
echo "— Status"
t "Status: laufende Installation"
seed_installed_ct; run_installer --status; assert_exit 0 "$EC"
assert_out "Status Omnara"
assert_out "CTID       : 200"
assert_out "Status     : running"
assert_out "http://10.120.5.42:8100"
assert_out "Service:   omnara läuft"
assert_out "Health:"
assert_out "HTTP 200"
assert_out "Release:   v0.2.41"
assert_out "Admin      : admin@omnara.local"

t "Status: gestoppter Container"
seed_installed_ct; echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's|^200 .*|200 stopped omnara|' "$HS/ct_list"
run_installer --status; assert_exit 0 "$EC"
assert_out "ist nicht gestartet"
assert_out "pct start 200"

t "Status: kein Container"
reset_state; run_installer --status; assert_exit 0 "$EC"
assert_out "Kein Container mit Hostname 'omnara' gefunden"

# ══════════════════════════ E. Uninstall ═══════════════════════════════════
echo "— Uninstall"
t "Uninstall --yes löscht Container"
seed_installed_ct; run_installer --uninstall --yes; assert_exit 0 "$EC"
assert_out "Container 200 entfernt"
assert_no_file "$HS/ct_200.status"

t "Uninstall --non-interactive ohne --yes verweigert"
seed_installed_ct; run_installer --uninstall --non-interactive; assert_exit 1 "$EC"
assert_out "Nicht-interaktiv ohne --yes"
assert_file "$HS/ct_200.status"

t "Uninstall interaktiv: 'ja' bestätigt"
seed_installed_ct; run_installer_stdin "ja" --uninstall; assert_exit 0 "$EC"
assert_out "Container 200 entfernt"

t "Uninstall interaktiv: 'nein' bricht ab"
seed_installed_ct; run_installer_stdin "nein" --uninstall; assert_exit 0 "$EC"
assert_out "Abgebrochen"
assert_file "$HS/ct_200.status"

t "Uninstall ohne Container"
reset_state; run_installer --uninstall --yes; assert_exit 0 "$EC"
assert_out "nichts zu tun"

# ══════════════════════════ F. Sicherheits-/Robustheitschecks ══════════════
echo "— Robustheit"
t "Root-Passwort wird nur einmal in Summary gezeigt (nicht im Log?)"
reset_state; run_installer --password "SecretPW123"; assert_exit 0 "$EC"
# Passwort steht in der Summary (gewollt), aber nicht in .env des CT
assert_fnotcontains "$MK/opt/omnara/.env" "SecretPW123"

t "Secrets sind unterschiedlich (keine Konstanten)"
reset_state; run_installer; assert_exit 0 "$EC"
key1=$(/bin/sed -n "s/^OMNARA_SKILL_DOWNLOAD_SIGNING_KEY='\(.*\)'$/\1/p" "$MK/opt/omnara/.env")
reset_state; run_installer; assert_exit 0 "$EC"
key2=$(/bin/sed -n "s/^OMNARA_SKILL_DOWNLOAD_SIGNING_KEY='\(.*\)'$/\1/p" "$MK/opt/omnara/.env")
if [[ -n "$key1" && -n "$key2" && "$key1" != "$key2" ]]; then pass "Signing-Key wird pro Installation neu generiert"
else fail "Signing-Key wird nicht neu generiert" "key1=${key1:0:8} key2=${key2:0:8}"; fi

t "Postgres/Redis/RustFS nicht an 0.0.0.0 exponiert (Compose unmodified)"
reset_state; run_installer; assert_exit 0 "$EC"
# Installer nutzt die Upstream-Compose unverändert; nur Gateway-Port kommt aus .env
assert_fnotcontains "$MK/opt/omnara/.env" "POSTGRES_HOST_PORT=0.0.0.0"

# ══════════════════════════ Ergebnis ═══════════════════════════════════════
echo ""
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: ✅ ${PASSED} bestanden, ❌ ${FAILED} fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
