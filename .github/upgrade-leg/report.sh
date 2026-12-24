#!/usr/bin/env bash
# Runs ON THE RUNNER, after the machine: turns what in-machine.sh left into one
# verdict, in the job's summary and as an annotation.
#
# GUEST             the ssh alias of a vmactions guest that holds the result
# CONTAINER         or the container, where the stage is /opt/upgrade-leg
# UPGRADE_FROM      the published version
# UPGRADE_ENFORCED  `false`: a verdict other than "passed" is a warning.
#                   Anything else: it fails the leg. A run without the
#                   candidate's package warns whatever this says, and a leg
#                   with nothing to upgrade says so in one line.
#
# Only one thing is a success: exit code 0 AND the script's own last line. What
# was not tested, and a step that broke, have words of their own.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
stage="$here/../../stage"
result="$stage/result"
from="${UPGRADE_FROM:?}"

[ -f "$stage/state" ] || { echo "Upgrade from $from: not reached, the leg stopped before it"; exit 0; }
state="$(cat "$stage/state")"
reason="$(cat "$stage/reason")"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
rm -rf "$stage/old" "$stage/new" "$stage/kit"

if [ "$state" = not-applicable ]; then
  echo "Upgrade from $from: $reason"
  echo "Upgrade from $from: $reason" >> "$summary"
  exit 0
fi

if [ "$state" = no-candidate ]; then
  echo "Upgrade from $from: $reason" >> "$summary"
  echo "::warning title=Upgrade from $from::$reason"
  exit 0
fi

if [ "$state" = ready ]; then
  if [ -n "${GUEST:-}" ]; then
    # shellcheck disable=SC2029 # the runner's path, expanded on purpose
    timeout 60 ssh "$GUEST" "cd '$(cd "$result" && pwd)' && tar cf - ." < /dev/null | tar -xf - -C "$result"
  elif [ -n "${CONTAINER:-}" ]; then
    timeout 60 docker cp -q "$CONTAINER:/opt/upgrade-leg/result/." "$result/"
  fi
fi

log="$result/log"
[ -f "$log" ] || log=/dev/null
code="$(cat "$result/code" 2>/dev/null)"
case "$state:$code" in
  untested:*) verdict="NOT TESTED: $reason" ;;
  ready:0)
    if grep -q '^=== the upgrade from .* keeps the service as it was ===$' "$log" && ! grep -q '^\[\(FAIL\|UNTESTED\)\]' "$log"; then
      verdict=passed
    else
      verdict="THE STEP BROKE: exit 0 without the script's own conclusion"
    fi ;;
  ready:1)
    if grep -q '^\[FAIL\]' "$log"; then
      verdict="FAILED: the upgrade lost something"
    else
      verdict="THE STEP BROKE: exit 1 without a failed check"
    fi ;;
  ready:77) verdict="NOT TESTED: $(sed -n 's/^\[UNTESTED\] //p' "$log" | tail -1)" ;;
  ready:137) verdict="THE STEP BROKE: $(tail -1 "$log")" ;;
  ready:'') verdict="THE STEP BROKE: no result came back from the machine" ;;
  ready:started) verdict="THE STEP BROKE: the machine was lost during the upgrade" ;;
  ready:*) verdict="THE STEP BROKE: exit $code" ;;
  *) verdict="THE STEP BROKE: ${reason:-no reason}" ;;
esac
seconds="$(cat "$result/seconds" 2>/dev/null)"

plain() { sed 's/'"$(printf '\033')"'\[[0-9;]*m//g' "$log" | tr -d '\r'; }
{
  echo "### Upgrade from $from: ${verdict//|/ }"
  [ -z "$seconds" ] || echo "$seconds s in the machine."
  if [ -f "$result/remains" ]; then
    echo "The machine could not be emptied afterwards; it still held: $(tr '\n' ' ' < "$result/remains")"
  fi
  if [ -s "$log" ]; then
    echo "<pre>"
    plain | tail -40 | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
    echo "</pre>"
  fi
} >> "$summary"

level=warning
if [ "$verdict" = passed ]; then
  level=notice
elif [ "${UPGRADE_ENFORCED:-}" != false ]; then
  level=error
fi
message="$verdict"
[ ! -s "$log" ] || message="$message"$'\n'"$(plain | tail -5)"
message="${message//'%'/%25}"
echo "::$level title=Upgrade from $from::${message//$'\n'/%0A}"
[ "$level" != error ]
