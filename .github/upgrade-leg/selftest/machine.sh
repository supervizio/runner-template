#!/bin/sh
# Runs IN A MACHINE, as root: in-machine.sh with a stand-in kit, on each system
# whose shell and tools it has to do with. POSIX sh, base system only.
#
# usage: machine.sh <.github/upgrade-leg>. Leaves the last result of a passed
# case in /root/upgrade-leg/result, for a job that brings it back.
set -u
leg="$(cd "${1:?directory}" && pwd)"
stage=/root/upgrade-leg

# try <what> <exit code of in-machine.sh> <recorded code> <candidate, as shell> [state] [limit]
try() {
  rm -rf "$stage"
  mkdir -p "$stage/old" "$stage/new" "$stage/result"
  cp "$leg/in-machine.sh" "$stage/"
  cp -R "$leg/selftest/kit" "$stage/kit"
  echo "stand-in for the published package" > "$stage/old/old.pkg"
  echo "$4" > "$stage/new/new.pkg"
  echo "${5:-ready}" > "$stage/state"
  printf 'asset=old.pkg\ncandidate=new.pkg\nfrom=0.0.1\nlimit=%s\nwait=7\n' "${6:-60}" > "$stage/env"
  rc=0
  sh "$stage/in-machine.sh" > /tmp/upgrade-leg-out 2>&1 || rc=$?
  code="$(cat "$stage/result/code" 2>/dev/null || echo none)"
  if [ "$rc" != "$2" ] || [ "$code" != "$3" ]; then
    cat /tmp/upgrade-leg-out
    # shellcheck disable=SC2009 # for a reader
    ps -ax -o pid= -o stat= -o comm= -o args= 2>/dev/null | grep supervizio | cat -vet; ls -l /proc/1/comm
    echo "::error::$1: exit $rc and code $code, expected $2 and $3"
    exit 1
  fi
  if [ "$rc" = 0 ] && [ "$code" != none ]; then
    for p in /usr/local/bin/supervizio /etc/supervizio /var/log/supervizio "$stage/old" "$stage/new" "$stage/kit"; do
      [ ! -e "$p" ] || { echo "::error::$1: $p is still there"; exit 1; }
    done
  fi
  echo "OK: $1"
}
says() { grep -q "$1" /tmp/upgrade-leg-out || { cat /tmp/upgrade-leg-out; echo "::error::the output does not say: $1"; exit 1; }; }

try "the kit is not run when there is nothing to upgrade" 0 none 'EXIT=1' untested
try "it lost something, and the machine is emptied" 0 1 'EXIT=1 LEAVE=yes'
try "wrong arguments, after an installation" 0 2 'EXIT=2 LEAVE=yes'
try "not tested, with the old version left running" 0 77 'EXIT=77 LEAVE=yes SAY="[UNTESTED] stand-in"'
try "exit 0 with something left: emptied too" 0 0 'EXIT=0 LEAVE=yes'
begin="$(date +%s)"
try "a script that never ends is stopped, its children too" 0 137 'SAY=hang LEAVE=yes' ready 5
[ "$(($(date +%s) - begin))" -lt 120 ] || { echo "::error::the limit of 5 s took more than 120"; exit 1; }
# It would run for 900 s. A dead one still has its number until init reads it.
i=0
while kill -0 "$(cat /tmp/upgrade-leg-hang)" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 1; i=$((i + 1)); done
[ "$i" -lt 20 ] || { echo "::error::the child of a stopped script still runs"; exit 1; }
says 'stopped after 5 s'
try "a file that stays stops the leg" 1 77 'EXIT=77 LEAVE=files'
says '^::error::the machine could not be emptied.*/etc/supervizio;'
rm -rf /etc/supervizio
try "an agent that still runs stops the leg" 1 77 'EXIT=77 LEAVE=process'
says '^::error::the machine could not be emptied.*a running agent;'
kill -9 "$(cat /tmp/upgrade-leg-pid)"
rm -f /tmp/upgrade-leg-*
try "both rounds pass" 0 0 'SAY="=== the upgrade from 0.0.1 keeps the service as it was ==="'
