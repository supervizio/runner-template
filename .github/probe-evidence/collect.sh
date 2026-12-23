#!/usr/bin/env bash
# Runs ON THE RUNNER, after a leg's recording: checks what may be uploaded and
# stages it. collect.sh <recorded directory> <staging directory>
#
# Only the files the recorders write, by name: nothing else that lands in the
# directory, a binary least of all, can reach the artifact. A file still holding
# the shape of a token is dropped, not cleaned: the recorder cleans, so a shape
# that got here is one it does not know how to.
set -uo pipefail
from="${1:?recorded directory}" to="${2:?staging directory}"
mkdir -p "$to"
for name in meta.txt truth.before.txt truth.after.txt inventory.json inventory.err daemon.txt \
  probe.{1,2,user,root}.{json,err} probe.{1,2}.process.txt probe.txt forensic.txt; do
  f="$from/$name"
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  if [ "$(wc -c < "$f")" -gt 4194304 ]; then echo "::warning::probe evidence: $name is over 4 MiB, dropped"; continue; fi
  if LC_ALL=C grep -aqE 'gh[a-z]_[A-Za-z0-9_.-]{16,}|github_pat_[A-Za-z0-9_]{16,}|eyJ[A-Za-z0-9_+/=.-]{16,}' "$f"; then
    echo "::warning::probe evidence: $name holds the shape of a token, dropped"; continue
  fi
  # The families that hold log lines are uploaded as a shape only: names,
  # numbers and single words.
  if [ "$name" = forensic.txt ] && LC_ALL=C grep -aqvE '^(logs|firewall)\.document[a-z0-9_.?]{0,200}: [a-z0-9_?]{1,40}$' "$f"; then
    echo "::warning::probe evidence: $name holds more than a shape, dropped"; continue
  fi
  cp "$f" "$to/$name"
done
[ -s "$to/probe.1.json" ] || echo "::warning::probe evidence: this leg left no probe.1.json"
ls -l "$to"
exit 0
