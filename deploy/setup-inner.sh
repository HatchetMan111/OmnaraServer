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
COMPOSE_PROJECT="omnara"
TAG="cluster-${OMNARA_RELEASE}"

compose() {
    docker compose -f "${APP_DIR}/compose.yaml" --project-directory "${APP_DIR}" \
        -p "${COMPOSE_PROJECT}" --profile app "$@"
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
compose config -q || die "docker compose config meldet Fehler (.env/Compose prüfen).\n  Debug: cd ${APP_DIR} && docker compose -f compose.yaml --profile app config"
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
ExecStart=/usr/bin/docker compose -f /opt/omnara/compose.yaml --project-directory /opt/omnara -p omnara --profile app up -d
ExecStop=/usr/bin/docker compose -f /opt/omnara/compose.yaml --project-directory /opt/omnara -p omnara --profile app down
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
[[ "${pull_ok}" -eq 1 ]] || die "docker compose pull nach 3 Versuchen fehlgeschlagen.\n  Debug: cd ${APP_DIR} && docker compose -f compose.yaml --profile app pull\n  (Exit 137 = OOM: CT-RAM erhöhen, z. B. --memory 6144)"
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
[[ "${health_ok}" -eq 1 ]] || die "API antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: docker compose -f ${APP_DIR}/compose.yaml --project-directory ${APP_DIR} -p omnara --profile app ps -a\n         docker compose -f ${APP_DIR}/compose.yaml --project-directory ${APP_DIR} -p omnara --profile app logs --tail 60 api migrate postgres"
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
[[ "${ui_ok}" -eq 1 ]] || die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: docker compose -f ${APP_DIR}/compose.yaml --project-directory ${APP_DIR} -p omnara --profile app ps -a\n         docker compose -f ${APP_DIR}/compose.yaml --project-directory ${APP_DIR} -p omnara --profile app logs --tail 60 web gateway"
ok "Web-UI antwortet (HTTP ${code})"

rm -f /tmp/omnara-healthz.out

echo ">>> Setup abgeschlossen (${ACTION})."
