#!/usr/bin/env bash
# Runs ON A WINDOWS RUNNER (Git's bash): agent's own validator, unmodified, on
# the document its probe wrote there. Unlike the recording, this judges: a
# document the validator refuses fails the leg.
#
# usage: validate-document.sh <validate-probe.sh> <binary> [recorded document]
#
# Without a recorded document (release mode records nothing) the binary is asked
# for one. A validator that does not know Windows yet judges nothing: the step
# says so and passes.
set -euo pipefail

validator="${1:?validate-probe.sh}" bin="${2:?binary}" document="${3:-}"
[ -s "$validator" ] || { echo "::error::no validator at $validator"; exit 1; }
if ! grep -q -e '--document' "$validator" || ! grep -q '"windows"' "$validator"; then
  echo "::notice::the staged validate-probe.sh does not know Windows documents: nothing was judged"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
jq="$(command -v jq)" || { echo "::error::jq is missing on the runner"; exit 1; }
# jq.exe ends its lines with CR LF unless told otherwise, and "object" is then
# not "object" to a shell. Only the Windows builds know the option.
if "$jq" --binary -n 1 > /dev/null 2>&1; then
  mkdir "$work/bin"
  printf '#!/bin/sh\nexec "%s" --binary "$@"\n' "$jq" > "$work/bin/jq"
  chmod +x "$work/bin/jq"
  PATH="$work/bin:$PATH"
fi

if [ -z "$document" ] || [ ! -s "$document" ]; then
  echo "no recorded document: asking the binary"
  document="$work/probe.json"
  timeout 240 "$bin" --probe > "$document" || { echo "::error::--probe failed"; exit 1; }
fi
NO_COLOR=1 sh "$validator" --document "$document" || { echo "::error::validate-probe.sh refused the document"; exit 1; }
