#!/usr/bin/env bash
# Runs ON THE RUNNER, after a BSD guest wrote its capture (in-guest.sh) and the
# workspace came back: agent's validate-probe.sh, unmodified, on the guest's
# output. See CLAUDE.md for why here and not in the guest.
#
# validate-probe.sh takes two things from the machine it runs on: the output of
# `<binary> --probe`, and `uname -s`, which selects the platform's assertions.
# Both are replayed from the capture by stand-ins on a private PATH. A stand-in
# refuses any other call, so a validator that starts asking the machine
# something else fails here instead of getting the runner's answer.
#
# usage: on-runner.sh <capture-directory> <FreeBSD|NetBSD|OpenBSD> <validate-probe.sh>
# SVZ_EMULATED_CPU is passed through to the validator.
set -euo pipefail

dir="$(cd "${1:?capture directory}" && pwd)" os="${2:?operating system}" validator="${3:?validate-probe.sh}"
die() { echo "::error::$*" >&2; exit 1; }

command -v jq >/dev/null || die "jq is missing on the runner"
[ -s "$dir/probe.out" ] && [ -s "$dir/uname-s" ] || die "no complete capture in $dir: the guest's files did not come back"
[ "$(cat "$dir/uname-s")" = "$os" ] || die "the capture is from '$(cat "$dir/uname-s")', this leg tests $os"

bin="$(mktemp -d "${RUNNER_TEMP:-/tmp}/bsd-leg.XXXXXX")"
trap 'rm -rf "$bin"' EXIT
cat > "$bin/uname" <<'EOF'
#!/bin/sh
[ "$*" = "-s" ] || { echo "::error::uname $*: only -s was recorded in the guest" >&2; exit 64; }
exec cat "$BSD_LEG_CAPTURE/uname-s"
EOF
cat > "$bin/recorded-probe" <<'EOF'
#!/bin/sh
[ "$*" = "--probe" ] || { echo "::error::binary called with '$*': only --probe was recorded in the guest" >&2; exit 64; }
exec cat "$BSD_LEG_CAPTURE/probe.out"
EOF
chmod +x "$bin/uname" "$bin/recorded-probe"

BSD_LEG_CAPTURE="$dir" PATH="$bin:$PATH" sh "$validator" "$bin/recorded-probe" | tee "$bin/log"

# The validator judged this OS, and not the runner's: its Linux assertions on a
# BSD probe, or its unknown-platform defaults, would be another test.
grep -qx "Platform: $(printf '%s' "$os" | tr '[:upper:]' '[:lower:]')" "$bin/log" \
  || die "validate-probe.sh did not validate as $os"
