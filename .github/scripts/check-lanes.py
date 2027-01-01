#!/usr/bin/env python3
"""What one file of the two lanes says and another repeats: quick.yml (pull
requests to develop), ci.yml (promotions), .github/select and the sweeps.

Run on every pull request, whatever it changes, since a wrong table is what would
leave this out. Usage: check-lanes.py, from a checkout. Needs git, and yq 4, which
GitHub's Ubuntu images carry: the standard library reads no YAML.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ".github/workflows/"
QUICK, FULL, GATE = (WORKFLOWS + name for name in ("quick.yml", "ci.yml", "post-commit.yml"))
# Jobs of quick.yml that decide or sum up, and the ones ci.yml adds.
QUICK_ONLY, FULL_ONLY = {"select", "ci-develop"}, {"promotion", "image", "ci-main"}
# They delete runs. promote.sh reads the quick run of the last pull request of
# develop and the runs of the promotion: one deleted cannot be run again.
SWEEPS = ("cleanup-external-e2e.yml", "cleanup-product-runs.yml", "sweep.yml")
# How a job that boots a guest is held back in quick.yml.
GUESTS = "inputs.guests"

errors = []


def load(path):
    """A workflow as GitHub reads it, its anchors replaced."""
    done = subprocess.run(["yq", "-o=json", "explode(.)", str(ROOT / path)], capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"{path}: {done.stderr.strip()}")
    return json.loads(done.stdout)


# --- the table: a small reading of post-commit's select/README.md -------------

def table():
    for line in (ROOT / ".github/select").read_text(encoding="utf-8").splitlines():
        words = re.sub(r"(^|\s)#.*", "", line).split()
        if words:
            yield words[0], words[1:]


def regex(pattern):
    anchored = "/" in pattern.rstrip("/")
    body = re.escape(pattern.lstrip("/")).replace(r"\?", "[^/]").replace(r"\*", "*")
    body = re.sub(r"^\*\*/", "(?:.*/)?", body)
    body = body.replace("/**/", "/(?:.*/)?")
    body = re.sub(r"/(?:\*\*)?$", "/.+", body)
    body = re.sub(r"(?<![.)])\*(?!/)", "[^/]*", body)
    return re.compile(("" if anchored else "(?:.*/)?") + body)


TABLE = [(job, pattern, regex(pattern)) for job, patterns in table() for pattern in patterns if pattern != "*"]
ALWAYS = {job for job, patterns in table() if "*" in patterns}


def due(path):
    """The jobs the table gives a path; empty when no line names it: all are due."""
    return {job for job, _, pattern in TABLE if pattern.fullmatch(path)}


# --- what a job reads ---------------------------------------------------------

TRACKED = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, text=True,
                         check=True).stdout.rstrip("\0").split("\0")
NAMED = re.compile(r"(?:\.github|release-contract)/[A-Za-z0-9_./-]+")


def texts(node):
    """Every text of a job, but what it only fetches."""
    if isinstance(node, dict):
        for key, value in node.items():
            if key != "sparse-checkout":
                yield from texts(value)
    elif isinstance(node, list):
        for value in node:
            yield from texts(value)
    elif isinstance(node, str):
        yield node


def code(text):
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def home(path):
    """The folder whose files name each other by their last name: .github/<folder>,
    or the action's own."""
    parts = path.split("/")
    return "/".join(parts[:3 if parts[1] == "actions" else 2]) + "/"


def reads(workflow, document):
    """The tracked files named by the jobs quick.yml starts in a workflow, then by
    these files: by a path, or by the last name of a file of the same folder."""
    found = {workflow}
    jobs = [job for job in document["jobs"].values() if GUESTS not in str(job.get("if", ""))]
    queue = [(None, "\n".join(code(text) for text in texts([jobs, document.get("env", {})])))]
    while queue:
        folder, text = queue.pop()
        names = [match.rstrip("./") for match in NAMED.findall(text)]
        new = {path for path in TRACKED for name in names if path == name or path.startswith(name + "/")}
        if folder:
            new |= {path for path in TRACKED if path.startswith(folder)
                    and re.search(r"(?<![\w.-])" + re.escape(path.rsplit("/", 1)[-1]) + r"(?![\w.-])", text)}
        for path in sorted(new - found):
            found.add(path)
            # A workflow that a test reads is not run by it.
            if not path.endswith(".md") and not path.startswith(WORKFLOWS):
                queue.append((home(path), code((ROOT / path).read_text(encoding="utf-8", errors="replace"))))
    return {path for path in found if not path.endswith(".md")}


# --- the checks ---------------------------------------------------------------

def main():
    quick, full = load(QUICK)["jobs"], load(FULL)["jobs"]
    selected = set(quick) - QUICK_ONLY
    for name, jobs in (("the table", {job for job, _ in table()}), ("ci.yml", set(full) - FULL_ONLY)):
        if jobs != selected:
            errors.append(f"{name} and quick.yml do not hold the same jobs: {sorted(jobs ^ selected)}")
    if not {"lanes", "addresses"} <= ALWAYS:
        errors.append("lanes and addresses must be due on every pull request (`*`)")

    for job in sorted(selected):
        gate = "${{ contains(fromJSON(needs.select.outputs.jobs), '%s') }}" % job
        if quick[job].get("if") != gate:
            errors.append(f"quick.yml: the condition of {job} is not {gate}")
        called = quick[job].get("uses")
        if called != full.get(job, {}).get("uses"):
            errors.append(f"{job} does not call the same workflow in quick.yml and in ci.yml")
        if "with" in full.get(job, {}):
            errors.append(f"ci.yml: {job} passes an input; a promotion leaves nothing out")
        if called:
            workflow = called.removeprefix("./")
            for path in sorted(reads(workflow, load(workflow))):
                if due(path) and job not in due(path):
                    errors.append(f".github/select: {job} reads {path}, which only reaches {sorted(due(path))}")

    if due(QUICK):
        errors.append(f".github/select: {QUICK} must run everything: no line may name it")
    for path in TRACKED:
        if path.endswith(".md"):
            continue
        if path.startswith((WORKFLOWS, ".github/actions/", ".github/scripts/")) and due(path) and "contract" not in due(path):
            errors.append(f".github/select: check_run_retention.py and the contract's tests read {path}: contract must name it")
    for job, pattern, compiled in TABLE:
        if not any(compiled.fullmatch(path) for path in TRACKED):
            errors.append(f".github/select: {pattern} ({job}) matches no file")

    kept = {"quick.yml", "ci.yml", "post-commit.yml"} | {str(load(path)["name"]) for path in (QUICK, FULL, GATE)}
    for name in SWEEPS:
        document = load(WORKFLOWS + name)
        swept = {word for text in texts([document["on"], document["jobs"]]) for word in re.findall(r"[\w.-]+\.ya?ml", code(text))}
        swept |= set((document["on"].get("workflow_run") or {}).get("workflows", []))
        if swept & kept:
            errors.append(f"{name} deletes runs a promotion reads: {sorted(swept & kept)}")

    for error in errors:
        print(f"::error::{error}")
    if not errors:
        print(f"{len(selected)} jobs, {len(TABLE)} patterns: the lanes agree")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
