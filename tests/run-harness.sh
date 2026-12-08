#!/usr/bin/env bash
# =============================================================================
#  LlamaCpp-Proxmox · Mock-Harness (Treiber)
#
#  Aufruf:   bash tests/run-harness.sh [case-name …]
#
#  Jeder Case läuft in einem eigenen User-/Mount-Namespace (`unshare -rm`):
#  /opt, /root und /etc/systemd/system sind Wegwerf-Bind-Mounts, das echte
#  System bleibt unberührt und der Installer besteht seinen root-Check.
#
#  Getestet: Install · --update · --uninstall · --status · Storage-Rangliste
#  (PVE 8/9, Thin zuerst) · Template-Wahl/Download · DNS (Ausfall/flaky) ·
#  Spawn-Fehler · halbe CT-Config · Reboot-Simulation · $0-Fallback/Einzeiler.
# =============================================================================
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export INSTALLER="$ROOT/install/llamacpp.sh"
export MOCKS="$ROOT/tests/mocks"
LIB="$ROOT/tests/lib.sh"
RESULTS="$ROOT/tests/.results"
mkdir -p "$RESULTS"

command -v unshare >/dev/null || { echo "unshare fehlt – Harness nicht lauffähig"; exit 1; }

# Case-Namen aus der Bibliothek ziehen (case_* -Funktionen)
mapfile -t ALL_CASES < <(grep -oE '^case_[a-z0-9_]+' "$LIB" | sort -u)

SELECTED=("$@")
if [[ ${#SELECTED[@]} -eq 0 ]]; then
  SELECTED=("${ALL_CASES[@]}")
fi

PASSED=0
FAILED=0
echo "══════════════════════════════════════════════════"
echo "  LlamaCpp-Proxmox · Mock-Harness (${#SELECTED[@]} Cases)"
echo "══════════════════════════════════════════════════"

for name in "${SELECTED[@]}"; do
  : > "$RESULTS/case"
  echo ""
  echo "── ${name}"
  ROOT="$ROOT" unshare -rm bash "$LIB" "$name" >"$RESULTS/out" 2>&1 || true
  grep -vE '^(mount:|umount:|bash: warning)' "$RESULTS/out" | sed '/^$/d' | sed 's/^/    /' || true
  if [[ -f "$RESULTS/case" ]]; then
    while IFS='|' read -r kind label detail; do
      case "$kind" in
        PASS) PASSED=$((PASSED + 1)); echo "  PASS: $label" ;;
        FAIL) FAILED=$((FAILED + 1)); echo "  FAIL: $label – $detail" ;;
      esac
    done < "$RESULTS/case"
  else
    FAILED=$((FAILED + 1))
    echo "  FAIL: Case lieferte kein Ergebnis (Namespace-Start gescheitert?)"
  fi
done

echo ""
echo "══════════════════════════════════════════════════"
echo "  Harness: ${PASSED} PASS, ${FAILED} FAIL"
echo "══════════════════════════════════════════════════"
[[ $FAILED -eq 0 ]] || exit 1
