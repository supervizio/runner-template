#!/usr/bin/env bash
# Runs libprobe-windows-facts.ps1 twice on a hosted Windows machine, and holds
# what it wrote against what other programs of Windows say. Then the comparison
# of libprobe-system-truth.sh, with a stand-in for the program of the bundle.
# Git Bash. It prints no address and no name of an account: the log is public.
# shellcheck disable=SC2016 # the dollars are PowerShell's and jq's
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
top=$(mktemp -d "${RUNNER_TEMP:-/tmp}/facts-selftest.XXXXXX")
fails=0
judge() { # <what> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "::error::FAIL $what"; fails=$((fails + 1)); fi
}
equal() { [ "$1" = "$2" ] || { echo "     wanted: $1"; echo "     got:    $2"; return 1; }; }
fact() { # <what> <jq filter> [<what to show when it fails>], $a the first answer and $b the second
  if jq -en --slurpfile first "$top/a.json" --slurpfile second "$top/b.json" \
    '$first[0] as $a | $second[0] as $b | '"$2" >/dev/null; then
    echo "ok   $1"
  else
    echo "::error::FAIL $1"; fails=$((fails + 1))
    [ -z "${3:-}" ] || jq -c "$3" "$top/a.json"
  fi
}
shell() { powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass "$@" </dev/null | tr -d '\r'; }
ask() { shell -File "$(cygpath -w "$here/libprobe-windows-facts.ps1")" -Out "$(cygpath -w "$1")"; }

for file in a b; do
  began=$(date +%s)
  ask "$top/$file.json"
  judge "reading $file ends with 0" equal 0 $?
  echo "     $(($(date +%s) - began)) s, $(wc -c <"$top/$file.json") bytes"
done
judge "it is what PowerShell 5.1 wrote" equal 5 "$(shell -Command '$PSVersionTable.PSVersion.Major')"
fact "every question has an answer" '$a.not_asked == [] and $b.not_asked == []' .not_asked
fact "a list is a list, of one as of many" '[$a[]
  | select(type == "object" and has("value") and has("Count"))] == []
  and ([$a.disks, $a.volumes, $a.interfaces, $a.processes, $a.services, $a.processors.times,
        $a.memory.page_files, $a.not_asked, $a.interfaces[].ipv4_addresses, $a.interfaces[].ipv6_addresses]
       | all(type == "array"))' '[.disks, .volumes, .memory.page_files, .not_asked]'

# WMI wrote it; .NET asks the kernel, by another call.
total=$(shell -Command 'Add-Type -AssemblyName Microsoft.VisualBasic; (New-Object Microsoft.VisualBasic.Devices.ComputerInfo).TotalPhysicalMemory')
fact "the memory is what the kernel tells .NET" '($a.memory.total_bytes - '"${total:-0}"') | fabs < 1048576' .memory
fact "the memory in use is some and not all" \
  '$a.memory | .available_bytes > 0 and .available_bytes < .total_bytes and .committed_bytes < .commit_limit_bytes' .memory
fact "one processor for each of the environment" \
  '$a.processors | .logical == '"${NUMBER_OF_PROCESSORS:-0}"' and (.times | length) == .logical and .cores <= .logical' .processors
fact "the time of a processor only grows" '[$a.processors.times, $b.processors.times] | transpose
  | all(.[0].cpu == .[1].cpu and .[0].idle <= .[1].idle and .[0].user <= .[1].user and .[0].privileged <= .[1].privileged)' .processors.times
# Idle, user and privileged are all there is: their sum is the time since the start.
fact "and is counted in 100 ns" '($b.ended_at - $b.system.boot_time_unix) as $up | $b.processors.times
  | all((.idle + .user + .privileged) / 1e7 | . > 0.8 * $up and . < 1.2 * $up)' '[.system, .processors.times]'
fact "a disk with a size, and bytes that only grow" '($a.disks | length) > 0
  and ([$a.disks, $b.disks] | transpose | all(.[0].number == .[1].number and .[0].size_bytes > 1e9
    and .[0].read_bytes > 0 and .[0].read_bytes <= .[1].read_bytes and .[0].write_bytes <= .[1].write_bytes))' .disks
free=$(shell -Command '(New-Object IO.DriveInfo "C").TotalSize')
fact "C: has the size that .NET gives" '$a.volumes[] | select(.name == "C:\\")
  | .size_bytes == '"${free:-0}"' and .free_bytes > 0 and .free_bytes < .size_bytes' .volumes
fact "an interface is up, with an address and bytes" '[$a.interfaces[]
  | select(.status == "Up" and (.ipv4_addresses | length) > 0 and .received_bytes > 0 and .mtu > 0)] | length > 0' \
  '[.interfaces[] | {status, hidden, mtu, received_bytes, addresses: (.ipv4_addresses | length)}]'
fact "process 4 is the kernel, and has threads" \
  '$a.processes[] | select(.pid == 4) | .name == "System" and .threads > 0 and .kernel > 0'
fact "the processes are counted twice alike" \
  '(($a.processes | length) - $a.system.process_count) | fabs <= 12' '[.system, (.processes | length)]'
fact "the event log runs, in a process of the list" '($a.services[] | select(.name == "EventLog")) as $s
  | $s.state == "Running" and $s.start_mode == "Auto" and ($a.processes | any(.pid == $s.pid))' '.services[] | select(.name == "EventLog")'

# The comparison, with a bundle that has no program, then one that agrees, then
# one that does not. A copy of a program of Windows stands in: it must be an .exe.
truth() { bash "$here/libprobe-system-truth.sh" "$top/bundle" >"$top/said" 2>&1; }
mkdir -p "$top/bundle/bin"
truth; judge "a bundle without the program is green" equal 0 $?
judge "and says that nothing was compared" grep -q '^NOT COMPARED: ' "$top/said"
cat >"$top/stand-in.cs" <<'E2'
using System; using System.IO;
class StandIn {
  static int Main(string[] a) {
    string here = AppDomain.CurrentDomain.BaseDirectory;
    if (a.Length == 3 && a[0] == "read" && a[1] == "windows") { File.WriteAllText(a[2], "{}"); return 0; }
    if (a.Length != 5 || a[0] != "compare" || a[1] != "windows") return 9;
    foreach (int i in new[] { 2, 3, 4 }) if (new FileInfo(a[i]).Length == 0) return 8;
    Console.WriteLine("COMPARED");
    return File.Exists(Path.Combine(here, "differs")) ? 1 : 0;
  }
}
E2
csc=$(find "$(cygpath -u "$SYSTEMROOT")/Microsoft.NET" -path '*v4*' -name csc.exe | head -n 1)
MSYS_NO_PATHCONV=1 "$csc" /nologo "/out:$(cygpath -w "$top/bundle/bin/system_truth.exe")" "$(cygpath -w "$top/stand-in.cs")"
truth; judge "a program that agrees is green" equal 0 $?
judge "it was given the three files" grep -q '^COMPARED' "$top/said"
judge "and the end is said as a stage's" grep -Eq '^PASSED system-windows \(exit 0, [0-9]+ s\)$' "$top/said"
touch "$top/bundle/bin/differs"
truth; judge "a program that differs is red" equal 1 $?
judge "and the end is said as a stage's too" grep -Eq '^FAILED system-windows \(exit 1, [0-9]+ s\)$' "$top/said"
[ "$fails" = 0 ] || sed 's/^::error::/error: /' "$top/said"

rm -rf -- "$top"
[ "$fails" = 0 ] || { echo "::error::$fails case(s) failed"; exit 1; }
echo "self-test: every case as expected"
