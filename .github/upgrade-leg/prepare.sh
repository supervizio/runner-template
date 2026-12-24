#!/usr/bin/env bash
# Runs ON THE RUNNER: takes the published package and assembles, beside this
# checkout, .upgrade-leg/stage/ -- everything in-machine.sh needs.
#
# MODE            `release`: the step does not apply, there is no token for it
# GH_TOKEN        the leg's own token; no other step of this directory gets it
# UPGRADE_FROM    the published version, X.Y.Z
# ASSET, SHA256   its package for this machine, and what it must hash to
# CANDIDATE       the package under test
# NO_CANDIDATE    what to say when CANDIDATE is empty because this run of agent
#                 has no package for the leg; unset, an empty one is a fault
# KIT             where the tree of the candidate is (e2e/, setup/)
# NOT_APPLICABLE  why this leg has nothing to upgrade, when it has not
# UPGRADE_LIMIT, UPGRADE_WAIT  seconds: the whole script; each of its waits
#
# Exits 0 even when the package cannot be had: stage/state says so, and
# report.sh turns it into a verdict.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
stage="$here/../../stage"
from="${UPGRADE_FROM:?}"

rm -rf "$stage"
mkdir -p "$stage/result" "$stage/old" "$stage/new" "$stage/kit/e2e"
stage="$(cd "$stage" && pwd)"
cp "$here/in-machine.sh" "$stage/"

# end <state> <reason>
end() {
  printf '%s\n' "$1" > "$stage/state"
  printf '%s\n' "$2" > "$stage/reason"
  echo "Upgrade from $from: $2"
  exit 0
}

# Anything unforeseen below is this step's own failure, and is reported as one.
trap 'end broken "prepare.sh failed at line $LINENO"' ERR

[ "${MODE:-}" != release ] || end not-applicable "does not apply to a release candidate (no credential for the published package in release mode)"
[ -z "${NOT_APPLICABLE:-}" ] || end not-applicable "$NOT_APPLICABLE"
[ -n "${CANDIDATE:-}" ] || [ -z "${NO_CANDIDATE:-}" ] || end no-candidate "NOT TESTED, $NO_CANDIDATE"

[[ "${SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || end broken "no SHA-256 for ${ASSET:-the package} in the workflow"
[ -f "$KIT/e2e/upgrade-cycle.sh" ] || end untested "this kit has no e2e/upgrade-cycle.sh"
[ -s "${CANDIDATE:-}" ] || end broken "the candidate's package is not where the leg says"

# The token reaches gh through the environment, never through an argument. The
# answer's status is all that is repeated of what gh says.
old="$stage/old/$ASSET"
got=no
for _ in 1 2; do
  rm -f "$old"
  if timeout 120 gh release download "v$from" --repo supervizio/agent --pattern "$ASSET" --dir "$stage/old" 2> "$stage/gh.err" && [ -s "$old" ]; then
    got=yes
    break
  fi
  sleep "${RETRY_AFTER:-5}"
done
status="$(grep -oE 'HTTP [0-9]{3}' "$stage/gh.err" | tail -1 || true)"
rm -f "$stage/gh.err"
[ "$got" = yes ] || { rm -f "$old"; end untested "$ASSET could not be downloaded (${status:-no answer})"; }
[ "$(sha256sum < "$old" | cut -d' ' -f1)" = "$SHA256" ] || { rm -f "$old"; end untested "$ASSET differs from the published one"; }

cp "$CANDIDATE" "$stage/new/"
cp "$KIT/e2e/upgrade-cycle.sh" "$stage/kit/e2e/"
cp -R "$KIT/setup" "$stage/kit/setup"
{
  printf 'asset=%q\ncandidate=%q\n' "$ASSET" "$(basename "$CANDIDATE")"
  printf 'from=%q\nlimit=%q\nwait=%q\n' "$from" "${UPGRADE_LIMIT:-480}" "${UPGRADE_WAIT:-60}"
} > "$stage/env"
end ready "$ASSET is the published one"
