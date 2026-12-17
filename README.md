# 🤖 Omnara – Proxmox-Installer

Ein-Klick-Installer für [Omnara](https://github.com/omnara-ai/omnara) (Apache-2.0) auf Proxmox VE –
im Stil der [Proxmox VE Community Scripts](https://community-scripts.org).

**Omnara** ist eine selbst-hostbare **Managed-Agent-Plattform** – die Open-Source-Alternative
zu Claude Managed Agents und OpenAI's Agents API: Agenten über eine REST-API, SDK oder CLI
starten, mit beliebigen Modellen (OpenAI, Anthropic, OpenRouter, Bedrock, LiteLLM, Ollama, …),
Tools/MCP/Skills, Maschinen (eigene Laptops/VMs oder Sandbox-Provider) und dauerhaftem
Event-Log in eigener Postgres-Datenbank betreiben.

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/OmnaraServer/main/install/omnara.sh)"
```

> ⚠️ **`--no-cache --no-cookies`** im Einzeiler ist Absicht – ein schlichtes `wget -qLO -`
> kann einen STALE-Cache-Treffer landen. Die `INSTALLER_VERSION` am Anfang der Ausgabe zeigt,
> welchen Stand man wirklich erwischt hat.

Das Script:

- erstellt einen **unprivilegierten LXC** (Default: 4 vCPU, 4 GB RAM, 20 GB Disk, Debian 13
  bzw. 12, `nesting=1 keyctl=1`, `onboot=1`, Hostname `omnara`, nächste freie CT-ID ab 200)
- installiert Docker CE und klont das offizielle Omnara-Repo am gepinnten Git-Tag
  `cluster-v0.2.41`, Images `ghcr.io/omnara-ai/omnara-*:v0.2.41` (**kein Build im CT**;
  der Upstream-`compose.override.yaml`/Source-Build wird bewusst ignoriert:
  `-f compose.yaml -f compose.installer.yaml`)
- startet das offizielle Compose-Set (Profil `app`): `api`, `worker`, `maintenance`, `migrate`
  (One-Shot), `web`, `gateway` + `postgres:18-alpine`, `valkey:9-alpine`, `rustfs` (S3-kompatibler
  Blob-Store) – 9 Container
- **härtet die Exposition**: Postgres/Redis/RustFS bleiben im internen Docker-Netz bzw. auf
  `127.0.0.1` (nur Loopback im CT); nur das Gateway/Web-UI ist im LAN erreichbar (`0.0.0.0:<PORT>`,
  Default `8000`)
- generiert echte Secrets in `/opt/omnara/.env` (`chmod 600`): Envelope-Encryption-Keyring
  (`OMNARA_SECRET_ENCRYPTION_KEYS` + Active Key ID), Skill-Download-Signing-Key,
  Safety-Identifier-Key
- setzt `OMNARA_PUBLIC_URL` automatisch auf `http://<CT-IP>:<PORT>` und zieht sie bei
  `--update` nach (DHCP-IP-Wechsel); ein manuell per `--public-url` gesetzter Wert bleibt erhalten
- richtet **systemd** ein (`omnara.service`, `Type=oneshot`, `RemainAfterExit=yes`) → reboot-sicher
- **LAN-HTTP-Browser-Kompatibilität:** Der Browser stellt `crypto.randomUUID()` und
  `navigator.clipboard` nur in Secure Contexts (HTTPS/localhost) bereit – über
  `http://<CT-IP>:8000` würde die Konsole nach dem Login auf `/onboarding` mit
  „crypto.randomUUID is not a function“ abstürzen. Der Installer hängt deshalb per nginx
  `sub_filter` einen kleinen same-origin-Shim (`compat.js`; UUID-Bytes weiter aus dem
  CSPRNG-backed `crypto.getRandomValues()`) ins Gateway und liefert ihn über
  `compose.installer.yaml` in den Gateway-Container – die Upstream-Images bleiben unverändert
- verifiziert: Service aktiv, Compose-Services oben, API-Healthcheck `200` auf `/healthz`
  und Web-UI `200` vom Host aus

Am Ende bekommst du die URL: `http://<LXC-IP>:8000`.

### Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (Default dieses Installers: api + worker + maintenance + Postgres + Valkey + RustFS) | 4 | 4096 MB | 20 GB |
| Viele parallele Agent-Turns / Traffic (Worker-Kapazität hoch, mehr Daten) | 4–8 | 6144–8192 MB | 30–40 GB+ |
| Minimal/Lab (wenige Agenten, nur testweise) | 2 | 4096 MB | 16 GB |

Unter ~4 GB RAM wird es beim Pull/Entpacken bzw. mit Postgres 18 eng (Exit 137 = OOM-Kill).
Disk wächst mit Postgres-Event-Log, RustFS-Blobs und Memory-Dateien.

### Optionen (hinter dem schließenden Anführungszeichen anhängen)

```bash
... " --id 210 --memory 4096 --port 8000
... " --ip 192.168.1.50/24 --gateway 192.168.1.1     # statische IP
... " --public-url https://omnara.example.com        # öffentliche URL (Origin)
... " --version v0.2.42                              # Release-Pin überschreiben (Tag cluster-V)
... " --force                                        # bestehenden CT neu aufsetzen
```

Alle Optionen: `--help`. Umgebungsvariablen: `CTID CPU RAM DISK SWAP BRIDGE STATIC_IP GATEWAY
STORAGE CT_PASSWORD SSHKEY PORT PUBLIC_URL`.

## Erste Schritte nach der Installation

1. **Registrieren:** `http://<CT-IP>:8000` öffnen → *Sign up* (E-Mail + Passwort).
   E-Mail läuft standardmäßig über den Console-Driver (`OMNARA_EMAIL_DRIVER=console`), daher
   erscheint der Verifizierungs-Link in den API-Logs:

   ```bash
   pct exec <CTID> -- docker compose -f /opt/omnara/compose.yaml -f /opt/omnara/compose.installer.yaml \
     --project-directory /opt/omnara -p omnara --profile app logs api | grep -A8 'Omnara auth email'
   ```

   Alternativ live mit `logs -f api`. Hinweis: Link- und Host-Prüfung nutzen `OMNARA_PUBLIC_URL`
   – der Browser muss die konfigurierte URL (Default `http://<CT-IP>:8000`) aufrufen.
2. **Modell-Provider anlegen:** In der Konsole einen Provider + Modelle eintragen und mit dem
   Projekt teilen (eigene Keys: OpenAI, Anthropic, OpenRouter, Ollama, LiteLLM, …).
3. **Machine verbinden:** Unter **Machines** den `omnarad`-Daemon auf einem eigenen Rechner
   verbinden (oder einen Sandbox-Pool nutzen) und für das Projekt freigeben.
4. **CLI (Node 22+):**

   ```bash
   npx omnara config --api-url http://<CT-IP>:8000/api/v1 --issuer-url http://<CT-IP>:8000
   npx omnara login
   ```

## Update / Status / Deinstall

```bash
# Update auf den im Installer gepinnten Stand (oder --version vX.Y.Z):
... " --update
# Status (Service, Container, Healthcheck, Release):
... " --status
# Container stoppen + löschen (ALLE Daten: Docker-Volumes!):
... " --uninstall --yes
```

`--update` holt den gepinnten Upstream-Tag neu, behält `.env`/Secrets und Docker-Volumes
(Postgres, RustFS, Memory) und zieht die Images neu. Andere Version: `--update --version v0.2.42`.
Stack-Logs: `pct exec <CTID> -- docker compose -f /opt/omnara/compose.yaml -f /opt/omnara/compose.installer.yaml --project-directory /opt/omnara -p omnara --profile app logs -f`.

## Architektur & Dateien im Container

| Pfad / Dienst | Zweck |
|---|---|
| `/opt/omnara/` | Git-Checkout (compose.yaml, gepatchte gateway.nginx.conf) + `.env` (chmod 600), `compat.js`, `compose.installer.yaml` |
| `/opt/omnara/.env` | Port, Public-URL, generierte Secrets, Release-Pin |
| `/opt/omnara/compat.js` | LAN-HTTP-Shim für `crypto.randomUUID`/`navigator.clipboard` (per nginx `sub_filter` vor `</head>` injiziert) |
| `/opt/omnara/compose.installer.yaml` | Mountet `compat.js` in den Gateway-Container (Compose-Merge über `-f`) |
| `omnara.service` | systemd `Type=oneshot` → `docker compose ... up -d` / `down` |
| Docker-Volumes `omnara_postgres18-data`, `omnara_rustfs-data`, `omnara_memory-data` | Alle Daten (Update-sicher) |
| Ports | `8000` Gateway/UI (LAN); `55432` Postgres, `6379` Redis, `59000` RustFS nur `127.0.0.1` im CT |

## Sicherheitshinweise

- **Backup/Snapshot:** Vor Installation/Update einen Snapshot bzw. Backup der bestehenden
  CTs/VMs und der PVE-Konfiguration machen. Für Omnara selbst: Postgres + Memory-Verzeichnis
  + RustFS-Volume zusammen sichern.
- **LAN-only:** Der Installer öffnet nur Port 8000 im LAN. Keine pauschale Freigabe ins
  Internet.
- **Dev-Defaults & Console-Mail:** Für LAN-HTTP + Console-Verifizierung ist
  `OMNARA_ALLOW_INSECURE_DEV_DEFAULTS=1` gesetzt (upstream verlangt sonst HTTPS außerhalb
  localhost und erlaubt `console`-Mail nur in diesem Modus). Die **Secrets sind trotzdem
  echte, generierte Schlüssel** und stehen nicht im Klartext im Log.
  Für Internet-Exposition: `--public-url https://omnara.example.com` (Reverse-Proxy/Tunnel
  mit Host-Forwarding), SMTP statt Console in `.env` konfigurieren (siehe
  `docs/self-hosting/configuration.mdx` im Upstream-Repo) und
  `OMNARA_ALLOW_INSECURE_DEV_DEFAULTS` entfernen.
- **Root-Passwort** wird einmal in der Summary angezeigt – danach ändern.
- App-Services laufen als nonroot-User in den offiziellen Distroless-/nginx-Images; der CT
  selbst ist unprivileged.

## Bekannte Stolpersteine auf LXC

| Thema | Problem | Lösung hier |
|---|---|---|
| Docker in LXC | braucht `nesting=1`, `keyctl=1` | gesetzt bei `pct create` |
| Postgres 18 | eigenes Volume-Layout `/var/lib/postgresql` | offizielles Compose + Volume `postgres18-data` |
| Host-Guard | API lehnt unbekannte Host-Header ab | `OMNARA_PUBLIC_URL` wird auf CT-IP:Port gesetzt; bei DHCP-Änderung `--update` |
| Browser Secure Context | `crypto.randomUUID`/`navigator.clipboard` fehlen auf LAN-HTTP → UI-Crash nach Login | `compat.js` per nginx-`sub_filter` injiziert (UUID aus `crypto.getRandomValues`) |
| DHCP-IP-Wechsel | Link/Host-Prüfung passt nicht mehr | `--update` zieht Auto-`OMNARA_PUBLIC_URL` nach |
| DNS im CT | `_apt` kann in unprivilegierten CTs oft nicht auflösen | Resolver-Dateien `0644`, Sonde als `_apt`, Fallback `APT::Sandbox::User=root` |
| Template-Architektur | arm64/amd64-Mix bricht `pct start` | Templates nach Host-Arch gefiltert + Start-Verifikation |
| Pull-OOM | `docker compose pull` per SIGKILL (Exit 137) | 4 GB RAM Default, `--swap 1024`, Hinweis auf `--memory 6144` |
| Worker-Datei-Tools | `omnara-chroot-sandbox` braucht `SYS_CHROOT`/Capabilities | Docker-Default-Caps + unprivileged LXC; bei `api.file_tools_unavailable` Container-Logs prüfen |
| Private Endpoints | Modelle/MCP im LAN sind standardmäßig geblockt | `OMNARA_PRIVATE_ENDPOINT_CIDRS=192.168.x.0/24` in `.env` ergänzen (siehe Upstream-Docs) |

## Entwicklung / Test

`install/omnara.sh` ist der Host-Installer (Einzeiler-Ziel); `deploy/setup-inner.sh`,
`deploy/omnara.service`, `deploy/compat.js` und `deploy/compose.installer.yaml` sind die
Referenzen, die identisch in den Installer eingebettet sind
(der Mock-Harness prüft die Gleichheit). Mock-Harness ohne Proxmox/Docker:

```bash
bash harness/run.sh
```

## Lizenz

MIT (Installer). Omnara selbst: Apache-2.0 – siehe [omnara-ai/omnara](https://github.com/omnara-ai/omnara).
