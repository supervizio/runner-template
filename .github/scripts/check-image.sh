#!/usr/bin/env bash
# What a plain mistake in the development image looks like without building it:
# the Dockerfile's syntax and its hadolint findings, a COPY whose source is not
# there, a base image without a fixed tag, a script or a configuration file that
# does not parse. ci.yml builds the image, on a promotion.
#
# Only findings of level "error" are refused: the files hold warnings that predate
# this.
#
# Usage: check-image.sh [<image folder>]   Needs hadolint, shellcheck, jq and yq.
set -euo pipefail

cd "${1:-.devcontainer/images}"
failed=0
fail() { echo "::error::$1"; failed=1; }

hadolint --failure-threshold error Dockerfile || fail "hadolint refuses the Dockerfile"

# A tag, and not latest. An ARG gives the default the build takes.
while read -r word image _; do
  [ "$word" = FROM ] || image="${image#BASE_IMAGE=}"
  # shellcheck disable=SC2016 # the Dockerfile's own variable
  [ "$image" != '${BASE_IMAGE}' ] || continue
  case "${image##*/}" in
    *:latest | *:) fail "the base image $image follows latest" ;;
    *:*) ;;
    *) fail "the base image $image has no tag" ;;
  esac
done < <(grep -E '^(FROM |ARG BASE_IMAGE=)' Dockerfile)

# COPY [--option=…] <source>… <destination>, on one line, as this file writes them.
while read -r -a words; do
  sources=()
  for word in "${words[@]:1}"; do
    case "$word" in --from=*) continue 2 ;; --*) ;; *) sources+=("$word") ;; esac
  done
  [ "${#sources[@]}" -ge 2 ] || { fail "cannot read: ${words[*]}"; continue; }
  unset 'sources[${#sources[@]}-1]'
  for source in "${sources[@]}"; do
    [ -e "$source" ] || fail "COPY $source: no such file in the image folder"
  done
done < <(grep -E '^COPY ' Dockerfile)

while IFS= read -r -d '' file; do
  case "$file" in
    *.sh) { bash -n "$file" && shellcheck -S error "$file"; } || fail "$file" ;;
    *.json | *.json.tpl) jq -e type "$file" > /dev/null || fail "$file is not valid JSON" ;;
    *.yaml | *.yml) yq -e 'type' "$file" > /dev/null || fail "$file is not valid YAML" ;;
  esac
done < <(git ls-files -z)

[ "$failed" = 0 ] && echo "the image's files hold together"
