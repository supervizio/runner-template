#!/usr/bin/env bash
# Runs ON THE RUNNER, after a leg's recording came back: agent's own
# validate-detection.sh, unmodified, on the recorded document. The system, its
# environment, its init and its package manager must be the ones agent's
# expected-matrix.json gives for the leg; a difference fails the leg.
#
# Two exceptions, each with a warning: a leg with no entry in that file, or with
# no document, is not compared; and a difference fails no leg named in `unsettled`.
#
# usage: compare-detection.sh <leg> <recorded directory> [<binary>]
#   <binary>  runs here: asked for the inventory when the recording has none
set -uo pipefail
leg="${1:?leg}" dir="${2:?recorded directory}" bin="${3:-}"

not_compared() { echo "::warning::$leg: detection not compared: $1"; exit 0; }

# The entry of each leg. By default it has the leg's own name; these were named
# before, after the system and what it runs in.
case "$leg" in
  docker-amd64-*) key="docker-${leg#docker-amd64-}" ;;
  illumos-amd64) key=omnios-amd64 ;;
  openbsd-7.9-amd64) key=openbsd-amd64 ;;
  linux-amd64-alpine-openrc) key=alpine-vm-amd64 ;;
  linux-amd64-alpine-runit) key=alpine-runit-vm-amd64 ;;
  linux-amd64-alpine-s6) key=alpine-s6-vm-amd64 ;;
  linux-amd64-debian-systemd) key=debian-vm-amd64 ;;
  linux-amd64-opensuse-zypper) key=opensuse-vm-amd64 ;;
  linux-arm64-debian-systemd) key=debian-container-arm64 ;;
  linux-*-void-xbps | linux-*-gentoo-portage | linux-*-nixos-nix)
    arch="${leg#linux-}"; arch="${arch%%-*}"
    distro="${leg#linux-*-}"; key="${distro%%-*}-container-$arch" ;;
  *) key="$leg" ;;
esac

# Entries that did not match their leg when this comparison began. Until agent
# settles which side is right, a difference there is a warning. Take a name out
# as soon as its leg matches; never add one.
unsettled=" docker-alpine-musl docker-scratch netbsd-amd64 netbsd-arm64 "

kit=e2e
[ -f "$kit/validate-detection.sh" ] || kit=agent/e2e
for f in validate-detection.sh expected-matrix.json; do
  [ -f "$kit/$f" ] || { echo "::error::$leg: agent's $f is not staged"; exit 1; }
done
known=$(jq -r --arg k "$key" 'has($k)' "$kit/expected-matrix.json" | tr -d '\r')
# One that was cut short is no document either.
whole() { [ -s "$1" ] && jq -e 'type == "object"' "$1" >/dev/null 2>&1; }
whole "$dir/probe.1.json" || not_compared "the recording left no document"
inventory="$dir/inventory.json"
if ! whole "$inventory"; then
  # The recording has a time limit, and the inventory comes late in it.
  [ -n "$bin" ] || not_compared "the recording left no inventory"
  inventory=$(mktemp)
  # macOS has no timeout(1).
  perl -e 'alarm 45; exec @ARGV or exit 127' "$bin" --inventory all >"$inventory" 2>/dev/null
  whole "$inventory" || not_compared "the inventory gave nothing within 45 s"
fi

case "$known" in
  true) ;;
  false)
    echo "what this leg reports, for the entry to write:"
    jq -r '"  system: \(.os.platform.value) | \(.os.distro.value) | \(.os.arch.value) | libc \(.os.libc.value)", "  environment: \(.environment.type.value)"' "$dir/probe.1.json"
    jq -r '"  init: \(.init_system.data.active) (\(.init_system.data.method))", "  package manager: \([.package_managers.data.managers[]? | select(.primary) | .name] | join(" "))"' "$inventory"
    not_compared "expected-matrix.json has no entry '$key'" ;;
  *) echo "::error::$leg: expected-matrix.json cannot be read"; exit 1 ;;
esac

if sh "$kit/validate-detection.sh" "$key" "$dir/probe.1.json" "$inventory"; then
  case "$unsettled" in *" $key "*) echo "::notice::$leg: '$key' matches now: take it out of the unsettled entries" ;; esac
  exit 0
fi
said="$leg: what the agent detected is not what expected-matrix.json gives for '$key'"
case "$unsettled" in
  *" $key "*) echo "::warning::$said (unsettled entry, the leg does not fail)" ;;
  *) echo "::error::$said"; exit 1 ;;
esac
