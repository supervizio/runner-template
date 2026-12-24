"""external-e2e.yml's report step, and the one that looks for native legs whose
machine was lost, run as written with a stand-in `gh`.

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

# Answers the steps' calls to gh: the job list, filtered by the step's own
# --jq, and the status POST, whose fields it records.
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
if [ -n "$filter" ]; then
  # A list read twice can change in between: JOBS.2 is the second reading.
  if [ -e "$JOBS.read" ] && [ -e "$JOBS.2" ]; then JOBS="$JOBS.2"; fi
  touch "${JOBS%.2}.read"
  jq -r "$filter" "$JOBS"
fi
"""

# Answers the report step's call for a job's log: 200 and the log, or 404.
FAKE_CURL = """#!/usr/bin/env bash
set -euo pipefail
grep -qx 'Authorization: Bearer rt'
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    https://api.test/repos/o/r/actions/jobs/*/logs) log="${1%/logs}"; log="$LOGS/${log##*/}" ;;
  esac
  shift
done
if [ -e "$log" ]; then cat "$log" > "$out"; printf 200; else echo '{}' > "$out"; printf 404; fi
"""

# A leg whose machine was lost: the job is over, its tests step is not.
LOST = "lost"
TESTS = "Full test suite"
LABELS = {"macos-amd64": "macos-26-intel", "windows-amd64": "windows-latest"}


def job(number, name, conclusion):
    """One entry of the jobs API, as far as the two steps read it."""
    steps = [{"name": "Set up job", "status": "completed", "conclusion": "success"}]
    tests = {"name": TESTS, "status": "completed", "conclusion": conclusion, "started_at": "2030-01-02T03:17:40Z"}
    if conclusion in (LOST, None):
        tests.update(status="in_progress", conclusion=None)
    return {"id": number, "name": "e2e " + name, "steps": steps + [tests],
            "status": "in_progress" if conclusion is None else "completed",
            "conclusion": "failure" if conclusion == LOST else conclusion,
            "completed_at": None if conclusion is None else "2030-01-02T04:04:03Z",
            "labels": [LABELS.get(name, "ubuntu-26.04")]}


def write_jobs(path, listed):
    with open(path, "w", encoding="utf-8") as fh:
        json.dump({"jobs": [job(n, name, c) for n, (name, c) in enumerate(listed.items(), 1)
                            if c is not ...]}, fh)


