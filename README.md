# 🦙 LLamaCpp-Server

[llama.cpp](https://github.com/ggml-org/llama.cpp) (`llama-server`, MIT) als **lokaler OpenAI-kompatibler LLM-Server** — als unprivilegierter LXC auf dem Proxmox-Host, installiert per **Einzeiler** im Stil der Community-Scripts.

Alles läuft im Container: kein Cloud-Dienst, kein API-Key, keine Telemetrie. Die Oberfläche ist eine eigene **React/Vite-UI** (Chat, Modellverwaltung, Systemwerte, API-Snippets); Inference läuft **CPU-only** — eine GPU ist nicht nötig.

> **Repo:** `github.com/HatchetMan111/LLamaCpp-Server` · **Container-Hostname:** `llamacpp` · **Skript:** `install/llamacpp.sh`

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LLamaCpp-Server/main/install/llamacpp.sh)"
```

## Was der Installer macht

- legt einen unprivilegierten **Debian-13-LXC** an: Standard 4 vCPU / 4096 MB RAM / 20 GB, `onboot=1`, `nesting=1`
- nimmt die **nächste freie CT-ID ab 200** (oder `--id N`)
- wählt den **rootfs-Storage automatisch** — Rangliste `lvmthin` → `zfspool` → `lvm` → `zfs` → `dir`; Templates kommen von einem **vztmpl-fähigen** Storage (meist `local`)
- wählt das Template **arch-korrekt** (amd64/arm64) und lädt es bei Bedarf per `pveam download`
- prüft Netz **und DNS** (3 Erfolge in Folge, sonst Fallback-Nameserver + dhclient-Hook)
- installiert das **llama.cpp-Release-Binary** (arch-aware, kein Kompilieren) und lädt ein Startmodell (**Qwen3 1.7B Q4_K_M**, ~1,2 GB)
- legt **Manager + React-UI** ab (kein Node/npm im Container — `web/dist` ist committed)
- richtet **zwei systemd-Dienste** ein (`Restart=always`, `After=network-online.target`) und verifiziert sie

## Ports

| Dienst | Bindung | Zweck |
|---|---|---|
| `llamacpp-manager` | `0.0.0.0:9931` | **Web-UI + OpenAI-API-Proxy** (nach außen sichtbar) |
| `llama-server` | `127.0.0.1:18080` | reine Inference, nur im Container erreichbar |

Nach der Installation ist die UI unter `http://<CT-IP>:9931` erreichbar.

## Web-UI

| Tab | Inhalt |
|---|---|
| 💬 **Chat** | Streaming-Antworten, Stop, Temperatur/Max-Tokens, Timings, Verlauf kopieren |
| 📦 **Modelle** | installierte GGUFs, aktives Modell, Download von HuggingFace mit Fortschritt, Aktivieren/Löschen |
| 📊 **System** | llama-server-Status, Version, RAM/Disk-Meter, Load, Log-Auszüge, Neustart |
| 🔌 **API** | Base-URL + kopierfertige Beispiele (curl, Python/openai, JavaScript) |

Unterstützte Clients über `http://<CT-IP>:9931/v1`: Open WebUI, SillyTavern, Continue, LibreChat, eigene Skripte — API-Key wird nicht geprüft (nur lokales Netz!).

## Optionen

Alle Optionen hängen **hinter dem schließenden Anführungszeichen** des Einzeilers:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/LLamaCpp-Server/main/install/llamacpp.sh)" --id 210
```

| Option | Bedeutung |
|---|---|
| `--id N` | Container-ID (Default: nächste freie ab 200) |
| `--hostname NAME` | CT-Hostname (Default: `llamacpp`) |
| `--storage NAME` | rootfs-Storage (Default: automatisch, Thin-Pool zuerst) |
| `--rootfs GB` | Disk-Größe (Default: 20) |
| `--cores N` / `--memory MB` / `--swap MB` | Ressourcen (Default: 4 / 4096 / 1024) |
| `--bridge BR` / `--ip CIDR` / `--gateway GW` | Netzwerk (Default: `vmbr0` + DHCP) |
| `--password PW` / `--sshkey PFAD` | Root-Zugang |
| `--port PORT` | UI-/API-Port im LAN (Default: 9931) |
| `--llama-port PORT` | interner llama-server-Port (Default: 18080) |
| `--ctx N` | Token-Fenster (Default: 8192) |
| `--threads N` | Inferenz-Threads (Default: Anzahl vCPUs) |
| `--model URL` | andere GGUF-Datei (HuggingFace-URL) |
| `--model-name N` | Dateiname im Container |
| `--no-model` | kein Download — Modelle später über die UI |
| `--llama-tag TAG` | llama.cpp-Release pinnen (Default: neuestes `b`-Release) |
| `--force` | vorhandenen Container ersetzen |
| `--yes` / `-y` | Rückfragen überspringen |
| `--update` | App + UI aktualisieren (**Modelle bleiben**) |
| `--uninstall` | Container inkl. Modelle löschen |
| `--status` | CT, Dienste, HTTP-Checks, aktives Modell, Root-PW |
| `--debug` | vollständiges `bash -x`-Trace |

## Verwaltung

```bash
# dieselbe Einzeiler-URL, jeweils + Flag:
… llamacpp.sh --status
… llamacpp.sh --update
… llamacpp.sh --uninstall

