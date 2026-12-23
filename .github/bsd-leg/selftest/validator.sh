#!/bin/sh
# Stand-in for agent's validate-probe.sh: same inputs (a binary to call with
# --probe, uname -s, jq), one assertion.
set -e
PLATFORM=$(uname -s | tr '[:upper:]' '[:lower:]')
echo "Platform: $PLATFORM"
JSON=$("$1" --probe 2>&1)
printf '%s' "$JSON" | jq empty
kernel=$(printf '%s' "$JSON" | jq -r .kernel | tr '[:upper:]' '[:lower:]')
[ "$kernel" = "$PLATFORM" ] || { echo "[FAIL] the probe says $kernel"; exit 1; }
echo "[PASS] $(printf '%s' "$JSON" | jq -c .)"
