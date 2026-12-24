#!/usr/bin/env bash
# What metrics_report must not do to the machine it reads. Two checks for the
# native legs of external-e2e.yml, each on the systems where it can go wrong:
#
#   percent-names (Windows)  a program started without the usual variables takes
#       a path such as %ProgramData%\x as it is written, and creates a folder of
#       that name where it runs. The search for updates is where that happened.
#   root-tools (macOS)  root must not start a docker, podman or kubectl that an
#       ordinary account can replace: Homebrew gives its directory to one.
#
# Usage:
#   libprobe-e2e-guards.sh percent-note  <state>            before the tests
#   libprobe-e2e-guards.sh percent-check <state> <report>   after the report
#   libprobe-e2e-guards.sh root-tools    <bundle>
#   libprobe-e2e-guards.sh tcpip-counters                   no check: it prints
#       which TCP/IP diagnostics counters this Windows has, and never fails
#
# A check says one of three things, and only the last one fails:
#   SHOWN      the program had the occasion and did nothing wrong
#   NOT SHOWN  the occasion never came, or the check itself could not work: the
#              leg proves nothing, and a warning says so
#   FAILED     it did it
# Each has a control which makes the fault on purpose, on the same machine: a
# trap that never closes proves nothing.
#
# Its BEGIN / PASSED / FAILED lines are the plan runner's, so that the report
# job of external-e2e.yml names a check that failed as it names a stage.
set -uo pipefail

die() { echo "::error::$*" >&2; exit 1; }

begin() { check=$1; began=$(date +%s); echo "BEGIN $check at $(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
passed() { echo "PASSED $check (exit 0, $(($(date +%s) - began)) s)"; }
failed() { echo "FAILED $check ($1, $(($(date +%s) - began)) s)"; exit 1; }
not_shown() { echo "NOT SHOWN: $*"; echo "::warning::$check: not shown: $*"; }
unreached() { not_shown "$*"; passed; exit 0; }

# --- Windows: names with a percent sign ---------------------------------------

# Every entry with a % in its name: anywhere in the workspace, and directly in
# the directories a program may be started in, the system directory first. Not in
# those for temporary files, where a % in a name means nothing.
percent_names() {
  local win; win=$(cygpath -u "${SYSTEMROOT:-${SystemRoot:-C:\\Windows}}")
  {
    find "$PWD" -name '*%*' -prune -print
    find /c /d "$win" "$win/System32" "$win/System32/wbem" \
      "$win/System32/WindowsPowerShell/v1.0" "$win/SysWOW64" \
      -maxdepth 1 -name '*%*' -print
  } 2>/dev/null | LC_ALL=C sort -u
}

# The search for updates, started as it must not be: from an empty directory,
# with nothing but SystemRoot and SystemDrive. Says whether the folder came.
# It ends as soon as the folder is there, and within 50 s: a leg pays for it.
# With `all`, for the self-test, the same search from the same place keeps every
# variable, and has three minutes: only an answer tells the two apart.
percent_control() {
  local which=${1:-bare} seconds=50 only=() work found said="" pid start shell
  work=$(mktemp -d); mkdir "$work/started-in"
  shell=$(cygpath -u "$SYSTEMROOT")/System32/WindowsPowerShell/v1.0/powershell.exe
  if [ "$which" = bare ]; then
    only=(env -i "SYSTEMROOT=$SYSTEMROOT" "SYSTEMDRIVE=${SYSTEMDRIVE:-C:}")
  else
    seconds=180
  fi
  cat >"$work/search.ps1" <<'PS'
try {
  $r = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().Search('IsInstalled=0 AND IsHidden=0')
  "$($r.Updates.Count) pending, result $($r.ResultCode)"
} catch { "no answer: $($_.Exception.Message)" }
PS
  start=$(date +%s)
  # One PowerShell, and no other to start it: the first takes 40 s on arm64.
  (cd "$work/started-in" && exec "${only[@]}" "$shell" -NoProfile -NonInteractive \
    -ExecutionPolicy Bypass -File "$(cygpath -w "$work/search.ps1")") >"$work/said" 2>&1 </dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ -n "$(find "$work/started-in" -name '*%*' -prune -print)" ]; then said="stopped, the folder is there"; break; fi
    if [ $(($(date +%s) - start)) -ge "$seconds" ]; then said="cut after $seconds s"; break; fi
    sleep 1
  done
  [ -z "$said" ] || kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  [ -n "$said" ] || said=$(tr -d '\r' <"$work/said" | head -n 1)
  echo "control: the search with $which variables: $said, $(($(date +%s) - start)) s"
  found=$(cd "$work/started-in" && find . -name '*%*' -prune -print)
  rm -rf "$work"
  if [ -n "$found" ]; then
    echo "control: it leaves $found where it was started: this machine can show the fault"
  else
    echo "control: it leaves nothing where it was started"
    return 1
  fi
}

