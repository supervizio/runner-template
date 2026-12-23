#!/bin/sh
# Runs IN THE GUEST, as root, after install.sh: service-cycle.sh <workspace>
#
# install.sh grafts the agent onto the system's init, and nothing else in a BSD
# leg starts it that way. The kit under test carries the check
# (e2e/service-cycle.sh); a kit from before it had one is not a failure.
#
# POSIX sh, base system only.
set -eu
cycle="${1:?workspace}/e2e/service-cycle.sh"

if [ ! -f "$cycle" ]; then
  echo "::notice::this kit has no e2e/service-cycle.sh: the service was installed, not started through its init"
  exit 0
fi
if sh "$cycle"; then
  echo "OK: the init runs the service"
else
  rc=$?
  echo "::error::e2e/service-cycle.sh failed (exit $rc)"
  exit "$rc"
fi
