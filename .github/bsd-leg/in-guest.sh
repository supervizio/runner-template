#!/bin/sh
# Runs INSIDE a FreeBSD, NetBSD or OpenBSD guest: records what the installed
# binary says there, for on-runner.sh to judge once the files are back on the
# runner. The guest installs nothing for this: see CLAUDE.md.
#
# usage: in-guest.sh <binary> <output-directory> <release the leg names>
#
# POSIX sh, base system only.
set -eu

bin="${1:?binary}" out="${2:?output directory}" want="${3:?release}"
mkdir -p "$out"

# The guest is the release the leg is named after. 15.1-RELEASE-p2 is 15.1;
# 7.10 is not 7.1.
have="$(uname -r)"
case "$have" in
  "$want" | "$want"[-_]*) ;;
  *) echo "::error::this guest runs $(uname -s) $have, the leg says $want"; exit 1 ;;
esac

# stderr goes into the same file, as validate-probe.sh reads it (2>&1): a
# warning printed among the JSON must fail the parse, not vanish here.
"$bin" --probe > "$out/probe.out" 2>&1 || {
  echo "::error::--probe failed in the guest"
  cat "$out/probe.out"
  exit 1
}
[ -s "$out/probe.out" ] || { echo "::error::--probe printed nothing"; exit 1; }

# Last: on-runner.sh takes this file as the proof that the capture finished.
uname -s > "$out/uname-s"
echo "OK: probe recorded on $(uname -s) $have ($(wc -c < "$out/probe.out" | tr -d ' ') bytes)"
