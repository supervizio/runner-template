#!/usr/bin/env python3
"""Judges a recording made with the stand-in: check.py <directory> <leg>.

Every section of the truth files must hold something, or be listed for this leg
in gaps.txt with the reason. A section whose first lines are an error or a
usage message fails: it means a command this system does not take. A gap that
no longer exists fails too, so the list stays true. Prints every section, so
that a run's log can be read without the artifact.
"""
import fnmatch
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
BAD = re.compile(
    r"^usage:|\busage: |illegal option|invalid option|unrecognized option|unknown option|bad option|not found"
    r"|unknown oid|is not known|no such (file|key|process|kstat)|permission denied|operation not permitted|cannot |can't "
    r"|syntax error|keyword|^error: |invalid argument|must be root|does not exist|\(not run|\(killed|not available|ambiguous"
    r"|unrecognized sampler|environment is unavailable", re.I)
# What every system must state, whatever its own words for it are.
TOPICS = ["os.", "cpu.info", "cpu.", "load", "uptime", "memory.", "swap", "interrupts|cpu.times", "filesystems.", "disk.io",
          "network.counters", "network.protocols", "network.socket.owners", "network.routes", "network.neighbours",
          "process.list|process.stat", "process.detail", "limits.", "sensors", "power", "users", "clock.time", "clock.sync",
          "virtualisation"]


def sections(path):
    name = cmd = None
    out = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\r\n")
            if name is None:
                m = re.match(r"^### (\S+) \| (.*)$", line)
                if m:
                    name, cmd = m.groups()
                    out = []
            elif re.match(r"^### exit -?\d+$", line):
                yield name, cmd, out, int(line.split()[2])
                name = None
            else:
                out.append(line)
    if name is not None:
        yield name, cmd, out + ["(not run: no exit line)"], -1


def gaps(leg):
    found = {}
    with open(os.path.join(HERE, "gaps.txt"), encoding="utf-8") as fh:
        for line in fh:
            if line.strip() and not line.startswith("#"):
                legs, section, why = line.split(None, 2)
                if fnmatch.fnmatch(leg, legs):
                    found[section.lstrip("?")] = section.startswith("?") or why.strip()
    return found