percent_check() {
  local state=$1 report=$2 new reached
  begin percent-names
  [ -f "$state" ] || unreached "no list of the names from before the tests"
  percent_names >"$state.after"
  new=$(LC_ALL=C comm -13 "$state" "$state.after")
  if [ -s "$state" ]; then echo "there before the tests:"; cat "$state"; fi
  # A list, even an empty one, is an answer of the search. Anything else may be
  # a failure before it.
  jq -r '"os_updates: " + (if .metrics.os_updates == null then "no value" else "\(.metrics.os_updates.updates | length) pending" end)
    + (.diagnostics.os_updates | if . == null then "" else ", \(.reason): \(.detail)" end)
    + (.timings.os_updates | if . == null then ", never asked" else ", \(.duration_ns / 1e9 * 10 | round / 10) s" end)' \
    "$report" | tr -d '\r'
  reached=$(jq -r '.metrics.os_updates != null' "$report" 2>/dev/null | tr -d '\r')
  if [ -n "$new" ]; then
    echo "::error::created by what ran in this leg: $(tr '\n' ' ' <<<"$new")"
    failed "$(grep -c . <<<"$new") new"
  fi
  if [ "$reached" != true ]; then
    not_shown "the search for updates gave no answer, so nothing had the occasion to leave a folder"
  elif ! percent_control; then
    not_shown "the fault made on purpose leaves nothing on this machine either"
  else
    echo "SHOWN: the search for updates answered, and no name with a percent sign is new"
  fi
  passed
}

# --- macOS: programs an ordinary account owns -----------------------------------

tools="docker podman kubectl"

put_back() {
  local dir
  # The directory may be root's, or still be (see the control).
  sudo -n chown "$bin_owner" /usr/local/bin; sudo -n chmod "$bin_mode" /usr/local/bin
  while read -r dir; do
    for t in $tools; do sudo -n rm -f "$dir/$t"; done
    [ ! -d "$aside$dir" ] || sudo -n find "$aside$dir" -mindepth 1 -maxdepth 1 -exec mv {} "$dir/" ';'
  done <"$aside/dirs"
  sudo -n rm -rf "$aside"
}

# metrics_report as root, from the bundle. What it started is in $marks.
detect_as_root() {
  sudo -n rm -f "$marks"
  # macOS has no timeout(1). What ends here is a check that was not reached.
  (cd "$1" && sudo -n perl -e 'alarm 60; exec @ARGV or exit 127' ./bin/metrics_report) \
    >"$aside/report.json" </dev/null || return 1
  jq -e '.metrics.runtime.available_runtimes | type == "array"' "$aside/report.json" >/dev/null
}

started() { sudo -n cat "$marks" 2>/dev/null | LC_ALL=C sort | uniq -c; }

