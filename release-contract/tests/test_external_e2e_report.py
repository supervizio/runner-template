"""external-e2e.yml's report step, run as written with a stand-in `gh`.

The commit status is all that is left of an external E2E run once the janitor
has deleted it, so what its description says is pinned here: the gating legs
that did not succeed are named, within GitHub's 140 characters, and nothing
that never ran reads as passed."""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOW = os.path.join(ROOT, os.pardir, ".github", "workflows", "external-e2e.yml")

NATIVE = ["linux-amd64", "linux-arm64", "windows-amd64", "windows-arm64", "macos-amd64", "macos-arm64"]
BSD = ["freebsd-amd64", "openbsd-amd64", "netbsd-amd64"]
ADVISORY = ["freebsd-arm64", "openbsd-arm64", "netbsd-arm64", "container-ubuntu", "container-alpine",
            "container-scratch"]

# Answers the step's two calls: the job list, filtered by the step's own --jq,
# and the status POST, whose fields it records.
FAKE_GH = """#!/usr/bin/env bash
set -euo pipefail
filter=""
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) filter="$2"; shift ;;
    -f) printf '%s\\n' "$2" >> "$POSTED"; shift ;;
  esac
  shift
done
if [ -n "$filter" ]; then jq -r "$filter" "$JOBS"; fi
"""


