#!/bin/sh
# Runs IN THE MACHINE UNDER TEST, as root, before the leg installs anything:
# in-machine.sh, from the directory prepare.sh assembled.
#
# Runs the kit's e2e/upgrade-cycle.sh and leaves its exit code and its output
# in result/, for report.sh. Its verdict is not given here: this exits 0
# whatever the script found, and 1 only when the machine still holds something
# of the agent afterwards, because the leg's own checks need a machine where it
# was never installed.
#
# POSIX sh, base system only.
set -u
stage="$(cd "$(dirname "$0")" && pwd)"
result="$stage/result"
[ "$(cat "$stage/state")" = ready ] || exit 0
# shellcheck source=/dev/null
. "$stage/env"

# kill_tree <pid>: it, then its children, which may be a package manager.
kill_tree() {
  _children="$(pgrep -P "$1" 2>/dev/null)"
  kill -9 "$1" 2>/dev/null
  for _child in $_children; do kill_tree "$_child"; done
}

# limited <seconds> <command...>: 137 and a line when it had to be killed.
# Not timeout(1): NetBSD 10 has none, and BusyBox's leaves a process behind.
# The output goes to files, never through a pipe: a service started in there
# may keep it open for ever.
limited() {
  _limit="$1"; shift
  "$@" < /dev/null &
  _cmd=$!
  (
    sleep "$_limit" &
    _nap=$!
    trap 'kill "$_nap"; exit 0' TERM
    wait "$_nap"
    # The command's end wakes the shell below, which must not stop this one
    # before the children are gone too.
    trap '' TERM
    kill_tree "$_cmd"
  ) > /dev/null 2>&1 < /dev/null &
  _watcher=$!
  wait "$_cmd" 2>/dev/null
  _rc=$?
  kill "$_watcher" 2>/dev/null
  wait "$_watcher" 2>/dev/null
  [ "$_rc" -ne 137 ] || echo "stopped after $_limit s"
  return "$_rc"
}

# A process of the agent, a finished one not yet read by its parent excepted.
running() {
  if [ -r /proc/1/comm ]; then
    # shellcheck disable=SC2013 # one path a word
    for _c in $(grep -lx supervizio /proc/[0-9]*/comm 2>/dev/null); do
      grep -q '^State:[[:space:]]*Z' "${_c%/comm}/status" 2>/dev/null || return 0
    done
    return 1
  fi
  # shellcheck disable=SC2009 # by its whole name, with its state
  ps -ax -o stat= -o comm= | grep -Eq '^[[:space:]]*[^Z[:space:]][^[:space:]]*[[:space:]]+([^[:space:]]*/)?supervizio[[:space:]]*$'
}

packaged() {
  { command -v dpkg && dpkg -s supervizio; } > /dev/null 2>&1 && return 0
  { command -v rpm && rpm -q supervizio; } > /dev/null 2>&1 && return 0
  { command -v apk && apk info -e supervizio; } > /dev/null 2>&1 && return 0
  { command -v pacman && pacman -Q supervizio; } > /dev/null 2>&1 && return 0
  { command -v xbps-query && xbps-query supervizio; } > /dev/null 2>&1 && return 0
  { [ "$(uname -s)" = FreeBSD ] && pkg -N && pkg info -e supervizio; } > /dev/null 2>&1 && return 0
  pkg_info 2>/dev/null | grep -Eqi '^(partial-)?supervizio'
}

# What the machine still holds, one line each. The account stays: no
# uninstallation removes it, and no check of a leg reads it.
left() {
  ! running || echo "a running agent"
  ! packaged || echo "its package"
  for _p in /usr/local/bin/supervizio \
    /etc/supervizio /usr/local/etc/supervizio /var/lib/supervizio /var/db/supervizio /var/log/supervizio \
    /etc/systemd/system/supervizio.service /usr/lib/systemd/system/supervizio.service /lib/systemd/system/supervizio.service \
    /etc/systemd/system/*.wants/supervizio.service \
    /etc/init.d/supervizio /etc/rc[0-6S].d/[SK][0-9][0-9]supervizio /etc/runlevels/*/supervizio \
    /etc/sv/supervizio /etc/runit/sv/supervizio /etc/service/supervizio /var/service/supervizio /run/runit/service/supervizio \
    /etc/s6/supervizio /run/service/supervizio /etc/dinit.d/supervizio /etc/dinit.d/boot.d/supervizio \
    /usr/local/etc/rc.d/supervizio /etc/rc.d/supervizio; do
    if [ -e "$_p" ] || [ -L "$_p" ]; then echo "$_p"; fi
  done
  for _p in /etc/rc.conf /etc/rc.conf.local; do
    ! grep -Eqs '^(supervizio(_enable)?=|pkg_scripts=.*supervizio)' "$_p" || echo "a line of $_p"
  done
}

empty_machine() {
  limited 300 sh "$stage/kit/setup/uninstall.sh" --remove-data
  # `apt remove` keeps the record of the configuration files, and dpkg does not
  # write one of them again on a new installation.
  { command -v dpkg && dpkg -s supervizio; } > /dev/null 2>&1 && dpkg --purge supervizio
  command -v systemctl > /dev/null 2>&1 && systemctl reset-failed supervizio
  _i=0
  while running && [ "$_i" -lt 20 ]; do sleep 1; _i=$((_i + 1)); done
}

mkdir -p "$result"
echo started > "$result/code"
begin="$(date +%s)"
# shellcheck disable=SC2154 # asset, candidate, from, limit, wait: stage/env
limited "$limit" sh "$stage/kit/e2e/upgrade-cycle.sh" --from "$stage/old/$asset" --from-version "$from" \
  --to "$stage/new/$candidate" --timeout "$wait" > "$result/log" 2>&1
code=$?
echo "$code" > "$result/code"

# The script empties the machine when it passes; a check costs nothing.
if [ "$code" -ne 0 ] || [ -n "$(left)" ]; then
  empty_machine > "$result/uninstall.log" 2>&1
fi
echo "$(($(date +%s) - begin))" > "$result/seconds"
rm -rf "$stage/old" "$stage/new" "$stage/kit"

echo "=== Upgrade from $from: e2e/upgrade-cycle.sh, exit $code, $(cat "$result/seconds") s ==="
cat "$result/log"
remains="$(left)"
if [ -n "$remains" ]; then
  echo "$remains" > "$result/remains"
  cat "$result/uninstall.log"
  echo "::error::the machine could not be emptied after the upgrade from $from: $(echo "$remains" | tr '\n' ';') the leg stops here rather than test on it"
  exit 1
fi
echo "=== the machine is empty again ==="
