#!/usr/bin/env bash
# Runs ON A HOSTED RUNNER: prepare.sh, in-machine.sh and report.sh in a row,
# with stand-ins for gh and for the kit, and reads the verdict each case gets.
# sudo: in-machine.sh installs a stand-in agent on this machine.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
leg="$(dirname "$here")"
stage="$(cd "$leg/../.." && pwd)/stage"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export FAKE_TOKEN="standin-token-$RANDOM$RANDOM" FAKE_CALLS="$tmp/calls"
export UPGRADE_FROM=0.0.1 RETRY_AFTER=0
published="$(echo "stand-in for the published package" | sha256sum | cut -d' ' -f1)"

# verdict <what> <annotation level> <verdict's start> <report's exit code> [NAME=value...]
#   GH: what the stand-in for gh does. CANDIDATE_SAYS: what the kit's script does.
#   MACHINE=no: it never answered. ENFORCED. The others go to prepare.sh.
verdict() {
  local what="$1" level="$2" want="$3" wrc="$4" rc=0
  shift 4
  local GH=good CANDIDATE_SAYS='EXIT=0' MACHINE=yes ENFORCED=false pair
  local -a more=()
  for pair in "$@"; do
    case "$pair" in
      GH=* | CANDIDATE_SAYS=* | MACHINE=* | ENFORCED=*) printf -v "${pair%%=*}" '%s' "${pair#*=}" ;;
      *) more+=("$pair") ;;
    esac
  done
  : > "$FAKE_CALLS"
  : > "$tmp/summary"
  echo "$CANDIDATE_SAYS" > "$tmp/new.pkg"
  env "PATH=$here/path:$PATH" "FAKE_GH=$GH" "GH_TOKEN=$FAKE_TOKEN" MODE= ASSET=old.pkg "SHA256=$published" \
    "CANDIDATE=$tmp/new.pkg" "KIT=$here/kit" "${more[@]}" "$leg/prepare.sh" > "$tmp/out" 2>&1 \
    || { cat "$tmp/out"; echo "::error::$what: prepare.sh failed"; exit 1; }
  if [ "$MACHINE" = yes ]; then
    # shellcheck disable=SC2024 # the output file is this user's
    sudo sh "$stage/in-machine.sh" >> "$tmp/out" 2>&1 || { cat "$tmp/out"; echo "::error::$what: in-machine.sh failed"; exit 1; }
  fi
  GITHUB_STEP_SUMMARY="$tmp/summary" UPGRADE_ENFORCED="$ENFORCED" "$leg/report.sh" > "$tmp/verdict" 2>&1 || rc=$?
  local annotation="::$level title=Upgrade from 0.0.1::$want"
  [ "$level" != none ] || annotation="Upgrade from 0.0.1: $want"
  if [ "$rc" != "$wrc" ] || ! grep -qF -- "$annotation" "$tmp/verdict" || ! grep -qF -- "$want" "$tmp/summary" \
    || { [ "$level" = none ] && grep -q '^::' "$tmp/verdict"; }; then
    # Not as commands: they are what is being judged.
    sed 's/^::/: :/' "$tmp/out" "$tmp/verdict" "$tmp/summary"
    echo "::error::$what: expected exit $wrc and $level '$want', got exit $rc"
    exit 1
  fi
  if grep -rqF "$FAKE_TOKEN" "$tmp/out" "$tmp/verdict" "$tmp/summary" "$stage"; then
    echo "::error::$what: the token was written somewhere"; exit 1
  fi
  if [ -n "$(find "$stage" -name old.pkg)" ]; then echo "::error::$what: the published package is still there"; exit 1; fi
  echo "OK: $what"
}
conclusion='SAY="=== the upgrade from 0.0.1 keeps the service as it was ==="'

verdict "both rounds pass" notice "passed" 0 "CANDIDATE_SAYS=$conclusion"
verdict "both rounds pass, enforced" notice "passed" 0 "CANDIDATE_SAYS=$conclusion" ENFORCED=true
verdict "exit 0 alone is no success" warning "THE STEP BROKE: exit 0 without" 0
verdict "nor with a failed check above the conclusion" warning "THE STEP BROKE: exit 0 without" 0 \
  "CANDIDATE_SAYS=SAY='[FAIL] stand-in
