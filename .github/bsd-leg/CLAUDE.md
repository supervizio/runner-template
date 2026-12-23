<!-- updated: 2026-12-23T00:00:00Z -->
# .github/bsd-leg/

How `e2e.yml`'s seven BSD jobs (FreeBSD, NetBSD, OpenBSD; amd64 and arm64) run
agent's `validate-probe.sh` without installing anything in the guest.

| File | Runs | Does |
|---|---|---|
| `in-guest.sh` | in the guest | checks that the guest is the release the leg names, writes `<binary> --probe` and `uname -s` to `.bsd-capture/` |
| `service-cycle.sh` | in the guest, before the uninstall | runs the kit's `e2e/service-cycle.sh` (the service started, queried and stopped through the system's init); its failure fails the leg, a kit without it gets a notice |
| `on-runner.sh` | on the runner, next step | runs the unmodified `validate-probe.sh` on that capture |
| `selftest/` | `bsd-leg-selftest.yml` | a stand-in binary and validator, no product file |

## Why the runner judges

`validate-probe.sh` parses with jq, which no BSD has in its base system. The
legs used to install it from the OS's package mirror, and OpenBSD's mirrors drop
a release's packages about a year after it ships. On 2026-12-23
`cdn.openbsd.org/pub/OpenBSD/{7.3,7.4,7.5,7.6}/packages/` was a 404 and eight
legs died before installing the agent. Those releases are tested on purpose: a
static OpenBSD binary may stop working from one release to the next.

The assertions are the same ones. The validator reads two things from its
machine, the output of `--probe` and `uname -s`; `on-runner.sh` replays both from
the capture and refuses any other call. Installing, starting, supervising and
uninstalling still happen in the guest.

## Rules

- Nothing here or in a BSD leg's `prepare:` installs a package.
- The capture comes back through `copyback: true`; with `false` the runner step
  fails on a missing capture.
- `SVZ_EMULATED_CPU` belongs on the runner step: the validator reads it.
- `in-guest.sh` is POSIX sh and base system only.
