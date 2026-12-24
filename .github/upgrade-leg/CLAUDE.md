<!-- updated: 2026-12-25T00:00:00Z -->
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

| Verdict | When | Leg |
|---|---|---|
| passed | exit 0 **and** the script's own last line, no `[FAIL]` or `[UNTESTED]` | green, a notice |
| FAILED | exit 1 with a `[FAIL]` line | red |
| NOT TESTED: | exit 77; the package refused, missing or different; a kit without the script | red |
| THE STEP BROKE | anything else: exit 2, the time limit, no result, exit 0 or 1 without its line | red |
| NOT TESTED, | the agent run has no package of the candidate for this leg (FreeBSD, NetBSD); a download of it that breaks fails the leg before | green, a warning |
| (one line, no annotation) | release mode, which has no credential; a machine the published version has no package for | green |

`UPGRADE_ENFORCED`, at the top of `e2e.yml`, is the one switch. It is `'true'`;
only `'false'` turns the red rows into warnings. The last two rows are green
whatever it says: they say nothing against the candidate, and a pull request of
the agent that builds no package must not fail here. The self-test holds both.

**Exit 77 is red.** The script gives it when it is not root, finds no init it
knows, or when the published version does not install, does not run or cannot be
stopped. None of these is normal in a leg: each one has passed on its machine,
so a 77 says that the machine or the published package changed, and that the
upgrade is no longer tested. A warning would hide that for ever. A download that
fails twice is red for the same reason; running the leg again settles it.

One thing fails a leg even with the switch off: a machine that still holds
something of the agent afterwards. Everything the leg checks next is about a
first installation, and would be checked on something else.

## Rules

- The published package is not public. The token is the one the leg already
  minted; if it cannot read the package, the verdict is NOT TESTED, and nobody
  widens its rights. The package is never an artifact, a cache entry or a log
  line; it is deleted in the machine before the leg goes on, and on the runner
  by `report.sh`.
- A mismatch says that the file differs, and prints no hash.
- The version is written once, `UPGRADE_FROM` in `e2e.yml`. Nothing moves it: the
  legs go on upgrading from it after a newer version is published, until
  somebody changes it, every `SHA256` beside an `ASSET`, and the legs that say
  the published version has no package for them.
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