def step_script(name):
    with open(WORKFLOW, encoding="utf-8") as fh:
        lines = fh.read().splitlines()
    step = lines.index("      - name: " + name)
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

    def post(self, jobs=None, needs=None, logs=None):
        """Every job green unless overridden. `jobs` maps a job name to its
        conclusion (None: still running; a missing entry is given as ...);
        `logs` a job name to the lines of its log. Leaves the table's rows in
        self.rows."""
        listed = {name: "success" for name in NATIVE + BSD + ADVISORY}
        listed.update(jobs or {})
        result = {"ack": {"result": "success"}, "native": {"result": "success"},
                  "native-lost": {"result": "success", "outputs": {"legs": "[]"}},
                  "native-retry": {"result": "skipped", "outputs": {}}}
        for leg in BSD:
            result[leg] = {"result": "success", "outputs": {"bootstrapped": "true"}}
            result[leg + "-retry"] = {"result": "skipped", "outputs": {}}
        result.update(needs or {})
        with tempfile.TemporaryDirectory() as tmp:
            paths = {n: os.path.join(tmp, n) for n in ("gh", "curl", "jobs.json", "posted", "summary", "report.sh", "logs")}
            with open(paths["gh"], "w", encoding="utf-8") as fh:
                fh.write(FAKE_GH)
            os.chmod(paths["gh"], stat.S_IRWXU)
            with open(paths["curl"], "w", encoding="utf-8") as fh:
                fh.write(FAKE_CURL)
            os.chmod(paths["curl"], stat.S_IRWXU)
            write_jobs(paths["jobs.json"], listed)
            os.mkdir(paths["logs"])
            for name, lines in (logs or {}).items():
                with open(os.path.join(paths["logs"], str(list(listed).index(name) + 1)), "w", encoding="utf-8") as fh:
                    fh.writelines("2030-01-02T03:20:00.1234567Z " + line + "\n" for line in lines)
            with open(paths["report.sh"], "w", encoding="utf-8") as fh:
                fh.write(step_script("Aggregate + set final commit status"))
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], JOBS=paths["jobs.json"],
                       LOGS=paths["logs"], TMPDIR=tmp,
                       POSTED=paths["posted"], GITHUB_STEP_SUMMARY=paths["summary"],
                       NEEDS_JSON=json.dumps(result), GH_TOKEN="x", RT_TOKEN="rt", GITHUB_API_URL="https://api.test",
                       GITHUB_REPOSITORY="o/r", GITHUB_RUN_ID="1", SOURCE_REPO="o/s",
                       SOURCE_SHA="0" * 40, CHECK_NAME="e2e-public/1-1")
            subprocess.run(["bash", "-e", paths["report.sh"]], env=env, check=True, capture_output=True)
            with open(paths["posted"], encoding="utf-8") as fh:
                fields = dict(line.split("=", 1) for line in fh.read().splitlines())
            with open(paths["summary"], encoding="utf-8") as fh:
                cells = [[c.strip() for c in line.strip("|\n").split("|")] for line in fh if line.startswith("| ")]
            self.rows = {c[0]: c[1:] for c in cells}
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

    # --- lost machines ------------------------------------------------------

    def retry(self, attempt2, result, **more):
        """macos-amd64 lost its machine and was given another."""
        legs = json.dumps([{"platform": "macos-amd64", "runner": "macos-26-intel"}])
        return self.post({"macos-amd64": LOST, "macos-amd64 (retry)": attempt2, **more.pop("jobs", {})},
                         {"native": {"result": "failure"},
                          "native-lost": {"result": "success", "outputs": {"legs": legs}},
                          "native-retry": {"result": result, "outputs": {}}}, **more)

    def test_a_lost_machine_whose_retry_passes(self):
        self.assertEqual(self.retry("success", "success"),
                         ("success", "e2e: success -- 0 of 9 gating legs failing"))
        self.assertEqual(self.rows["macos-amd64"],
                         ["success", "gating, retried: attempt 1 lost its machine", "-"])

    def test_a_lost_machine_whose_retry_fails(self):
        self.assertEqual(
            self.retry("failure", "failure",
                       logs={"macos-amd64 (retry)": ["BEGIN one at 2030-01-02T03:17:40Z", "FAILED one (exit 101, 3 s)"]}),
            ("failure", "e2e: failure -- 1 of 9 gating legs failing: macos-amd64"))
        self.assertIn("last begun: one at", self.rows["macos-amd64"][2])

    def test_a_machine_lost_twice(self):
        self.assertEqual(self.retry(LOST, "failure"),
                         ("failure", "e2e: failure -- 1 of 9 gating legs failing; machine lost: macos-amd64"))
        self.assertEqual(self.rows["macos-amd64"][2],
                         "no log (HTTP 404); tests began at 2030-01-02T03:17:40Z, job ended at 2030-01-02T04:04:03Z")

    def test_a_retry_that_never_started(self):
        for result in ("skipped", "cancelled", "failure"):
            with self.subTest(result):
                self.assertEqual(self.retry(..., result),
                                 ("failure", "e2e: failure -- 1 of 9 gating legs failing; not finished: macos-amd64"))
                self.assertEqual(self.rows["macos-amd64"][2], "the job never started")

    def test_a_retry_that_passes_does_not_hide_a_red_leg(self):
        self.assertEqual(self.retry("success", "success", jobs={"linux-arm64": "failure"}),
                         ("failure", "e2e: failure -- 1 of 9 gating legs failing: linux-arm64"))

    def test_green_legs_with_a_red_retry_matrix(self):
        self.assertEqual(self.retry("success", "cancelled"),
                         ("failure", "e2e: failure -- 0 of 9 gating legs failing; native matrix: cancelled"))

    def test_a_lost_machine_nobody_looked_for(self):
        self.assertEqual(
            self.post({"macos-amd64": LOST},
                      {"native": {"result": "failure"}, "native-lost": {"result": "failure", "outputs": {}}}),
            ("failure", "e2e: failure -- 1 of 9 gating legs failing; machine lost: macos-amd64"))

    # --- how far a leg got --------------------------------------------------

    def far(self, *lines):
        self.post({"linux-amd64": "failure"}, {"native": {"result": "failure"}}, {"linux-amd64": lines})
        return self.rows["linux-amd64"][2]

    def test_the_table_says_what_failed_and_what_began_last(self):
        self.assertEqual(
            self.far("BEGIN one at 2030-01-02T03:17:40Z", "FAILED one (limit of 600 s reached, 611 s)",
                     "BEGIN two at 2030-01-02T03:27:51Z", "FAILED two (exit 101, 4 s)\r",
                     "BEGIN three at 2030-01-02T03:27:55Z", "PASSED three (exit 0, 5 s)"),
            "failed: one (limit of 600 s reached, 611 s); two (exit 101, 4 s); "
            "last begun: three at 2030-01-02T03:27:55Z, passed (exit 0, 5 s)")

    def test_a_stage_without_an_end(self):
        self.assertEqual(
            self.far("BEGIN one at 2030-01-02T03:17:40Z", "test one::two ... "),
            "last begun: one at 2030-01-02T03:17:40Z, no end in the log, job ended at 2030-01-02T04:04:03Z")

    def test_what_a_test_prints_is_not_taken_for_the_runners_lines(self):
        self.assertEqual(
            self.far("BEGIN one at 2030-01-02T03:17:40Z", "FAILED other (exit 1, 1 s)", "FAILED one | `x` (a|b)",
                     "BEGIN | at x", "PASSED one (exit 0, 2 s)"),
            "last begun: one at 2030-01-02T03:17:40Z, passed (exit 0, 2 s)")

    def test_a_leg_that_never_reached_its_tests(self):
        self.assertEqual(self.far("no such bundle"), "no stage began")

    def test_a_red_guest_is_read_the_same_way(self):
        self.post(needs={"netbsd-amd64": {"result": "failure", "outputs": {"bootstrapped": "true"}}},
                  logs={"netbsd-amd64": ["BEGIN one at 2030-01-02T03:17:40Z", "FAILED one (exit 1, 2 s)"]})
        self.assertEqual(self.rows["netbsd-amd64"][2],
                         "failed: one (exit 1, 2 s); last begun: one at 2030-01-02T03:17:40Z, failed (exit 1, 2 s)")