# Logs
pct exec <ID> -- journalctl -u llama-server -f
pct exec <ID> -- journalctl -u llamacpp-manager -f
```

**Größere Modelle** brauchen mehr RAM — z. B. für ein 4B-Q4-Modell:

```bash
… llamacpp.sh --update --memory 8192 --model https://huggingface.co/ggml-org/Qwen3-4B-GGUF/resolve/main/Qwen3-4B-Q4_K_M.gguf
```

**Modelle hinzufügen:** über den Tab „Modelle“ (Download mit Fortschritt) — Dateien landen in `/opt/llamacpp/models/` und lassen sich dort auch manuell ablegen (`pct push <ID> datei.gguf /opt/llamacpp/models/`), danach in der UI aktivieren.

## Reboot-Test (auf dem Proxmox-Host)

```bash
pct reboot <ID>
# ~15 s warten, dann:
pct exec <ID> -- systemctl is-active llama-server llamacpp-manager
pct exec <ID> -- curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9931/
curl -s -o /dev/null -w '%{http_code}\n' http://<CT-IP>:9931/
```

Erwartet: `active` / `active`, zweimal `200`. Beides ist durch `onboot=1` + `systemctl enable` + `Restart=always` abgesichert.

## Repo-Aufbau

```
install/llamacpp.sh            # Installer (Modi: install/update/uninstall/status/debug)
manager/app.py                 # FastAPI: UI-Auslieferung, /v1-Proxy, Modellverwaltung
manager/requirements.txt       # fastapi, uvicorn, httpx
web/                           # React/Vite-Quellen
web/dist/                      # gebaute UI (committed – kein Node im Container)
systemd/llama-server.service   # Referenzkopien (der Installer schreibt sie selbst)
systemd/llamacpp-manager.service
tests/run-harness.sh           # Mock-Harness (36 Cases / 139 Assertions, unshare + Mocks)
tests/lib.sh, tests/mocks/     # Case-Bibliothek und pct/pvesm/pveam/systemctl/curl-Mocks
```

## Tests

```bash
bash -n install/llamacpp.sh && shellcheck -S warning install/llamacpp.sh
bash tests/run-harness.sh          # 36 Cases, 139 Assertions
```

Der Harness läuft jeden Case in einem eigenen User-/Mount-Namespace (`unshare -rm`) mit Mock-`pct`/`pvesm`/`pveam`/`systemctl` und deckt ab: Default-Install, `--id`, Storage-Rangliste (PVE 8 **und** 9 mit `%`-Spalte), Template-Download, DNS-Ausfall/flaky, Spawn-Fehler, halbe CT-Config, `--update`/`--uninstall`/`--status`, Reboot-Simulation und den `$0`-Fallback des Einzeilers.

## Hinweise

- **Kein GPU-Support im LXC.** llama.cpp läuft CPU-only; das Release-Binary bringt optimierte CPU-Backends (AVX/AVX2/AVX512, ARM-NEON) mit. Für CUDA/ROCm wäre eine VM mit GPU-Passthrough nötig.
- **Keine Authentifizierung.** Die UI/API ist im LAN offen — hinter VPN oder Reverse-Proxy mit Auth betreiben.
- **Starten mit kleinem Modell:** 1,7B Q4 läuft auf 4 Kernen flüssig (~15–30 Tokens/s). Kontext (`CTX`) und Modellgröße bestimmen den RAM-Bedarf: grob 1 GB (0,6B) / 2,5 GB (3–4B Q4) / 6 GB (8B Q4).
- **`--update` behält** Modelle, Root-Passwort und die Modellwahl; es erneuert Binary, Manager-Code und UI.

## Lizenz

Installer und UI: MIT. llama.cpp: MIT (siehe [Upstream](https://github.com/ggml-org/llama.cpp)).