def report_script():
    with open(WORKFLOW, encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    step = lines.index("      - name: Aggregate + set final commit status")
    start = lines.index("        run: |", step) + 1
    body = []
    for line in lines[start:]:
        if line and not line.startswith(" " * 10):
            break
        body.append(line)
    return textwrap.dedent("\n".join(body)) + "\n"


# The step runs on Linux only; in Actions a missing tool must fail, not skip.
RUNNABLE = sys.platform.startswith("linux") and (
    "GITHUB_ACTIONS" in os.environ or all(shutil.which(t) for t in ("bash", "jq")))


@unittest.skipUnless(RUNNABLE, "the report step runs on Linux, with bash and jq")
class ExternalE2eStatus(unittest.TestCase):

    def post(self, jobs=None, needs=None):
        """Every job green unless overridden. `jobs` maps a job name to its
        conclusion (None: still running; a missing entry is given as ...)."""
        listed = {name: "success" for name in NATIVE + BSD + ADVISORY}
        listed.update(jobs or {})
        result = {"ack": {"result": "success"}, "native": {"result": "success"}}
        for leg in BSD:
            result[leg] = {"result": "success", "outputs": {"bootstrapped": "true"}}
            result[leg + "-retry"] = {"result": "skipped", "outputs": {}}
        result.update(needs or {})
        with tempfile.TemporaryDirectory() as tmp:
            paths = {n: os.path.join(tmp, n) for n in ("gh", "jobs.json", "posted", "summary", "report.sh")}
            with open(paths["gh"], "w", encoding="utf-8") as fh:
                fh.write(FAKE_GH)
            os.chmod(paths["gh"], stat.S_IRWXU)
            with open(paths["jobs.json"], "w", encoding="utf-8") as fh:
                json.dump({"jobs": [{"name": "e2e " + n, "conclusion": c}
                                    for n, c in listed.items() if c is not ...]}, fh)
            with open(paths["report.sh"], "w", encoding="utf-8") as fh:
                fh.write(report_script())
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], JOBS=paths["jobs.json"],
                       POSTED=paths["posted"], GITHUB_STEP_SUMMARY=paths["summary"],
                       NEEDS_JSON=json.dumps(result), GH_TOKEN="x", RT_TOKEN="x",
                       GITHUB_REPOSITORY="o/r", GITHUB_RUN_ID="1", SOURCE_REPO="o/s",
                       SOURCE_SHA="0" * 40, CHECK_NAME="e2e-public/1-1")
            subprocess.run(["bash", "-e", paths["report.sh"]], env=env, check=True, capture_output=True)
            with open(paths["posted"], encoding="utf-8") as fh:
                fields = dict(line.split("=", 1) for line in fh.read().splitlines())
        self.assertLessEqual(len(fields["description"]), 140)
        return fields["state"], fields["description"]

    def test_all_green(self):
        self.assertEqual(self.post(), ("success", "e2e: success -- 0 of 9 gating legs failing"))

    def test_a_red_advisory_leg_is_not_named(self):
        self.assertEqual(self.post({"openbsd-arm64": "failure", "container-alpine": None}),
                         ("success", "e2e: success -- 0 of 9 gating legs failing"))

    def test_one_red_native_leg(self):
        self.assertEqual(
            self.post({"windows-amd64": "failure"}, {"native": {"result": "failure"}}),
            ("failure", "e2e: failure -- 1 of 9 gating legs failing: windows-amd64"))

    def test_native_matrix_red_with_every_leg_green(self):
        self.assertEqual(
            self.post(needs={"native": {"result": "cancelled"}}),
            ("failure", "e2e: failure -- 0 of 9 gating legs failing; native matrix: cancelled"))

    def test_native_matrix_red_beside_a_red_bsd_leg(self):
        self.assertEqual(
            self.post(needs={"native": {"result": "failure"},
                             "netbsd-amd64": {"result": "failure", "outputs": {"bootstrapped": "true"}}}),
            ("failure", "e2e: failure -- 1 of 9 gating legs failing; native matrix: failure: netbsd-amd64"))

    def test_a_retried_guest_that_passes_is_not_named(self):
        self.assertEqual(
            self.post(needs={"freebsd-amd64": {"result": "failure", "outputs": {}},
                             "freebsd-amd64-retry": {"result": "success", "outputs": {"bootstrapped": "true"}}}),
            ("success", "e2e: success -- 0 of 9 gating legs failing"))

    def test_a_retried_guest_that_fails_is_named(self):
        self.assertEqual(
            self.post(needs={"freebsd-amd64": {"result": "failure", "outputs": {}},
                             "freebsd-amd64-retry": {"result": "failure", "outputs": {}}}),
            ("failure", "e2e: failure -- 1 of 9 gating legs failing: freebsd-amd64"))

    def test_what_never_ran_is_named_under_what_it_was(self):
        # A running leg, one absent from the job list, a result `needs` does not
        # carry, and a cancelled guest whose retry never started.
        state, description = self.post(
            {"linux-amd64": "cancelled", "macos-arm64": None, "linux-arm64": ...,
             "windows-arm64": "failure"},
            {"native": {"result": "failure"},
             "openbsd-amd64": {"outputs": {"bootstrapped": "true"}},
             "netbsd-amd64": {"result": "cancelled", "outputs": {}}})
        self.assertEqual(state, "failure")
        self.assertEqual(description,
                         "e2e: failure -- 6 of 9 gating legs failing: windows-arm64; cancelled: linux-amd64; "
                         "missing: openbsd-amd64; not finished: linux-arm64 +2 more")

    def test_a_cancelled_guest_whose_retry_never_started_is_skipped_not_passed(self):
        self.assertEqual(
            self.post(needs={"netbsd-amd64": {"result": "cancelled", "outputs": {}}}),
            ("failure", "e2e: failure -- 1 of 9 gating legs failing; skipped: netbsd-amd64"))

    def test_nothing_started(self):
        skipped = {"result": "skipped", "outputs": {}}
        self.assertEqual(
            self.post({leg: ... for leg in NATIVE},
                      {"native": {"result": "skipped"}, **{leg: skipped for leg in BSD}}),
            ("failure", "e2e: failure -- 9 of 9 gating legs failing; not finished: linux-amd64 linux-arm64 "
                        "windows-amd64 windows-arm64 macos-amd64 +4 more"))

    def test_every_leg_red_cuts_whole_names_and_says_how_many(self):
        red = {"result": "failure", "outputs": {"bootstrapped": "true"}}
        self.assertEqual(
            self.post({leg: "failure" for leg in NATIVE},
                      {"native": {"result": "failure"}, **{leg: red for leg in BSD}}),
            ("failure", "e2e: failure -- 9 of 9 gating legs failing: linux-amd64 linux-arm64 windows-amd64 "
                        "windows-arm64 macos-amd64 macos-arm64 +3 more"))


if __name__ == "__main__":
    unittest.main()
