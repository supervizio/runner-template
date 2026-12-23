#!/usr/bin/env bash
# Runs ON THE RUNNER: records in a running container, and brings the files back.
#
# usage: in-container.sh <container> <binary in the container> <output directory> <leg>
# PE_PATH: the PATH inside, for an image that has none (NixOS).
#
# Always exits 0: recording is advisory.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
container="${1:?container}" bin="${2:?binary}" out="${3:?output directory}" leg="${4:?leg}"
in_container() { timeout 240 docker exec ${PE_PATH:+-e "PATH=$PE_PATH"} "$container" "$@"; }

# /opt and not /tmp: a container may mount a tmpfs there, which docker cp does
# not see.
in_container mkdir -p /opt/probe-evidence \
  && docker cp -q "$here/record.sh" "$container:/opt/probe-evidence/record.sh" \
  && in_container sh /opt/probe-evidence/record.sh "$bin" /opt/probe-evidence/out "$leg" \
  && mkdir -p "$out" \
  && docker cp -q "$container:/opt/probe-evidence/out/." "$out/" \
  || echo "::warning::probe evidence: nothing came back from container $container"
in_container rm -rf /opt/probe-evidence || true
exit 0
