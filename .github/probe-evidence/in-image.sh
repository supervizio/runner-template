#!/usr/bin/env bash
# Runs ON THE RUNNER: records in a container started from an image whose own
# entrypoint ends at once (the Docker legs), and brings the files back.
#
# usage: in-image.sh <image> <binary in the image> <output directory> <leg>
#
# An image with no shell (scratch) is lent the runner's static busybox for the
# time of the recording: the container then holds /busybox, /bb and /tmp, which
# the image does not. The binary and the kernel's files are the same.
#
# Always exits 0: recording is advisory.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
image="${1:?image}" bin="${2:?binary}" out="${3:?output directory}" leg="${4:?leg}"
name="probe-evidence-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1' EXIT

if docker run --rm --entrypoint sh "$image" -c true >/dev/null 2>&1; then
  docker run -d --init --name "$name" --entrypoint sleep "$image" 900 >/dev/null
else
  busybox="$(command -v busybox)" || { echo "::warning::probe evidence: no shell in $image, no busybox on the runner"; exit 0; }
  docker create --init --name "$name" --entrypoint /busybox "$image" sleep 900 >/dev/null \
    && docker cp -q -L "$busybox" "$name:/busybox" \
    && docker start "$name" >/dev/null \
    && docker exec "$name" /busybox mkdir -p /bb /tmp \
    && docker exec "$name" /busybox --install -s /bb
  export PE_PATH=/bb
fi || { echo "::warning::probe evidence: no container from $image"; exit 0; }
"$here/in-container.sh" "$name" "$bin" "$out" "$leg"
exit 0
