#!/usr/bin/env bash
# What on-runner.sh must refuse. Needs no guest.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

capture() { # <uname -s> <probe output>
  rm -rf "$tmp/cap"
  mkdir "$tmp/cap"
  printf '%s\n' "$1" > "$tmp/cap/uname-s"
  printf '%s\n' "$2" > "$tmp/cap/probe.out"
}
check() { # <pass|fail> <what> <os> <validator>
  local got=pass
  "$here/../on-runner.sh" "$tmp/cap" "$3" "$4" > "$tmp/out" 2>&1 || got=fail
  [ "$got" = "$1" ] || { cat "$tmp/out"; echo "::error::$2: expected $1, got $got"; exit 1; }
  echo "OK ($1): $2"
}

good='{"kernel":"OpenBSD"}'
capture OpenBSD "$good"
check pass "a complete capture" OpenBSD "$here/validator.sh"
check fail "a capture from another OS than the leg's" NetBSD "$here/validator.sh"

capture OpenBSD "warning: x
$good"
check fail "text among the JSON" OpenBSD "$here/validator.sh"
capture OpenBSD '{"kernel":"Linux"}'
check fail "a failed assertion of the validator" OpenBSD "$here/validator.sh"
capture OpenBSD "$good"
rm "$tmp/cap/uname-s"
check fail "a capture that did not finish" OpenBSD "$here/validator.sh"
rm -r "$tmp/cap"
check fail "no capture at all" OpenBSD "$here/validator.sh"

capture OpenBSD "$good"
# shellcheck disable=SC2016 # the validators below expand these, not this script
printf 'set -e\nr=$(uname -r)\necho "Platform: openbsd $r"\necho "Platform: openbsd"\n' > "$tmp/v-uname.sh"
check fail "a validator asking uname something not recorded" OpenBSD "$tmp/v-uname.sh"
# shellcheck disable=SC2016
printf 'set -e\necho "Platform: openbsd"\n"$1" --version\n' > "$tmp/v-bin.sh"
check fail "a validator calling the binary for something not recorded" OpenBSD "$tmp/v-bin.sh"
printf 'echo "Platform: linux"\n' > "$tmp/v-linux.sh"
check fail "a validator that judged another platform" OpenBSD "$tmp/v-linux.sh"
