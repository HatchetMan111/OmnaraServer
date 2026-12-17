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
