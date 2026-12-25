#!/usr/bin/env bash
# Compares the library of a libprobe E2E test bundle with the system itself, on
# the legs of external-e2e.yml where that takes something of its own:
#   Linux    volumes that no hosted machine has: libprobe-storage-volumes.sh
#   Windows  the figures Windows gives by itself: libprobe-windows-facts.ps1
#
# Usage: libprobe-system-truth.sh <bundle>
#
# What asks the system is here and is public. What asks the library, and compares
# the two, is one program of the bundle, bin/system_truth:
#   system_truth read    storage|windows <library.json>
#   system_truth compare storage|windows <before.json> <library.json> <after.json>
# It ends with 1 when a figure differs. A bundle of an older commit has no such
# program: one line says so, and nothing is compared.
#
# Its BEGIN / PASSED / FAILED lines are the plan runner's, so that the report job
# of external-e2e.yml names this check as it names a stage.
# shellcheck disable=SC2329 # one of the two is called, by its name
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
bundle=${1:?bundle}
case "$(uname -s)" in
  Linux) what=storage program=$bundle/bin/system_truth ;;
  MINGW* | MSYS* | CYGWIN*) what=windows program=$bundle/bin/system_truth.exe ;;
  *) echo "::error::nothing to compare on $(uname -s)" >&2; exit 2 ;;
esac

if [ ! -f "$program" ]; then
  echo "NOT COMPARED: this bundle has no system_truth, its commit is older than the comparison"
  echo "::warning::$what: nothing was compared with the system, the bundle has no program for it"
  exit 0
fi

out=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/system-truth.XXXXXX") || exit 2

storage() {
  # Root: for the volumes, and because the tools that read them ask for it.
  local rc=0
  sudo -n bash "$here/libprobe-storage-volumes.sh" --on-a-disposable-machine "$out" "$program" || rc=$?
  # 3: the machine has none of the tools or modules, or a mirror was too slow.
  # That says nothing of the library. Every other end but 0 is a failure.
  [ "$rc" = 3 ] || return "$rc"
  echo "NOT COMPARED: none of the volumes could be made here, each NOT MADE line says why"
  echo "::warning::storage: nothing was compared with the system, no volume could be made"
}

facts() {
  # The first question to WMI took 77 s on a cold arm64 machine, the second 6 s.
  timeout -k 5 200 powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -File "$(cygpath -w "$here/libprobe-windows-facts.ps1")" -Out "$(cygpath -w "$1")" </dev/null
}

windows() {
  local rc=0
  # 3: a question had no answer. It is said, and the others are compared.
  facts "$out/before.json" || [ $? = 3 ] || { echo "::error::Windows was not asked"; return 1; }
  timeout -k 5 120 "$program" read windows "$(cygpath -w "$out/library.json")" </dev/null ||
    { echo "::error::read ended with $?"; rc=1; }
  facts "$out/after.json" || [ $? = 3 ] || { echo "::error::Windows was not asked again"; return 1; }
  [ -s "$out/library.json" ] || return 1
  timeout -k 5 60 "$program" compare windows "$(cygpath -w "$out/before.json")" \
    "$(cygpath -w "$out/library.json")" "$(cygpath -w "$out/after.json")" </dev/null ||
    { echo "::error::compare ended with $?"; rc=1; }
  return "$rc"
}

began=$(date +%s)
echo "BEGIN system-$what at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
"$what"
rc=$?
took=$(($(date +%s) - began))
if [ "$rc" = 0 ]; then
  echo "PASSED system-$what (exit 0, $took s)"
else
  echo "FAILED system-$what (exit $rc, $took s)"
fi
exit "$rc"
