<!-- updated: 2026-12-24T00:00:00Z -->
# .github/upgrade-leg/

How legs of `e2e.yml` upgrade the published version of the agent to the
candidate on a real machine. What must survive an upgrade is not written here:
it is the kit's `e2e/upgrade-cycle.sh`, and this directory only runs it.

| File | Runs | Does |
|---|---|---|
| `prepare.sh` | on the runner; the only step with the token | downloads the published package, checks its SHA-256, assembles `.upgrade-leg/stage/` |
| `in-machine.sh` | in the machine, as root, before the leg installs anything | runs the script under a time limit, records its exit code and output, empties the machine and checks that it is empty |
| `report.sh` | on the runner, whether the leg passed or not | one verdict: job summary and annotation |
| `selftest/` | `upgrade-leg-selftest.yml` | stand-ins for `gh`, the package and the kit's script; no product file |

## Verdicts

| Verdict | When | Annotation |
|---|---|---|
| passed | exit 0 **and** the script's own last line, no `[FAIL]` or `[UNTESTED]` | notice |
| FAILED | exit 1 with a `[FAIL]` line | warning |
| NOT TESTED | exit 77; the package refused, missing or different; a kit without the script | warning |
| THE STEP BROKE | anything else: exit 2, the time limit, no result, exit 0 or 1 without its line | warning |
| NOT TESTED, a warning that `UPGRADE_ENFORCED` never turns into an error | the agent run has no package of the candidate for this leg (FreeBSD, NetBSD) | warning |
| (one line, no annotation) | release mode, which has no credential; a machine the published version has no package for | none |

`UPGRADE_ENFORCED`, at the top of `e2e.yml`, is the one switch: only `'false'`
warns, any other value turns those warnings into errors that fail the leg.

One thing fails a leg even while it only warns: a machine that still holds
something of the agent afterwards. Everything the leg checks next is about a
first installation, and would be checked on something else.

## Rules

- The published package is not public. The token is the one the leg already
  minted; if it cannot read the package, the verdict is NOT TESTED, and nobody
  widens its rights. The package is never an artifact, a cache entry or a log
  line; it is deleted in the machine before the leg goes on, and on the runner
  by `report.sh`.
- A mismatch says that the file differs, and prints no hash.
- `UPGRADE_FROM` and every `SHA256` beside an `ASSET` in `e2e.yml` move together.
- `in-machine.sh` writes the script's output to a file, never to a pipe: a
  service started in there may hold a pipe open for ever. No `timeout(1)`:
  NetBSD 10 has none.
- It is POSIX sh and base system only.

## Which legs

Debian (systemd, SysVinit), Rocky, openSUSE, Alpine OpenRC, Arch, Void;
OpenBSD amd64, every release; OpenBSD arm64, emulated, the first and the last;
FreeBSD and NetBSD amd64.

- FreeBSD and NetBSD amd64 install the raw binary for their own checks and
  take the candidate's package for this step alone. An agent run that does not
  make it says NOT TESTED.
- FreeBSD and NetBSD arm64: the published version has no package for them.
