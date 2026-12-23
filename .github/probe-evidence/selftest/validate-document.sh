#!/usr/bin/env bash
# validate-document.sh with stand-ins for agent's validator: one that does not
# know Windows, one that accepts, one that refuses. Runs wherever jq is.
#
# usage: validate-document.sh <binary> <recorded document>
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
bin="${1:?binary}" document="${2:?recorded document}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

echo 'exit 1 # the usage of an older one: validate-probe.sh [path]' > "$work/old.sh"
cat > "$work/new.sh" <<'VALIDATOR'
# platforms: "linux", "windows"
[ "$1" = --document ] || exit 2
# A CR after the word would make these two differ.
[ "$(jq -r type "$2")" = object ] || { echo "type is $(jq -r type "$2" | od -c | head -1)"; exit 1; }
[ "$(jq -r .standin "$2")" = true ]
VALIDATOR
{ cat "$work/new.sh"; echo 'exit 1'; } > "$work/refuses.sh"

# expect <0|1> <what> <arguments...>
expect() {
  want="$1" what="$2"; shift 2
  out="$(bash "$here/../validate-document.sh" "$@" 2>&1)" && got=0 || got=1
  if [ "$got" = "$want" ]; then echo "ok: $what"; else echo "::error::$what: exit $got, wanted $want"; failed=1; fi
  # Indented: a refusal wanted here is no annotation of the run.
  printf '%s\n' "$out" | sed 's/^/    | /'
}
expect 0 "a validator without Windows judges nothing" "$work/old.sh" "$bin" "$document"
expect 0 "the recorded document is accepted" "$work/new.sh" "$bin" "$document"
expect 0 "without a recording, the binary is asked" "$work/new.sh" "$bin" "$work/absent.json"
expect 1 "a refusal fails" "$work/refuses.sh" "$bin" "$document"
expect 1 "a missing validator fails" "$work/absent.sh" "$bin" "$document"
exit "$failed"
