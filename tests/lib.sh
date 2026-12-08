#!/usr/bin/env bash
# Case-Bibliothek des Mock-Harness – laeuft INNERHALB des User-/Mount-Namespace.
# Direkt aufrufbar: bash tests/lib.sh <case-name>
set -u

ROOT="${ROOT:?ROOT fehlt}"
INSTALLER="$ROOT/install/llamacpp.sh"
MOCKS="$ROOT/tests/mocks"
RESULT_FILE="$ROOT/tests/.results/case"

strip_ansi() { sed -e 's/\x1b\[[0-9;]*m//g'; }
pass() { echo "PASS|$1" >> "$RESULT_FILE"; }
fail() { echo "FAIL|$1|$2" >> "$RESULT_FILE"; }

expect_contains() {
  if grep -qF -- "$3" <<<"$(strip_ansi <<<"$2")"; then pass "$1"
  else fail "$1" "erwartet: $3 / Output: $(head -c 400 <<<"$(strip_ansi <<<"$2")" | tr '\n' '│')"; fi
}
expect_not_contains() {
  if grep -qF -- "$3" <<<"$(strip_ansi <<<"$2")"; then fail "$1" "darf nicht enthalten: $3"
  else pass "$1"; fi
}
expect_file() { if [[ -e "$2" ]]; then pass "$1"; else fail "$1" "fehlt: $2"; fi; }
expect_no_file() { if [[ ! -e "$2" ]]; then pass "$1"; else fail "$1" "sollte fehlen: $2"; fi; }
expect_calls() {
  if grep -qF -- "$2" "$MOCK_STATE/calls.log" 2>/dev/null; then pass "$1"
  else fail "$1" "calls.log ohne: $2"; fi
}
expect_no_calls() {
  if ! grep -qF -- "$2" "$MOCK_STATE/calls.log" 2>/dev/null; then pass "$1"
  else fail "$1" "calls.log enthält unerwartet: $2"; fi
}
expect_rc() {
  if { [[ "$3" == "0" && "$2" == "0" ]] || [[ "$3" != "0" && "$2" == "nz" ]]; }; then pass "$1"
  else fail "$1" "rc=$3, erwartet $2"; fi
}