@unittest.skipUnless(RUNNABLE, "the step runs on Linux, with bash and jq")
class LostMachines(unittest.TestCase):

    def look(self, jobs, native="failure", second=None):
        listed = {name: "success" for name in NATIVE + BSD}
        listed.update(jobs)
        with tempfile.TemporaryDirectory() as tmp:
            paths = {n: os.path.join(tmp, n) for n in ("gh", "jobs.json", "output", "lost.sh")}
            with open(paths["gh"], "w", encoding="utf-8") as fh:
                fh.write(FAKE_GH)
            os.chmod(paths["gh"], stat.S_IRWXU)
            write_jobs(paths["jobs.json"], listed)
            if second is not None:
                write_jobs(paths["jobs.json"] + ".2", dict(listed, **second))
            with open(paths["lost.sh"], "w", encoding="utf-8") as fh:
                fh.write(step_script("Look for them"))
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], JOBS=paths["jobs.json"],
                       GITHUB_OUTPUT=paths["output"], GH_TOKEN="x", NATIVE=native, SETTLE_S="0",
                       GITHUB_REPOSITORY="o/r", GITHUB_RUN_ID="1")
            subprocess.run(["bash", "-e", paths["lost.sh"]], env=env, check=True, capture_output=True)
            with open(paths["output"], encoding="utf-8") as fh:
                name, value = fh.read().rstrip("\n").split("=", 1)
        self.assertEqual(name, "legs")
        return json.loads(value)

    def test_every_leg_green(self):
        self.assertEqual(self.look({}, native="success"), [])

    def test_a_lost_leg_gets_the_same_kind_of_machine(self):
        self.assertEqual(self.look({"macos-amd64": LOST, "windows-amd64": LOST}),
                         [{"platform": "windows-amd64", "runner": "windows-latest"},
                          {"platform": "macos-amd64", "runner": "macos-26-intel"}])

    def test_an_answer_is_never_tried_again(self):
        self.assertEqual(self.look({"linux-amd64": "failure", "linux-arm64": "cancelled", "macos-arm64": "skipped"}), [])

    def test_a_running_leg_and_a_lost_guest_are_not_its_business(self):
        self.assertEqual(self.look({"macos-arm64": None, "netbsd-amd64": LOST}), [])

    def test_a_conclusion_that_arrives_late_is_an_answer(self):
        self.assertEqual(self.look({"macos-amd64": LOST}, second={"macos-amd64": "failure"}), [])

    def test_the_step_it_looks_for_exists(self):
        with open(WORKFLOW, encoding="utf-8") as fh:
            native = fh.read().split("\n  native:\n")[1].split("\n  native-lost:\n")[0]
        self.assertIn("\n      - name: " + TESTS + "\n", native)


if __name__ == "__main__":
    unittest.main()
