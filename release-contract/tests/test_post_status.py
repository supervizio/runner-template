"""The commit statuses e2e.yml posts stay within what GitHub accepts.

A description above 140 characters is answered 422, and a consumer that waits
for the status then waits for nothing. The poster is run as written, with a
stand-in `curl` for the refusals."""

import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GITHUB = os.path.join(ROOT, os.pardir, ".github")
POSTER = os.path.join(GITHUB, "scripts", "post-status.sh")
WORKFLOW = os.path.join(GITHUB, "workflows", "e2e.yml")
TOKEN = "not-a-real-token"

# Refuses like GitHub does: the message in the -o file, the code on stdout.
FAKE_CURL = """#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  if [ "$1" = -o ]; then printf '{"message":"Validation Failed"}' > "$2"; shift; fi
  shift
done
echo . >> "$CALLS"
printf '%s' "$CODE"
"""


def legs():
    with open(WORKFLOW, encoding="utf-8") as fh:
        return re.findall(r'^ {12}"([a-z0-9_-]+)=\$\(not_built ', fh.read(), re.M)


def environment(desc, **extra):
    return dict(os.environ, GH_TOKEN=TOKEN, SOURCE_REPO="o/r", SOURCE_SHA="0" * 40,
                STATE="failure", CONTEXT="e2e/runner-template", DESC=desc,
                TARGET_URL="https://example.invalid/run", STATUS_RETRY_DELAY="0", **extra)


RUNNABLE = sys.platform.startswith("linux") and (
    "GITHUB_ACTIONS" in os.environ or all(shutil.which(t) for t in ("bash", "jq")))


@unittest.skipUnless(RUNNABLE, "the poster runs on Linux, with bash and jq")
class PostStatus(unittest.TestCase):

    def description(self, desc):
        out = subprocess.run(["bash", POSTER, "--body"], env=environment(desc),
                             check=True, capture_output=True, encoding="utf-8").stdout
        return json.loads(out)["description"]

    def test_longest_lists_are_cut_after_the_count(self):
        names = legs()
        self.assertGreater(len(names), 20)
        count = len(names)
        for head, text in (
            ("All 0 E2E legs that had a build passed",
             f"All 0 E2E legs that had a build passed (not built for this change: {' '.join(names)})"),
            (f"{count}/{count} legs did not pass:",
             f"{count}/{count} legs did not pass: {' '.join(n + ':cancelled' for n in names)}"),
        ):
            got = self.description(text)
            self.assertEqual(len(got), 140)
            self.assertEqual(got, text[:139] + "…")
            self.assertTrue(got.startswith(head))

    def test_short_and_empty_are_untouched(self):
        for text in ("", "All 30 E2E legs passed", "é" * 140):
            self.assertEqual(self.description(text), text)

    def post(self, code):
        with tempfile.TemporaryDirectory() as tmp:
            curl = os.path.join(tmp, "curl")
            with open(curl, "w", encoding="utf-8") as fh:
                fh.write(FAKE_CURL)
            os.chmod(curl, os.stat(curl).st_mode | stat.S_IXUSR)
            calls = os.path.join(tmp, "calls")
            run = subprocess.run(
                ["bash", POSTER], capture_output=True, encoding="utf-8",
                env=environment("x", CALLS=calls, CODE=code,
                                PATH=tmp + os.pathsep + os.environ["PATH"]))
            with open(calls, encoding="utf-8") as fh:
                return run, len(fh.read().splitlines())

    def test_a_refusal_is_seen_and_fails_after_three_tries(self):
        run, tries = self.post("422")
        self.assertEqual((run.returncode, tries), (1, 3))
        self.assertEqual(run.stdout.count("::warning::"), 3)
        self.assertIn("HTTP 422 Validation Failed", run.stdout)
        self.assertNotIn(TOKEN, run.stdout + run.stderr)

    def test_accepted_once(self):
        run, tries = self.post("201")
        self.assertEqual((run.returncode, tries), (0, 1))

    def test_every_status_of_e2e_is_cut_or_short(self):
        with open(WORKFLOW, encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn("bash .rt/.github/scripts/post-status.sh", text)
        # Inline posts carry literals only; a computed text goes to the poster.
        literals = re.findall(r'\\?"description\\?":\\?"([^"\\]*)|DESC="([^"]*)"|description:"([^"]*)"',
                              text)
        self.assertTrue(literals)
        for groups in literals:
            for value in groups:
                self.assertLessEqual(len(value), 140)
        # An inline post that fails says so, with the answer.
        lines = text.splitlines()
        for i, line in enumerate(lines):
            if "curl " in line and any("/statuses/" in x for x in lines[i:i + 4]):
                self.assertIn("--fail-with-body", line)
                self.assertIn("::warning::", line)


if __name__ == "__main__":
    unittest.main()
