#!/usr/bin/env bash
# Self-test of libprobe-e2e-guards.sh on a hosted Windows or macOS machine, with
# stand-ins for metrics_report: one that behaves, one that commits the fault the
# check is there for, one that never has the occasion.
#
# Usage: libprobe-e2e-guards-selftest.sh
set -uo pipefail

guards=$(cd "$(dirname "$0")" && pwd)/libprobe-e2e-guards.sh
work=$(mktemp -d) || exit 1
bad=0

say() { echo "$1: $2"; [ "$1" = ok ] || bad=$((bad + 1)); }
has() { if grep -Eq "$2" "$work/log"; then say ok "$1"; else say BAD "$1 (no line '$2')"; fi; }
hasnt() { if grep -Eq "$2" "$work/log"; then say BAD "$1 (line '$2')"; else say ok "$1"; fi; }
# The guard's own ::error:: lines are what is tested here, not annotations.
run() { "$@" >"$work/log" 2>&1; echo "rc=$?" >>"$work/log"; sed 's/^/    /; s/^    ::/    :/' "$work/log"; }

windows() {
  cd "$work" || exit 1
  local answered='{"metrics":{"os_updates":{"updates":[]}},"diagnostics":{"os_updates":{"reason":"NOT_PRESENT","detail":"none pending"}},"timings":{"os_updates":{"duration_ns":7000000000}}}'
  local silent='{"metrics":{"os_updates":null},"diagnostics":{"os_updates":{"reason":"TIMEOUT","detail":"cut"}},"timings":{"os_updates":{"duration_ns":180000000000}}}'

  # First: in a leg too, PowerShell has run before the control.
  echo "--- the search with its variables"
  run bash "$guards" percent-control all
  has "it answers" '^control: the search with all variables: [0-9]+ pending, result 2, '
  has "and leaves no folder: the variables are the cause" '^control: it leaves nothing where it was started$'

  echo "--- nothing new"
  mkdir 'old %name%'
  bash "$guards" percent-note state
  echo "$answered" >report.json
  run bash "$guards" percent-check state report.json
  has "what the search answered" '^os_updates: 0 pending, NOT_PRESENT: none pending, 7 s$'
  has "a name from before is not counted" '^PASSED percent-names \(exit 0, '
  has "the fault made on purpose leaves the folder on this machine" '^control: it leaves \./%ProgramData% where it was started'
  has "so the check is shown" '^SHOWN: '
  has "exits 0" '^rc=0$'

  echo "--- no answer"
  echo "$silent" >report.json
  run bash "$guards" percent-check state report.json
  has "a search without an answer proves nothing" '^NOT SHOWN: the search for updates gave no answer'
  hasnt "and is not called shown" '^SHOWN'
  has "nor fails the leg" '^rc=0$'

  echo "--- no report, no list from before"
  run bash "$guards" percent-check state no-such-report.json
  has "a missing report proves nothing" '^NOT SHOWN: the search for updates gave no answer'
  has "and does not fail the leg" '^rc=0$'
  run bash "$guards" percent-check no-such-state report.json
  has "nor does a missing list" '^NOT SHOWN: no list of the names from before the tests$'
  has "nor does it fail the leg" '^rc=0$'

  echo "--- a folder left behind"
  mkdir -p 'bundle/%ProgramData%/Microsoft'
  echo "$answered" >report.json
  run bash "$guards" percent-check state report.json
  has "the folder is named" '^::error::created by what ran in this leg: .*/bundle/%ProgramData%'
  has "and fails the check" '^FAILED percent-names \(1 new, [0-9]+ s\)$'
  has "exits 1" '^rc=1$'
  rm -rf bundle

  echo "--- a folder left in the system directory"
  mkdir "$(cygpath -u "$SYSTEMROOT")/System32/%Selftest%"
  run bash "$guards" percent-check state report.json
  rmdir "$(cygpath -u "$SYSTEMROOT")/System32/%Selftest%"
  has "is seen too" '^::error::created by .*/System32/%Selftest%'

  echo "--- the TCP/IP diagnostics counters"
  run bash "$guards" tcpip-counters
  has "both objects are asked for" "^counters of 'TCPIP Performance Diagnostics \(Per-CPU\)':"
  has "typeperf answers" '^\\TCPIP Performance Diagnostics|^Error:'
  has "never a failure" '^rc=0$'
}

macos() {
  mkdir -p "$work/bundle/bin"
  local mr=$work/bundle/bin/metrics_report before
  # What was there must be there again afterwards, links included.
  sudo -n ln -sf /usr/bin/true /usr/local/bin/podman
  before=$(ls -ld /usr/local/bin/podman; stat -f '%u %g %Lp' /usr/local/bin)
  local empty='{"metrics":{"runtime":{"available_runtimes":[]}}}'

  echo "--- looks at the owner"
  cat >"$mr" <<EOF
#!/bin/sh
for t in docker podman kubectl; do
  p=/usr/local/bin/\$t
  [ "\$(stat -f %u /usr/local/bin)\$(stat -f %u \$p)" != 00 ] || \$p --version >/dev/null
done
echo '$empty'
EOF
  chmod +x "$mr"
  run bash "$guards" root-tools "$work/bundle"
  has "every trap works by hand" ' /usr/local/bin/docker by uid 0$'
  has "none is started" '^metrics_report as root, [36] programs of .* none was started$'
  has "the control starts them" '^SHOWN: '
  has "exits 0" '^rc=0$'

  echo "--- starts whatever is there"
  cat >"$mr" <<EOF
#!/bin/sh
/usr/local/bin/kubectl version >/dev/null
echo '$empty'
EOF
  run bash "$guards" root-tools "$work/bundle"
  has "root started it" '^::error::root started a program that an ordinary account owns$'
  has "and fails the check" '^FAILED root-tools \(1 started, [0-9]+ s\)$'
  has "exits 1" '^rc=1$'

  echo "--- never looks"
  printf '#!/bin/sh\necho '"'%s'"'\n' "$empty" >"$mr"
  run bash "$guards" root-tools "$work/bundle"
  has "proves nothing" '^NOT SHOWN: .* docker podman kubectl$'
  hasnt "and is not called shown" '^SHOWN'

  echo "--- no detection"
  printf '#!/bin/sh\necho "{}"\n' >"$mr"
  run bash "$guards" root-tools "$work/bundle"
  has "a report without a detection proves nothing" '^NOT SHOWN: metrics_report as root gave no detection$'
  has "and does not fail the leg" '^rc=0$'

  echo "--- starts one, then breaks off"
  printf '#!/bin/sh\n/usr/local/bin/docker info >/dev/null\nexit 1\n' >"$mr"
  run bash "$guards" root-tools "$work/bundle"
  has "is a fault all the same" '^FAILED root-tools \(1 started, [0-9]+ s\)$'

  if [ "$before" = "$(ls -ld /usr/local/bin/podman; stat -f '%u %g %Lp' /usr/local/bin)" ]; then say ok "all is put back"; else say BAD "the directory is not as it was"; fi
  if [ -e /usr/local/bin/docker ] || [ -e /usr/local/bin/kubectl ]; then say BAD "a trap is left"; else say ok "no trap is left"; fi
  sudo -n rm -f /usr/local/bin/podman
}

case "$(uname -s)" in
  MINGW*|MSYS*) windows ;;
  Darwin) macos ;;
  *) echo "::error::nothing to check on $(uname -s)"; exit 1 ;;
esac
cd / && rm -rf "$work"
[ "$bad" = 0 ] || { echo "::error::$bad check(s) failed"; exit 1; }
echo "every check passed"
