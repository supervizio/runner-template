#!/usr/bin/env bash
# Posts one commit status and makes a refusal visible.
#
# GitHub answers 422 to a description above 140 characters. The cut is made
# here, on the body, so no caller has to measure its own text: what matters
# (the verdict and its number) comes first in it, and the whole list stays in
# the job's log and summary.
#
# In:  GH_TOKEN SOURCE_REPO SOURCE_SHA STATE CONTEXT DESC TARGET_URL
# Out: 0 once posted; 1 after three refused tries, each printed as a warning
#      with the HTTP code and GitHub's message.
# `--body` prints the request body and posts nothing.
set -euo pipefail

# jq counts characters, as GitHub does; the ellipsis takes one of the 140.
body="$(jq -nc --arg s "$STATE" --arg c "$CONTEXT" --arg d "$DESC" --arg u "$TARGET_URL" \
  '{state: $s, context: $c, target_url: $u,
    description: ($d | if length > 140 then .[0:139] + "…" else . end)}')"

if [ "${1:-}" = --body ]; then
  printf '%s\n' "$body"
  exit 0
fi

answer="$(mktemp)"
trap 'rm -f "$answer"' EXIT

for try in 1 2 3; do
  # curl prints 000 itself when no answer came.
  code="$(curl -sS -o "$answer" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $GH_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${SOURCE_REPO}/statuses/${SOURCE_SHA}" \
    -d "$body")" || true
  if [ "$code" = 201 ]; then
    echo "status posted: $CONTEXT $STATE"
    exit 0
  fi
  # One line: a newline would end the workflow command early.
  message="$(jq -r '[.message, (.errors[]?.message)] | map(select(. != null)) | join("; ")' \
    "$answer" 2>/dev/null | tr '\r\n' '  ' || true)"
  echo "::warning::commit status $CONTEXT not posted (try $try of 3): HTTP ${code:-000} ${message}"
  [ "$try" = 3 ] || sleep "${STATUS_RETRY_DELAY:-5}"
done
exit 1