=== the upgrade from 0.0.1 keeps the service as it was ==='"
verdict "exit 1" warning "FAILED: the upgrade lost something" 0 "CANDIDATE_SAYS=EXIT=1 LEAVE=yes SAY='[FAIL] 100% <gone>'"
grep -qF '[FAIL] 100%25 <gone>' "$tmp/verdict" || { echo "::error::the annotation lost the script's last lines"; exit 1; }
grep -qF '[FAIL] 100% &lt;gone&gt;' "$tmp/summary" || { echo "::error::the summary lost the script's last lines"; exit 1; }
verdict "exit 1, enforced" error "FAILED: the upgrade lost something" 1 "CANDIDATE_SAYS=EXIT=1 SAY='[FAIL] stand-in'" ENFORCED=true
verdict "exit 1 without a failed check" warning "THE STEP BROKE: exit 1 without" 0 "CANDIDATE_SAYS=EXIT=1"
verdict "exit 2" warning "THE STEP BROKE: exit 2" 0 "CANDIDATE_SAYS=EXIT=2 LEAVE=yes"
verdict "exit 2, enforced" error "THE STEP BROKE: exit 2" 1 "CANDIDATE_SAYS=EXIT=2" ENFORCED=true
verdict "exit 77" warning "NOT TESTED: no init here" 0 "CANDIDATE_SAYS=EXIT=77 LEAVE=yes SAY='[UNTESTED] no init here'"
verdict "exit 77, enforced" error "NOT TESTED: no init here" 1 "CANDIDATE_SAYS=EXIT=77 SAY='[UNTESTED] no init here'" ENFORCED=true
verdict "a mistyped switch enforces" error "NOT TESTED: no init here" 1 "CANDIDATE_SAYS=EXIT=77 SAY='[UNTESTED] no init here'" ENFORCED=False
verdict "a script that never ends" warning "THE STEP BROKE: stopped after 5 s" 0 "CANDIDATE_SAYS=SAY=hang LEAVE=yes" UPGRADE_LIMIT=5
verdict "a machine that never answers" warning "THE STEP BROKE: no result came back" 0 MACHINE=no
verdict "a machine that never answers, enforced" error "THE STEP BROKE: no result came back" 1 MACHINE=no ENFORCED=true
verdict "a refused token" warning "NOT TESTED: old.pkg could not be downloaded (HTTP 403)" 0 GH=403
[ "$(wc -l < "$FAKE_CALLS")" = 2 ] || { echo "::error::a failed download is tried twice"; exit 1; }
verdict "a refused token, enforced" error "NOT TESTED: old.pkg could not be downloaded (HTTP 403)" 1 GH=403 ENFORCED=true
verdict "no such package" warning "NOT TESTED: old.pkg could not be downloaded (HTTP 404)" 0 GH=404
verdict "an empty file" warning "NOT TESTED: old.pkg could not be downloaded (no answer)" 0 GH=empty
verdict "other bytes" warning "NOT TESTED: old.pkg differs from the published one" 0 GH=other
if grep -Eq '[0-9a-f]{64}' "$tmp/out" "$tmp/verdict" "$tmp/summary"; then echo "::error::a mismatch prints a hash"; exit 1; fi
verdict "other bytes, enforced" error "NOT TESTED: old.pkg differs from the published one" 1 GH=other ENFORCED=true
verdict "no hash in the workflow" warning "THE STEP BROKE: no SHA-256" 0 SHA256=
verdict "no candidate" warning "THE STEP BROKE: the candidate's package" 0 CANDIDATE=/nonexistent
verdict "a kit from before the script" warning "NOT TESTED: this kit has no" 0 KIT=/nonexistent
# Enforced, and green all the same: neither says anything against the candidate.
verdict "a run without the package, enforced" warning "NOT TESTED, stand-in has the binary only" 0 CANDIDATE= "NO_CANDIDATE=stand-in has the binary only" ENFORCED=true
[ ! -s "$FAKE_CALLS" ] || { echo "::error::a run without the package asks for the published one"; exit 1; }
verdict "a package where it may be absent" notice "passed" 0 "CANDIDATE_SAYS=$conclusion" "NO_CANDIDATE=stand-in has the binary only"
verdict "release mode" none "does not apply to a release candidate" 0 MODE=release GH_TOKEN= CANDIDATE= KIT=/nonexistent ENFORCED=true
[ ! -s "$FAKE_CALLS" ] || { echo "::error::release mode asks for the published package"; exit 1; }
verdict "no package for this machine, enforced" none "0.0.1 has no package for it" 0 "NOT_APPLICABLE=0.0.1 has no package for it" GH_TOKEN= SHA256= ENFORCED=true
[ ! -s "$FAKE_CALLS" ] || { echo "::error::a leg without a package asks for one"; exit 1; }
