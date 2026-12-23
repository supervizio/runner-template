<!-- updated: 2026-12-23T00:00:00Z -->
# .github/probe-evidence/

What `e2e.yml`'s merge-lane legs leave behind so that the metrics the agent
publishes can be compared, later and elsewhere, with what the system says of
itself. This directory records; it judges nothing.

| File | Runs | Does |
|---|---|---|
| `record.sh` | on the system: every guest, macOS, inside a container | the recorder, POSIX sh, one table of commands per system |
| `record.ps1` | Windows runners (PowerShell 7) | the same |
| `in-container.sh` | runner | `record.sh` in a leg's running container |
| `in-image.sh` | runner | `record.sh` in a container of a Docker leg's image; a `scratch` image is lent the runner's static busybox |
| `collect.sh` | runner | picks the files by name, refuses a token's shape, warns when `probe.1.json` is missing |
| `../actions/probe-evidence` | runner, last step of a leg | brings the files back from a vmactions guest, `collect.sh`, one-day upload |
| `selftest/` | `probe-evidence-selftest.yml` | stand-in binary, `check.py`, `gaps.txt`; no product file |

## The artifact, `probe-doc-<leg>`

| File | Holds |
|---|---|
| `meta.txt` | leg, `uname -a`, UTC date, user, binary version, mode of the installed binary, start, end and exit code of each probe, how `probe.user` changed user, what was not run and why, seconds taken |
| `truth.before.txt`, `probe.1.json`, `truth.after.txt` | the system, the agent, the system, back to back: a counter the probe reports lies between the two |
| `probe.2.json` | the probe again, 10 s or more later, for rates and counters that must grow |
| `probe.N.err` | its stderr |
| `probe.N.process.txt` | the probing process as the system sees it, once a second: the one process a one-shot probe details |
| `probe.user.json` | the probe as `nobody` (Windows: Local Service, through a one-off scheduled task), where the leg is root; from a copy, since the packages install the binary for root and its group |
| `inventory.json` | `--inventory all` |
| `daemon.txt` | the agent as a daemon with one `sleep` service: `/health`, `/probe`, `/metrics` after 10 s, its process, whether it stopped |

In the truth files a section is `### <name> | <exact command>`, the output,
`### exit <code>`. A name starting with `=` in the tables of `record.sh` cannot
change between two readings and is in `truth.before.txt` only. `process.detail.*`
is the child of init with the most CPU time, the same one on both sides. Exit 137 is
a command killed at its limit, 124 one not run because the time was spent.

`/probe` answering 500 and `/metrics` 404 are recorded, not judged. On Windows
a console process with no window refuses `taskkill` without `/F`: "stopped: no"
there says nothing about the agent.

## Rules

- Advisory: `record.sh` exits 0, the steps are `continue-on-error`, and the
  recording runs before the leg's own checks without changing their verdict.
- Off in release mode: the scripts are not even checked out (`if: inputs.mode
  != 'release'`) and every call is guarded by their presence.
- Base system only: no package, no download. A missing command is recorded with
  its exit code.
- Every command has a limit (10 s, 30 s with `PE_SLOW=1` for an emulated guest)
  and so has the whole of them (180 s, 300 s; Windows 330 s), under half of the
  time limit of every leg. NetBSD 10 has neither `timeout`
  nor perl: a watcher in sh does it there.
- The steps run in order of value: one document between two readings, the
  daemon, the second document, the unprivileged one, the inventory. A run of the
  agent only starts when the time left covers what the first one took.
- In the tables, quote a `|` in a shell pattern: the guests' ksh reads it as "or".
- A new command goes through the self-test, and someone reads its output: exit 0
  and a usage message look alike from the outside.

## No secret in a recording

- No command prints an environment. On the BSDs `ps -e` does: they use `ps -ax`.
- The legs' token lives in the environment of single steps (`Report status`,
  the downloads), all finished before the recording starts, and is never handed
  to a guest. Process arguments are recorded; no live process holds it there.
- `redact` still rewrites the shapes of GitHub's tokens, a JWT or base64 JSON
  blob (a runner's `--jitconfig`), a bearer value and the value of any
  `--*token`, `--*secret`, `--*password` option, in everything written. Windows
  process lists leave the arguments out.
- `collect.sh` drops a file that still holds a token's shape. The self-test's
  stand-in prints a fake one, and fails if it comes out.

## Not recorded

- `e2e-linux-exotic`: qemu-user runs the agent for another architecture on the
  x86 host's kernel, so both sides would describe the host, not the target.
- What a virtual machine or a container cannot show: `selftest/gaps.txt`, per
  system, with the reason. The self-test fails on a gap that is not listed, and
  on a listed one that closed.