# ── Sandbox (INNERHALB des Namespace) ──────────────────────────────────────
# Baut die Wegwerf-Umgebung und setzt MOCK_*/PATH/HOME.
sandbox_setup() {
  local sb="$1"
  local home="$sb/home" opt="$sb/opt" etc_systemd="$sb/etc-systemd"
  local ctroot="$sb/ct-root" state="$sb/state" supervisor="$sb/supervisor"
  local fixtures="$sb/fixtures" bin="$sb/bin"

  mkdir -p "$home" "$opt" "$etc_systemd" "$ctroot/root" "$ctroot/etc/llamacpp" \
           "$state" "$supervisor" "$fixtures" "$bin"

  # Wegwerf-Sichten: /opt, /root und /etc/systemd/system
  mount --bind "$opt" /opt
  mount --bind "$ctroot/root" /root
  if [[ -d /etc/systemd/system ]]; then
    mount --bind "$etc_systemd" /etc/systemd/system
  fi
  # /etc/llamacpp im CT-Root ist ein eigener Pfad – der Installer schreibt dort
  # nur per pct exec (also im Mock-Root), deshalb reicht $ctroot/etc/llamacpp.

  # Mocks unter echten Namen
  local m
  for m in "$MOCKS"/*; do
    ln -sf "$m" "$bin/$(basename "$m")"
  done
  # Echte Werkzeuge für die Skelett-Funktionen der Mocks
  local real
  for m in bash sh awk gawk sed grep cut sort head tail tr mkdir rm cp mv chmod stat du \
           mktemp cat printf sleep seq basename dirname find tee wc touch nproc uname; do
    real="$(command -v "$m" 2>/dev/null)" || continue
    [[ -n "$real" ]] || continue
    [[ -e "$bin/$m" ]] || ln -sf "$real" "$bin/$m"
  done

  # ── Fixtures ──
  local repodir="$fixtures/repo-src/LLamaCpp-Server-main"
  mkdir -p "$repodir/manager" "$repodir/web"
  cp "$ROOT/manager/app.py" "$repodir/manager/app.py"
  cp "$ROOT/manager/requirements.txt" "$repodir/manager/requirements.txt"
  # dist komplett übernehmen (Layout wie im echten Repo) – Elternordner muss
  # existieren, sonst legt `cp -a dist web` das Verzeichnis ALS web an.
  cp -a "$ROOT/web/dist" "$repodir/web/dist"
  [[ -f "$repodir/web/dist/index.html" ]] || echo "FIXTURE-FEHLER: web/dist/index.html fehlt" >&2
  # owner=0/group=0: sonst scheitert `tar -x` im User-Namespace (uid unmapped)
  tar --owner=0 --group=0 -czf "$fixtures/repo.tar.gz" -C "$fixtures/repo-src" LLamaCpp-Server-main

  local reldir="$fixtures/llama-src/llama-b13074"
  mkdir -p "$reldir"
  cat > "$reldir/llama-server" <<'FAKE'
#!/bin/sh
if [ "$1" = "--version" ]; then echo "version: 1.1.1-dev (build 13074, commit deadbeef)"; exit 0; fi
exit 0
FAKE
  chmod +x "$reldir/llama-server"
  tar --owner=0 --group=0 -czf "$fixtures/llama-release.tar.gz" -C "$fixtures/llama-src" llama-b13074

  dd if=/dev/zero of="$fixtures/model.gguf" bs=1024 count=1200 status=none 2>/dev/null
  echo '{"tag_name": "b13074"}' > "$fixtures/releases.json"
  echo "" > "$fixtures/blank.txt"

  # Storage-Fixtures: PVE 9 (mit %-Spalte)
  cat > "$state/pvesm-rootdir.txt" <<'STORE'
Name             Type     Status           Total            Used       Available        %
local            dir      active         984.00 GiB      123.00 GiB      861.00 GiB    12.50
local-lvm        lvmthin  active         157.00 GiB        0.00 GiB      157.00 GiB     0.00
STORE
  cat > "$state/pvesm-vztmpl.txt" <<'STORE'
Name             Type     Status           Total            Used       Available        %
local            dir      active         984.00 GiB      123.00 GiB      861.00 GiB    12.50
STORE

  echo "debian-12-standard_12.7-1_amd64.tar.zst    123.93MB" > "$state/pveam-list.txt"
  cat > "$state/pveam-available.txt" <<'AVAIL'
system         debian-13-standard_13.1-1_amd64.tar.zst                 189.23MB
system         debian-13-standard_13.6-1_amd64.tar.zst                 193.30MB
system         debian-13-standard_13.6-1_arm64.tar.zst                 191.11MB
AVAIL
  : > "$state/ct-list.txt"

  # WICHTIG: /opt/llamacpp darf NICHT vorab existieren (Grube 32)
  export PATH="$bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  export MOCK_STATE="$state"
  export MOCK_ROOT="$ctroot"
  export MOCK_FIXTURES="$fixtures"
  export MOCK_SUPERVISOR="$supervisor"
  if [[ "${MOCK_IP+x}" != "x" ]]; then export MOCK_IP="10.120.1.77"; fi
  export HOME="$home"
  # Inner-Script schreibt Konfig + Log + Units – im Namespace alles in den Sandbox
  export LLAMACPP_CONFIG_DIR="$ctroot/etc/llamacpp"
  export LLAMACPP_INNER_LOG="$sb/var-log-llamacpp-setup.log"
  export LLAMACPP_SYSTEMD_DIR="$etc_systemd"
  : > "$sb/var-log-llamacpp-setup.log"
  unset -f grep 2>/dev/null || true
}

# Installer ausführen; Output → $CASE_OUT, Exit → $CASE_RC
run_installer() {
  local out marker
  out="$(bash "$INSTALLER" "$@" 2>&1; echo "HARNESS_RC=$?")"
  marker="$(grep -o 'HARNESS_RC=[0-9]*' <<<"$out" | tail -1 | cut -d= -f2 || true)"
  if [[ -n "$marker" ]]; then
    CASE_RC="$marker"
    CASE_OUT="$(sed 's/^HARNESS_RC=[0-9]*$//' <<<"$out")"
  else
    CASE_RC=255
    CASE_OUT="$out"
  fi
}

new_sandbox() { echo "$ROOT/tests/.work/ns-$1"; }

# ═════════════════════════════════════════════════════════════════════════════
#  Cases (jeweils komplett im Namespace)
# ═════════════════════════════════════════════════════════════════════════════
case_help() {
  sandbox_setup "$SB"
  run_installer --help
  expect_rc "--help Exit 0" 0 "$CASE_RC"
  expect_contains "--help zeigt --model" "$CASE_OUT" "--model URL"
  expect_contains "--help zeigt --update" "$CASE_OUT" "--update"
  expect_contains "--help nennt llama.cpp" "$CASE_OUT" "llama.cpp"
}

case_unknown_option() {
  sandbox_setup "$SB"
  run_installer --gibtsnicht
  expect_rc "unbekannte Option → Exit != 0" nz "$CASE_RC"
  expect_contains "Meldung nennt die Option" "$CASE_OUT" "Unbekannte Option: --gibtsnicht"
}

case_default_install() {
  sandbox_setup "$SB"
  run_installer
  expect_rc "Installation Exit 0" 0 "$CASE_RC"
  expect_contains "Storage automatisch = Thin-Pool" "$CASE_OUT" "Storage automatisch: local-lvm"
  expect_contains "Template Debian 13 amd64" "$CASE_OUT" "debian-13-standard_13.6-1_amd64.tar.zst"
  expect_contains "freie CT-ID ab 200" "$CASE_OUT" "Nächste freie CT-ID: 200"
  expect_contains "Summary zeigt Web-UI-URL" "$CASE_OUT" "http://10.120.1.77:9931"
  expect_contains "Summary zeigt Root-PW" "$CASE_OUT" "Root-Passwort:"
  expect_contains "Summary zeigt llama.cpp-Version" "$CASE_OUT" "llama.cpp:"
  expect_contains "Summary nennt OpenAI-API" "$CASE_OUT" "/v1"

  expect_file "llama-server-Unit geschrieben" "$SB/etc-systemd/llama-server.service"
  expect_file "Manager-Unit geschrieben" "$SB/etc-systemd/llamacpp-manager.service"
  expect_file "Manager-Code im CT" "$SB/opt/llamacpp/manager/app.py"
  expect_file "Web-UI im CT" "$SB/opt/llamacpp/web-dist/index.html"
  expect_file "llama-server-Binary im CT" "$SB/opt/llamacpp/bin/llama-server"
  expect_file "Env-Datei im CT" "$MOCK_ROOT/etc/llamacpp/llama-server.env"
  expect_file "Root-PW-Datei im CT" "$MOCK_ROOT/root/llamacpp-root-pw.txt"
  expect_file "llama-server ist enabled" "$SB/supervisor/llama-server.enabled"
  expect_file "Manager ist enabled" "$SB/supervisor/llamacpp-manager.enabled"

  expect_contains "Unit startet llama-server lokal" "$(cat "$SB/etc-systemd/llama-server.service" 2>/dev/null)" "--host 127.0.0.1 --port 18080"
  expect_contains "Unit hat Restart=always" "$(cat "$SB/etc-systemd/llama-server.service" 2>/dev/null)" "Restart=always"
  expect_contains "Unit wartet auf Netzwerk" "$(cat "$SB/etc-systemd/llama-server.service" 2>/dev/null)" "After=network-online.target"
  expect_contains "Manager lauscht auf 0.0.0.0:9931" "$(cat "$SB/etc-systemd/llamacpp-manager.service" 2>/dev/null)" "--host 0.0.0.0 --port 9931"
  expect_contains "Env-Datei nennt Modell" "$(cat "$MOCK_ROOT/etc/llamacpp/llama-server.env" 2>/dev/null)" "MODEL_FILE=/opt/llamacpp/models/Qwen3-1.7B-Q4_K_M.gguf"

  expect_calls "pct create mit rootfs auf Thin-Pool" "pct create 200 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst --hostname llamacpp --cores 4 --memory 4096 --swap 1024 --rootfs local-lvm:20"
  expect_calls "onboot=1" "--onboot 1"
  expect_calls "unprivilegiert" "--unprivileged 1"
  expect_calls "nesting aktiv" "--features nesting=1"
  expect_no_calls "auf Erfolgspfad wird nichts gelöscht" "pct destroy 200"
}

case_explicit_id() {
  sandbox_setup "$SB"
  echo "250 stopped anders" >> "$MOCK_STATE/ct-list.txt"
  run_installer --id 251
  expect_rc "explizite ID Exit 0" 0 "$CASE_RC"
  expect_contains "CT-ID 251 verwendet" "$CASE_OUT" "CT-ID: 251 (explizit)"
  expect_calls "pct create 251" "pct create 251 "
}

case_id_conflict() {
  sandbox_setup "$SB"
  echo "210 running fremdct" >> "$MOCK_STATE/ct-list.txt"
  run_installer --id 210
  expect_rc "belegte ID → Exit != 0" nz "$CASE_RC"
  expect_contains "Meldung: ID vergeben" "$CASE_OUT" "CT-ID 210 ist bereits vergeben"
  expect_no_calls "kein create bei Kollision" "pct create 210"
}

case_storage_pve8() {
  sandbox_setup "$SB"
  cat > "$MOCK_STATE/pvesm-rootdir.txt" <<'STORE'
Name             Type     Status           Total            Used       Available
local            dir      active         984.00 GiB      123.00 GiB      861.00 GiB
local-lvm        lvmthin  active         157.00 GiB        0.00 GiB      157.00 GiB
STORE
  run_installer
  expect_rc "PVE-8-Format Exit 0" 0 "$CASE_RC"
  expect_contains "Thin-Pool trotz PVE-8-Format" "$CASE_OUT" "Storage automatisch: local-lvm"
  expect_contains "Größe korrekt geparst" "$CASE_OUT" "157.0 GB frei"
}

case_storage_full_thin() {
  sandbox_setup "$SB"
  cat > "$MOCK_STATE/pvesm-rootdir.txt" <<'STORE'
Name             Type     Status           Total            Used       Available        %
local            dir      active         984.00 GiB      123.00 GiB      861.00 GiB    12.50
local-lvm        lvmthin  active          10.00 GiB       10.00 GiB        0.00 GiB   100.00
STORE
  run_installer
  expect_rc "voller Thin-Pool Exit 0" 0 "$CASE_RC"
  expect_contains "Fallback auf dir-Storage" "$CASE_OUT" "Storage automatisch: local"
}

case_zfs_ranking() {
  sandbox_setup "$SB"
  cat > "$MOCK_STATE/pvesm-rootdir.txt" <<'STORE'
Name             Type     Status           Total            Used       Available        %
local            dir      active         984.00 GiB      123.00 GiB      861.00 GiB    12.50
local-zfs        zfspool  active         500.00 GiB       50.00 GiB      450.00 GiB    10.00
STORE
  run_installer
  expect_contains "zfs schlägt dir" "$CASE_OUT" "Storage automatisch: local-zfs"
}

case_explicit_storage_invalid() {
  sandbox_setup "$SB"
  run_installer --storage nixda
  expect_rc "ungültiger Storage → Exit != 0" nz "$CASE_RC"
  expect_contains "Diagnose: Storage nicht aktiv" "$CASE_OUT" "Storage 'nixda' ist nicht aktiv"
  expect_contains "Diagnose nennt local-lvm" "$CASE_OUT" "local-lvm (lvmthin, 157.0 GB frei)"
}

case_template_download() {
  sandbox_setup "$SB"
  : > "$MOCK_STATE/pveam-list.txt"
  run_installer
  expect_rc "Template-Download Exit 0" 0 "$CASE_RC"
  expect_contains "Download angekündigt" "$CASE_OUT" "lade es nach local"
  expect_calls "pveam download local debian-13" "pveam download local debian-13-standard_13.6-1_amd64.tar.zst"
}

case_no_template_at_all() {
  sandbox_setup "$SB"
  : > "$MOCK_STATE/pveam-list.txt"
  : > "$MOCK_STATE/pveam-available.txt"
  run_installer
  expect_rc "kein Template → Exit != 0" nz "$CASE_RC"
  expect_contains "Diagnose nennt pveam update" "$CASE_OUT" "pveam update && pveam available"
  expect_no_calls "kein pct create" "pct create"
}

case_no_vztmpl_storage() {
  sandbox_setup "$SB"
  # Realistisch: ein lvmthin-Pool kann keine vztmpl halten und taucht bei
  # `pvesm status --content vztmpl` gar nicht auf → leere Liste.
  cat > "$MOCK_STATE/pvesm-vztmpl.txt" <<'STORE'
Name             Type     Status           Total            Used       Available        %
STORE
  : > "$MOCK_STATE/pveam-list.txt"
  run_installer
  expect_rc "kein vztmpl-Storage → Exit != 0" nz "$CASE_RC"
  expect_contains "Diagnose: vztmpl fehlt" "$CASE_OUT" "Kein Storage mit Content 'vztmpl'"
}

case_fail_spawn() {
  sandbox_setup "$SB"
  export FAIL_SPAWN=1
  run_installer
  expect_rc "Spawn-Fehler → Exit != 0" nz "$CASE_RC"
  expect_contains "Diagnose nennt Arch" "$CASE_OUT" "Erwartete Template-Arch: amd64"
  expect_calls "halb gestarteter CT wird aufgeräumt" "pct destroy 200"
}

case_fail_create_partial() {
  sandbox_setup "$SB"
  export FAIL_CREATE_PARTIAL=1
  run_installer
  expect_rc "Partial-Create → Exit != 0" nz "$CASE_RC"
  expect_contains "Aufräumen angekündigt" "$CASE_OUT" "Räume unvollständigen Container 200 auf"
  expect_calls "destroy nach Partial-Create" "pct destroy 200"
}

case_dns_broken() {
  sandbox_setup "$SB"
  export DNS_FAIL_ALWAYS=1
  run_installer
  expect_rc "DNS-Ausfall → Exit != 0" nz "$CASE_RC"
  expect_contains "Fallback-Nameserver geschrieben" "$CASE_OUT" "schreibe Fallback-Nameserver"
  expect_contains "Diagnose DNS" "$CASE_OUT" "DNS im Container weiterhin ohne Funktion"
}

case_dns_flaky() {
  sandbox_setup "$SB"
  export DNS_FAIL_EVERY=4
  run_installer
  expect_rc "flaky DNS wird toleriert" 0 "$CASE_RC"
  expect_contains "DNS 3x bestätigt" "$CASE_OUT" "DNS im Container funktioniert (3x bestätigt)"
}

case_no_network() {
  sandbox_setup "$SB"
  export MOCK_IP=""
  run_installer
  expect_rc "keine IP → Exit != 0" nz "$CASE_RC"
  expect_contains "Diagnose: keine IP" "$CASE_OUT" "hat nach 60 s keine IP bekommen"
}

case_no_model() {
  sandbox_setup "$SB"
  run_installer --no-model
  expect_rc "--no-model Exit 0" 0 "$CASE_RC"
  expect_contains "Download übersprungen" "$CASE_OUT" "Modell-Download übersprungen"
  expect_contains "Hinweis: kein Modell aktiv" "$CASE_OUT" "Kein Modell aktiv"
  expect_no_calls "kein HF-Download" "curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 https://huggingface.co"
  expect_no_file "llama-server nach --no-model nicht enabled" "$SB/supervisor/llama-server.enabled"
}

case_custom_model() {
  sandbox_setup "$SB"
  run_installer --model "https://huggingface.co/x/y/resolve/main/Llama-3.2-3B-Q4_K_M.gguf"
  expect_rc "eigenes Modell Exit 0" 0 "$CASE_RC"
  expect_file "eigener Dateiname im CT" "$SB/opt/llamacpp/models/Llama-3.2-3B-Q4_K_M.gguf"
  expect_contains "Env zeigt eigenes Modell" "$(cat "$SB/opt/../ct-root/etc/llamacpp/llama-server.env" 2>/dev/null)" "Llama-3.2-3B-Q4_K_M.gguf"
}

case_model_download_fail() {
  sandbox_setup "$SB"
  export FAIL_MODEL_DOWNLOAD=1
  run_installer
  expect_rc "Modell-Fehler → Exit != 0" nz "$CASE_RC"
  expect_contains "Meldung: Download fehlgeschlagen" "$CASE_OUT" "Modell-Download fehlgeschlagen"
}

case_apt_fail() {
  sandbox_setup "$SB"
  export FAIL_APT=1
  run_installer
  expect_rc "apt-Fehler → Exit != 0" nz "$CASE_RC"
  expect_contains "Setup-Fehlerzeile sichtbar" "$CASE_OUT" "Setup-Fehler: exit"
  expect_contains "Fehlerkette nennt Log" "$CASE_OUT" "Vollständiges Log"
}

case_ctx_and_ports() {
  sandbox_setup "$SB"
  run_installer --ctx 4096 --port 9944 --llama-port 18099 --threads 2
  expect_rc "eigene Ports/Ctx Exit 0" 0 "$CASE_RC"
  expect_contains "UI-Port in Unit" "$(cat "$SB/etc-systemd/llamacpp-manager.service" 2>/dev/null)" "--port 9944"
  expect_contains "llama-Port in Unit" "$(cat "$SB/etc-systemd/llama-server.service" 2>/dev/null)" "--port 18099"
  expect_contains "CTX in Env" "$(cat "$MOCK_ROOT/etc/llamacpp/llama-server.env" 2>/dev/null)" "CTX=4096"
  expect_contains "Threads in Env" "$(cat "$MOCK_ROOT/etc/llamacpp/llama-server.env" 2>/dev/null)" "THREADS=2"
}

case_bad_port() {
  sandbox_setup "$SB"
  run_installer --port 99999
  expect_rc "ungültiger Port → Exit != 0" nz "$CASE_RC"
  expect_contains "Port-Validierung" "$CASE_OUT" "Ungültiger Port"
  expect_no_calls "kein create bei Port-Fehler" "pct create"
}

case_update() {
  sandbox_setup "$SB"
  run_installer
  expect_rc "Erstinstallation OK" 0 "$CASE_RC"
  mkdir -p "$SB/opt/llamacpp/models"
  echo "ALTE-MODELL-DATEI" > "$SB/opt/llamacpp/models/bleibt.gguf"
  : > "$MOCK_STATE/calls.log"
  run_installer --update
  expect_rc "--update Exit 0" 0 "$CASE_RC"
  expect_contains "Update meldet Ziel-Container" "$CASE_OUT" "Ziel-Container: 200"
  expect_contains "Update startet llama-server neu" "$CASE_OUT" "llama-server gesund"
  expect_file "Modell bleibt erhalten" "$SB/opt/llamacpp/models/bleibt.gguf"
  expect_no_calls "Update legt keinen neuen CT an" "pct create"
  expect_no_calls "Update liest gespeichertes PW" "pct exec 200 -- cat /root/llamacpp-root-pw.txt"
}

case_update_stopped_ct() {
  sandbox_setup "$SB"
  run_installer
  sed -i 's/^200 running/200 stopped/' "$MOCK_STATE/ct-list.txt"
  : > "$MOCK_STATE/calls.log"
  run_installer --update
  expect_rc "Update auf gestopptem CT Exit 0" 0 "$CASE_RC"
  expect_contains "CT wurde gestartet" "$CASE_OUT" "starte ihn"
  expect_calls "pct start 200" "pct start 200"
}

case_update_no_ct() {
  sandbox_setup "$SB"
  run_installer --update
  expect_rc "Update ohne CT → Exit != 0" nz "$CASE_RC"
  expect_contains "Meldung: kein Container" "$CASE_OUT" "Kein Container 'llamacpp' gefunden"
}

case_status() {
  sandbox_setup "$SB"
  run_installer
  : > "$MOCK_STATE/calls.log"
  run_installer --status
  expect_rc "--status Exit 0" 0 "$CASE_RC"
  expect_contains "Status zeigt CT-ID" "$CASE_OUT" "CT-ID:      200"
  expect_contains "Status zeigt Modell" "$CASE_OUT" "Modell:"
  expect_contains "Status zeigt Web-UI" "$CASE_OUT" "Web-UI:     http://10.120.1.77:9931"
  expect_contains "Status zeigt Root-PW" "$CASE_OUT" "Root-PW:    MockPasswort1234"
  expect_no_calls "Status installiert nichts" "pct create"
}

case_status_stopped() {
  sandbox_setup "$SB"
  run_installer
  sed -i 's/^200 running/200 stopped/' "$MOCK_STATE/ct-list.txt"
  run_installer --status
  expect_rc "--status bei gestopptem CT Exit 0" 0 "$CASE_RC"
  expect_contains "Status zeigt stopped" "$CASE_OUT" "Status:     stopped"
}

case_status_no_ct() {
  sandbox_setup "$SB"
  run_installer --status
  expect_rc "--status ohne CT Exit 0" 0 "$CASE_RC"
  expect_contains "Hinweis kein Container" "$CASE_OUT" "Kein Container 'llamacpp' gefunden"
}

case_uninstall() {
  sandbox_setup "$SB"
  run_installer
  : > "$MOCK_STATE/calls.log"
  run_installer --uninstall --yes
  expect_rc "--uninstall Exit 0" 0 "$CASE_RC"
  expect_calls "CT gestoppt" "pct stop 200"
  expect_calls "CT gelöscht" "pct destroy 200"
  if ! grep -q "^ *200 " "$MOCK_STATE/ct-list.txt" 2>/dev/null; then pass "CT aus der Liste entfernt"
  else fail "CT aus der Liste entfernt" "Zeile 200 noch vorhanden: $(cat "$MOCK_STATE/ct-list.txt")"; fi
}

case_reboot() {
  sandbox_setup "$SB"
  run_installer
  expect_rc "Installation vor Reboot OK" 0 "$CASE_RC"

  # Reboot-Simulation: active-Flags wegwerfen, CT auf stopped setzen.
  rm -f "$SB"/supervisor/*.active
  sed -i 's/^200 running/200 stopped/' "$MOCK_STATE/ct-list.txt"

  # Was der Boot macht: onboot startet den CT, systemd startet nur ENABLED Units.
  sed -i 's/^200 stopped/200 running/' "$MOCK_STATE/ct-list.txt"
  local unit
  for unit in llama-server llamacpp-manager; do
    if [[ -f "$SB/supervisor/${unit}.enabled" ]]; then
      : > "$SB/supervisor/${unit}.active"
    fi
  done

  expect_contains "CT-Config hat onboot" "$(cat "$MOCK_STATE/create-args.txt")" "--onboot 1"
  expect_file "llama-server nach Reboot enabled" "$SB/supervisor/llama-server.enabled"
  expect_file "Manager nach Reboot enabled" "$SB/supervisor/llamacpp-manager.enabled"
  expect_file "llama-server läuft nach Reboot" "$SB/supervisor/llama-server.active"
  expect_file "Manager läuft nach Reboot" "$SB/supervisor/llamacpp-manager.active"

  # App antwortet nach dem Reboot wieder
  run_installer --status
  expect_contains "nach Reboot: Web-UI-Check läuft" "$CASE_OUT" "Web-UI:     http://10.120.1.77:9931"
  expect_contains "nach Reboot: Manager aktiv" "$CASE_OUT" "Manager:    active"
}

case_dollar_zero_fallback() {
  sandbox_setup "$SB"
  run_installer
  # Einzeiler-Form: bash -c "<script>" -- --status  ($0 == "--", erstes Arg "--status")
  local out rc
  out="$(bash -c "$(cat "$INSTALLER")" -- --status 2>&1; echo "HARNESS_RC=$?")"
  rc="$(grep -o 'HARNESS_RC=[0-9]*' <<<"$out" | tail -1 | cut -d= -f2 || true)"
  expect_rc "Einzeiler-Form (-- --status) Exit 0" 0 "${rc:-1}"
  expect_contains "Option nach -- erkannt" "$out" "LlamaCpp-Status"
}

case_dollar_zero_update() {
  sandbox_setup "$SB"
  run_installer
  local out rc
  out="$(bash -c "$(cat "$INSTALLER")" -- --update 2>&1; echo "HARNESS_RC=$?")"
  rc="$(grep -o 'HARNESS_RC=[0-9]*' <<<"$out" | tail -1 | cut -d= -f2 || true)"
  expect_rc "Einzeiler-Form (-- --update) Exit 0" 0 "${rc:-1}"
  expect_contains "Update nach -- erkannt" "$out" "Ziel-Container: 200"
}

case_dirty_app_dir() {
  # Live-Fund ProxSmartHome CT 203: `pct push` mit Verzeichnis-Quelle legte
  # am Ziel DATEIEN an; der nächste Lauf scheiterte an `mkdir -p` (File exists).
  sandbox_setup "$SB"
  mkdir -p "$SB/opt/llamacpp"
  : > "$SB/opt/llamacpp/web-dist"
  : > "$SB/opt/llamacpp/manager"
  run_installer
  expect_rc "Installation mit Datei-Resten Exit 0" 0 "$CASE_RC"
  expect_file "Manager-Verzeichnis nach Reparatur" "$SB/opt/llamacpp/manager/app.py"
  expect_file "Web-UI nach Reparatur" "$SB/opt/llamacpp/web-dist/index.html"
}

case_push_dir_as_file() {
  # Regression: PVE macht aus einer Verzeichnis-Quelle eine Datei.
  # Der Installer darf sich davon nicht mehr abhängig machen (Tarball-Push).
  sandbox_setup "$SB"
  export MOCK_PUSH_DIR_AS_FILE=1
  run_installer
  expect_rc "Installation trotz push-Dir-als-Datei Exit 0" 0 "$CASE_RC"
  expect_file "Manager-Code vorhanden" "$SB/opt/llamacpp/manager/app.py"
  expect_file "Web-UI vorhanden" "$SB/opt/llamacpp/web-dist/index.html"
}

case_force_no_tty() {
  # Live-Fund: `--force` blieb ohne TTY an der confirm-Rückfrage hängen.
  sandbox_setup "$SB"
  echo "201 running llamacpp" >> "$MOCK_STATE/ct-list.txt"
  local out rc
  out="$(setsid -w bash "$INSTALLER" --force </dev/null 2>&1; echo "HARNESS_RC=$?")"
  rc="$(grep -o 'HARNESS_RC=[0-9]*' <<<"$out" | tail -1 | cut -d= -f2 || true)"
  expect_rc "--force ohne TTY Exit 0" 0 "${rc:-1}"
  expect_contains "--force ersetzt kommentarlos" "$out" "Ersetze Container 201"
  expect_contains "--force löscht den alten CT" "$out" "Container 201 gelöscht"
  expect_calls "pct destroy 201" "pct destroy 201"
  expect_no_calls "keine Rückfrage-Meldung" "Kein Terminal für die Rückfrage"
}

case_missing_libgomp() {
  # Live-Fund: llama.cpp linkt gegen libgomp.so.1, das im nackten
  # Debian-13-Template FEHLT -> "llama-server startet nicht".
  # Der Installer muss (a) libgomp1 mitinstallieren und (b) bei Fehlschlag die
  # echte Ausgabe + ldd-Diagnose zeigen statt einer generischen Meldung.
  sandbox_setup "$SB"
  # Fake-llama-server, der wie ein fehlendes libgomp scheitert
  local rel="$MOCK_FIXTURES/llama-src/llama-b13081"
  mkdir -p "$rel"
  cat > "$rel/llama-server" <<'FAKE'
#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "./llama-server: error while loading shared libraries: libgomp.so.1: cannot open shared object file: No such file or directory" >&2
  exit 127
fi
exit 0
FAKE
  chmod +x "$rel/llama-server"
  tar --owner=0 --group=0 -czf "$MOCK_FIXTURES/llama-release.tar.gz" -C "$MOCK_FIXTURES/llama-src" llama-b13081
  run_installer
  expect_rc "fehlende Bibliothek → Exit != 0" nz "$CASE_RC"
  expect_contains "echte Fehlerausgabe sichtbar" "$CASE_OUT" "error while loading shared libraries"
  expect_contains "Diagnose nennt libgomp" "$CASE_OUT" "libgomp"
  expect_contains "Diagnose zeigt ldd" "$CASE_OUT" "Fehlende Bibliotheken (ldd)"
  expect_contains "libgomp1 wird mitinstalliert" "$(cat "$MOCK_STATE/calls.log")" "libgomp1"
}

case_trap_chain() {
  sandbox_setup "$SB"
  export FAIL_MODEL_DOWNLOAD=1
  run_installer
  expect_contains "Fehlerkette: Exit-Code" "$CASE_OUT" "Exit-Code"
  expect_contains "Fehlerkette: Zeile" "$CASE_OUT" "in Zeile"
  expect_contains "Fehlerkette: Befehl" "$CASE_OUT" "Fehlgeschlagener Befehl"
  expect_contains "Fehlerkette: Log-Tail" "$CASE_OUT" "Letzte Logzeilen"
  expect_contains "Fehlerkette: Container bleibt" "$CASE_OUT" "wurde NICHT gelöscht"
  expect_contains "Fehlerkette: --debug-Befehl" "$CASE_OUT" "--debug"
}


# ── Main (nur beim direkten Aufruf – beim `source` aus dem Treiber NICHT) ───
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  CASE="$1"
  SB="$ROOT/tests/.work/ns-$CASE"
  rm -rf "$SB"; mkdir -p "$SB" "$(dirname "$RESULT_FILE")"
  "$CASE"
fi