def main():
    directory, leg = sys.argv[1:3]
    errors = []

    def read(name):
        try:
            with open(os.path.join(directory, name), encoding="utf-8", errors="replace") as fh:
                return fh.read()
        except OSError:
            errors.append(f"{name} is missing")
            return ""

    meta = dict(l.split(": ", 1) for l in read("meta.txt").splitlines() if ": " in l)
    print("\n".join(f"{k}: {v}" for k, v in meta.items()))
    known = gaps(leg)
    used = set()
    for name in ("truth.before.txt", "truth.after.txt"):
        seen = []
        read(name)
        if not os.path.exists(os.path.join(directory, name)):
            continue
        for section, _cmd, out, code in sections(os.path.join(directory, name)):
            seen.append(section)
            text = [l for l in out if l.strip()]
            bad = not text or text == ["(no output)"] or code in (124, 137) or any(BAD.search(l) for l in text[:3] + text[-2:] if len(l) < 300)
            state = "gap" if section in known else "BAD" if bad else "ok"
            if bad and section in known:
                used.add(section)
            print(f"{state:4}{name[6:-4]:7}{section:32}exit {code:<4}{len(text)} lines")
            if name == "truth.before.txt" or state == "BAD":
                for l in (text[:3] if state == "ok" else text[:12]):
                    print("        | " + l[:220])
            if state == "BAD":
                errors.append(f"{name}: {section} says nothing usable")
        for topic in TOPICS:
            if name == "truth.before.txt" and not any(s.startswith(t) for s in seen for t in topic.split("|")):
                errors.append(f"{name}: nothing about {topic}")
    for section in sorted(s for s in set(known) - used if known[s] is not True):
        errors.append(f"gaps.txt: {section} is not a gap on {leg}: remove it")

    for n in ("1", "2", "user", "root"):
        # Only macOS records as a user who may become root.
        if n == "root" and meta.get("system") != "Darwin":
            continue
        if n == "user" and ("probe.user" in known or "leg is not root" in meta.get("probe.user", "")):
            continue
        try:
            doc = json.loads(read(f"probe.{n}.json"))
            print(f"probe.{n}:", doc)
            if n == "user" and meta.get("system") != "Windows" and doc["uid"] != int(meta["probe.user.uid"]):
                errors.append("probe.user.json did not run as the unprivileged user")
            if n == "root" and doc["uid"] != 0:
                errors.append("probe.root.json did not run as root")
        except ValueError as e:
            errors.append(f"probe.{n}.json: {e}")
        if n != "user" and meta.get(f"probe.{n}.exit") != "0":
            errors.append(f"probe.{n} exit is {meta.get(f'probe.{n}.exit')}")
        if "warning on stderr" not in read(f"probe.{n}.err"):
            errors.append(f"probe.{n}.err lost the binary's stderr")
    for n in ("1", "2"):
        text = read(f"probe.{n}.process.txt")
        if "standin" not in text and "supervizio" not in text:
            errors.append(f"probe.{n}.process.txt does not show the probing process")
        print(text[:1200])
    json.loads(read("inventory.json") or "null")
    if meta.get("probe.text.exit") != "0" or "for a person to read" not in read("probe.txt"):
        errors.append("probe.txt does not hold the text form")

    # The shape of the families with log lines, and nothing they hold.
    shape = read("forensic.txt")
    print(shape)
    for want in ("logs.document.logs.data.state: present", "logs.document.logs.data.value.rows: 20000", "firewall.document.firewall.data.ruleset_digest: null",
                 "firewall.document.firewall.data.rules.state: unavailable", "firewall.document.firewall.data.rules.reason: tool_missing"):
        if want not in shape.splitlines():
            errors.append(f"forensic.txt has no {want!r}")
    if not re.search(r"^logs\.document\.bytes: [1-9][0-9]{6}$", shape, re.M):
        errors.append("forensic.txt does not give the size of the document")
    for family in ("logs", "firewall"):
        if meta.get(f"forensic.{family}.exit") != "0":
            errors.append(f"forensic.{family} exit is {meta.get(f'forensic.{family}.exit')}")

    daemon = read("daemon.txt")
    print(re.sub(r"(0123456789){9,}", "(digits)", daemon)[:6000])
    if not re.search(r"stand-in: no probe (0123456789){45000} end of body", daemon):
        errors.append("daemon.txt does not hold the whole body of /probe")
    for want in (r"HTTP/1\.[01] 200", r'"status":"ok"', r"HTTP/1\.[01] 500", r"stand-in: no probe", r"HTTP/1\.[01] 404", r"stopped: ", r"service processes left: none"):
        if not re.search(want, daemon):
            errors.append(f"daemon.txt has no {want!r}")
    if meta.get("system") != "Windows" and "stopped: yes" not in daemon:
        errors.append("the daemon did not stop on SIGTERM")
    if "[redacted]" not in daemon:
        errors.append("the token's shape the stand-in prints was not redacted")
    for name in os.listdir(directory):
        if re.search(r"gh[a-z]_[A-Za-z0-9_.-]{16,}", read(name)):
            errors.append(f"{name} holds the shape of a token")
        if re.search(r"never.to.be.seen", read(name)):
            errors.append(f"{name} holds the content of a family whose content is never kept")

    size = sum(os.path.getsize(os.path.join(directory, f)) for f in os.listdir(directory))
    print(f"{len(os.listdir(directory))} files, {size} bytes, {meta.get('seconds')} s")
    if "binary.mode" not in meta:
        errors.append("meta.txt does not give the mode of the binary")
    if meta.get("system") == "Windows" and meta.get("probe.user.admin") != "no":
        errors.append("probe.user ran as an administrator")
    if "recorder.error" in meta:
        errors.append(f"a step of the recorder failed: {meta['recorder.error']}")
    waiting = re.findall(r"^\d+ \(timeout\) [^Z]", read("truth.after.txt"), re.M)
    if len(waiting) > 2:
        errors.append(f"{len(waiting)} watchers of BusyBox's timeout are left: the probe counts them")
    # Far under the limits of record.sh: the stand-in is quick.
    limit = 210 if meta.get("slow") == "1" else 90
    if int(meta.get("seconds", 999)) > limit:
        errors.append(f"the recording took {meta.get('seconds')} s, over {limit}")
    for e in errors:
        print(f"::error::{leg}: {e}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