root_tools() {
  local bundle=$1 dir t me n=0
  me=$(id -un)
  begin root-tools
  [ "$(id -u)" != 0 ] || unreached "this is not an ordinary account"
  [ "$(sudo -n id -u)" = 0 ] || unreached "sudo gives no root here"
  aside=$(mktemp -d) marks=$aside/marks
  bin_owner=$(stat -f %u:%g /usr/local/bin) bin_mode=$(stat -f %Lp /usr/local/bin)
  printf '%s\n' /usr/local/bin >"$aside/dirs"
  if dir=$(brew --prefix 2>/dev/null)/bin && [ "$dir" != /usr/local/bin ] && [ -d "$dir" ]; then echo "$dir" >>"$aside/dirs"; fi
  trap put_back EXIT
  while read -r dir; do
    echo "$dir: owner $(stat -f %Su:%Sg "$dir"), mode $(stat -f %Lp "$dir")"
    mkdir -p "$aside$dir"
    for t in $tools; do
      if [ -e "$dir/$t" ] || [ -L "$dir/$t" ]; then echo "set aside: $dir/$t"; sudo -n mv "$dir/$t" "$aside$dir/"; fi
      # shellcheck disable=SC2016 # the trap's own expression
      printf '#!/bin/sh\necho "%s by uid $(/usr/bin/id -u)" >>"%s"\necho "%s version 0.0.0"\n' "$dir/$t" "$marks" "$t" >"$aside/trap"
      sudo -n install -o "$me" -m 755 "$aside/trap" "$dir/$t"
      n=$((n + 1))
    done
  done <"$aside/dirs"

  # One reason to refuse them, the owner, and not that a group may write there.
  sudo -n chmod 755 /usr/local/bin

  # The marker works: each one called by hand, as root.
  while read -r dir; do for t in $tools; do sudo -n "$dir/$t" >/dev/null; done; done <"$aside/dirs"
  echo "called by hand:"; started
  [ "$(started | grep -c 'by uid 0$')" -eq "$n" ] || unreached "a trap leaves no mark when called by hand"

  # A mark counts even when the report broke off after it.
  local detected=true
  detect_as_root "$bundle" || detected=false
  if [ -n "$(started)" ]; then
    echo "started by metrics_report as root, though $me owns them:"; started
    echo "::error::root started a program that an ordinary account owns"
    failed "$(started | grep -c .) started"
  fi
  [ "$detected" = true ] || unreached "metrics_report as root gave no detection"
  echo "metrics_report as root, $n programs of $me in place: none was started"

  # The control: the same programs in the same place, now root's own and in a
  # directory of root's. Only the owner changed, so they must be started now.
  sudo -n chown 0:0 /usr/local/bin
  for t in $tools; do sudo -n chown 0:0 "/usr/local/bin/$t"; done
  detect_as_root "$bundle" || unreached "metrics_report as root gave no detection"
  echo "control, the same programs given to root:"; started
  dir=""
  for t in $tools; do grep -q " /usr/local/bin/$t by uid 0\$" <<<"$(started)" || dir="$dir $t"; done
  if [ -n "$dir" ]; then
    not_shown "metrics_report does not start these even when root owns them:$dir"
  else
    echo "SHOWN: root starts these programs when they are root's, and not when they are $me's"
  fi
  passed
}

# --- Windows: the counters a report may find absent ---------------------------

tcpip_counters() {
  local object
  for object in "TCPIP Performance Diagnostics" "TCPIP Performance Diagnostics (Per-CPU)"; do
    echo "counters of '$object':"
    timeout -k 5 60 typeperf -q "$object" 2>&1 </dev/null | tr -d '\r' | head -n 200 || true
  done
}

case "${1:-}" in
  tcpip-counters) tcpip_counters ;;
  percent-note) percent_names >"${2:?state}" || true ;; # find minds a directory that is not there
  percent-check) percent_check "${2:?state}" "${3:?report}" ;;
  percent-control) percent_control "${2:-bare}" ;;
  root-tools) root_tools "${2:?bundle}" ;;
  *) die "usage: $0 percent-note <state> | percent-check <state> <report> | percent-control [bare|all] | root-tools <bundle> | tcpip-counters" ;;
esac
