# GitHub Actions Workflows

## Purpose

**This repository is supervizio's public E2E runner, and the home of its release
contract.** `supervizio/agent` and `supervizio/libprobe` are private and pay for
every hosted minute; this repository is public and does not. The workflows below
run their end-to-end matrices on free GitHub runners and report a verdict back.

The devcontainer-template plumbing it was created from is still here
(`docker-images.yml`, `release.yml`, `.devcontainer/`, the root `AGENTS.md`). None
of it is what anyone works on.

## How a change reaches main

develop first, then a promotion:
[kodflow/post-commit, flow/README.md](https://github.com/kodflow/post-commit/blob/main/flow/README.md).

| Step | Workflow | What runs |
|---|---|---|
| A pull request to `develop`, when it is marked ready (never on a push) | `quick.yml` | `.github/select` picks the jobs by path: the address check and `check-lanes.py` always, the contract's tests, the lint of the image, and the parts of the self-tests that need no guest. A path the table does not name runs them all |
| A promotion, `promote/<commit>` to `main`, ordered by the owner with `promote.sh` and opened by the kodflow-ci App | `ci.yml` | everything, guests included, plus the image build without publishing. It selects nothing |
| The push to `main` it leaves | `docker-images.yml`, `release-contract-proof.yml`, on their paths | publication and live proof. No test runs again: the tree is the one tested |

- **A caller only ever runs `main`.** A `repository_dispatch` takes the workflows
  of the default branch, and the `private-source` environment admits `main` only.
  So a merge into `develop` changes nothing for agent or libprobe; the promotion
  does, and it is the last check before they meet the change. Promote this
  repository before the product change that needs it.
- **A pin is a commit of `main`.** agent and libprobe pin `release-contract/` by
  commit, and `validate-release.yml` applies main's `policy.json`: move a pin
  after the promotion, never to a commit that is on `develop` alone.
- **The stubs too**: kodflow/post-commit opens its syncs on `develop`, so a moved
  pin of kodflow/runner-template reaches the callers at the next promotion.
- **Guests before a promotion**: `gh workflow run bsd-leg-selftest.yml --ref
  <branch>` (or any self-test, or `ci.yml` for all). A push starts none of them.
- **The sweeps never delete a run a promotion reads**: `check-lanes.py` fails if
  one of them names `quick.yml`, `ci.yml` or `post-commit.yml`. GitHub itself
  deletes every run after 7 days here (`release-contract/README.md` D1).
- **Adding a workflow or a helper**: a line in `.github/select`. Until then its
  path runs everything. `check-lanes.py` refuses a file a job reads and the table
  sends elsewhere, and a job that is not in both lanes.

## What each workflow is for

| File | Trigger | What it does |
|------|---------|--------------|
| `e2e.yml` | `repository_dispatch[run-e2e]`, `workflow_dispatch`, `workflow_call` | **agent's** E2E matrix — Docker, Linux guests, BSD, illumos, Solaris, Windows, macOS. Merge lane: installs the packages the agent run published, runs the legs of the families that run built (the others report `not-built`, see "Only what the agent run built"), and reports `e2e/*` commit statuses back to that SHA. Release mode (`workflow_call` from `validate-release.yml`, `mode: release`): the same jobs, named `leg/<id>`, on a release candidate's assets and test kit — see "e2e.yml in release mode" below. In the merge lane every leg but `e2e-linux-exotic` also records the probe beside the system's own numbers (`probe-doc-<leg>`, advisory): `.github/probe-evidence/CLAUDE.md`. Some legs first upgrade the published version to the candidate, and fail when that does (`UPGRADE_ENFORCED`): `.github/upgrade-leg/CLAUDE.md`. |
| `external-e2e.yml` | `repository_dispatch[run-external-e2e]`, `workflow_dispatch` | **libprobe's** lane. Receives no source: each leg downloads its `e2e-tests-<leg>` bundle (executables and a plan, cross-built by libprobe) from the dispatching run (`source_run_id`) and runs it with `.github/scripts/libprobe-e2e-plan.sh`, which refuses anything else, then on Windows and macOS checks with `libprobe-e2e-guards.sh` what the report did to the machine (a check that could not be made is a warning, never a red leg), and on linux-amd64 and Windows the comparison of the library with the system itself (`libprobe-system-truth.sh`: RAID, LVM, LUKS and ZFS volumes made on files, or the figures of Windows; a difference is red, a bundle without the program `system_truth` is a warning); posts `e2e-public/<run>-<attempt>`, green iff the 6 native legs AND the 3 BSD **amd64** legs pass. BSD arm64 (no KVM, 1-2 h a leg) and the containers are advisory: shown in the table, never in the verdict. The status description outlives the deleted run, so it names the gating legs that did not succeed (failures first, other conclusions under their own word, `+N more` past GitHub's 140 characters); `release-contract/tests/test_external_e2e_report.py` pins it. A BSD amd64 leg whose guest never became ready is retried once on a fresh runner; a leg that reached its tests never is. A stage that outlasts `STAGE_LIMIT_S` (10 min) is reported with where it was, stopped and counted as failed, and the next one runs. A native leg whose MACHINE was lost (job failed, tests step without a conclusion, no log) runs once more too (`native-lost`, `native-retry`); a failed or stopped stage never does. For each gating leg that did not succeed, the report table names the stages that failed and the last one begun, read from the lines the plan runner leaves in the log. The BSD steps are written once (`&bsd-leg`) and aliased by all nine BSD jobs. The OpenBSD guest is 7.9, or 8.0 when the dispatch says `openbsd_release: "8.0"`: a bundle runs only on the release it was linked for. |
| `agent-packages.yml` | `repository_dispatch[build-agent-packages]` | **agent's packaging**, a STUB: it calls `kodflow/runner-template`'s `reusable-agent-packages.yml` at a pinned commit, where the logic lives — the one producer of agent's FreeBSD, NetBSD, OpenBSD (amd64, arm64), macOS (amd64, arm64), Chocolatey, illumos and Solaris (IPS) packages, each built and installed on its own system from binaries agent cross-compiled on its self-hosted runner. The run, its artifacts and the `private-source` environment are this repository's. agent's `public-packages.yml` dispatches it, finds the run by its run-name and downloads the packages. See "agent's packages" below. |
| `libprobe-solarish.yml` | `repository_dispatch[run-libprobe-solarish]` | **libprobe's illumos and Solaris runtime suite**, a STUB calling `kodflow/runner-template`'s `reusable-libprobe-solarish.yml`: from binaries libprobe cross-built on its self-hosted runner, an OmniOS r151054 and a Solaris 11.4 guest run the bundle's plan (`scripts/solarish-leg/libprobe-tests.sh` of kodflow/runner-template); the verdict is the run's conclusion, the stage logs a one-day artifact. libprobe's `solarish-guest.yml` dispatches it, downloads the report and deletes the run. |
| `selftest.yml` | `repository_dispatch[runner-template-selftest]` | A STUB: proves the wiring end to end (the call at the pin, the `private-source` environment, the App key and client id, the App installed on supervizio) without reading anything private. |
| `sweep.yml` | hourly | A STUB: deletes the `repository_dispatch` runs of `agent-packages.yml`, `libprobe-solarish.yml` and `selftest.yml` no caller took back (completed for two hours, alive for three). |
| `cleanup-external-e2e.yml` | `workflow_run` on `e2e.yml` and `external-e2e.yml` | Deletes each dispatched run once it finishes, so no public trace of a private-source run remains. `repository_dispatch` runs only — a `workflow_dispatch` is someone debugging on purpose. |
| `cleanup-product-runs.yml` | every 15 min, `workflow_dispatch` | Deletes every completed run of `e2e.yml`, `external-e2e.yml`, `agent-packages.yml` and `libprobe-solarish.yml` 30 min after it completed, whatever its event, and fails if a delete is refused. The net under the janitor above and the callers' own cleanup; never `validate-release.yml`. See "Product runs" in the root `CLAUDE.md`. |
| `quick.yml`, `ci.yml` | pull request to `develop` marked ready; promotion to `main` | The two lanes, see "How a change reaches main" above. |
| `release-contract.yml` | called by both lanes, `workflow_dispatch` | Tests the release contract's validator on Linux, macOS, Windows and Python 3.9, and re-derives the manifest test vector with coreutils alone. See "The release contract" below. |
| `private-addresses.yml` | called by both lanes, `workflow_dispatch` | Fails if any tracked file holds an RFC 1918 address (`.github/scripts/check-private-addresses.sh`, no allowlist). Prints file:line only. |
| `validate-release.yml` | `repository_dispatch[validate-release]`, `workflow_dispatch` | The **release** lane: validates a candidate's exact bytes, pulled by digest from the private repository's GHCR package. agent's legs are `e2e.yml` called in release mode. See "The release contract" below. |
| `validate-release-doorbell.yml` | `workflow_run` on `validate-release` | Posts a commit status on the validated private commit so the private side wakes and builds the receipt. The lane's only credential (a kodflow-ci App token, in the `private-source` environment). |
| `release-contract-proof.yml` | push to `main` on its own path, `workflow_dispatch` | Measures, on real GitHub objects, the behaviours the release contract relies on, and fails if one of them changes. Never runs on a branch push: its jobs hold `contents: write`. |
| `qemu-vm-selftest.yml` | called by both lanes, `workflow_dispatch` | Exercises `.github/actions/qemu-vm` against the upstream cloud images the Linux legs use, before those legs depend on it. |
| `bsd-leg-selftest.yml` | called by both lanes (guests in `ci.yml` only), `workflow_dispatch` | Boots every BSD guest `e2e.yml` boots and runs `.github/bsd-leg` in it with a stand-in binary, before those legs depend on it; also asserts what `on-runner.sh` must refuse. |
| `libprobe-e2e-plan-selftest.yml` | called by both lanes (guests in `ci.yml` only), `workflow_dispatch` | Runs the plan runner of `external-e2e.yml` with stand-in stages (one that never ends, one that ignores the first signal, one that leaves a child behind, on OpenBSD and NetBSD one that hangs in its second thread) on the six hosted machines and in the three BSD guests. Also `libprobe-e2e-guards.sh`, the two checks of the Windows and macOS legs (no folder named after a variable; root starts no program an ordinary account owns), with the fault made on purpose and without it. |
| `libprobe-system-truth-selftest.yml` | called by both lanes, `workflow_dispatch` | Runs what `external-e2e.yml` asks the system itself, with a stand-in for the program that compares: `libprobe-storage-volumes.sh` on a hosted Linux machine (the volumes are what it says, it refuses a machine that has some, nothing is left, also when it is stopped), `libprobe-windows-facts.ps1` on the two hosted Windows ones. |
| `probe-evidence-selftest.yml` | called by both lanes (guests in `ci.yml` only), `workflow_dispatch` | Runs `.github/probe-evidence` with a stand-in binary on every kind of system `e2e.yml` records (guests, containers, hosted macOS and Windows), and fails on a section that says nothing usable and is not a known gap. |
| `upgrade-leg-selftest.yml` | called by both lanes (guests in `ci.yml` only), `workflow_dispatch` | Runs `.github/upgrade-leg` with stand-ins for the published package and the kit's script: every verdict on the runner, and the part that runs in the machine on each kind of system `e2e.yml` gives it. |
| `openbsd-abi-proof.yml` | push of its own file to a working branch, `workflow_dispatch` | Runs the OpenBSD link shape across releases and link modes, to answer which OpenBSD binary runs where by executing it. |
| `dinit-container-proof.yml` | push of its own file to a working branch, `workflow_dispatch` | Proves dinit coverage needs no VM: a Chimera rootfs makes a container where dinit is really PID 1, a service in `/etc/dinit.d` starts, and apk-tools 3 still installs nfpm's v2 `.apk`. |
| `init-swap-proof.yml` | push of its own file to a working branch, `workflow_dispatch` | Why a systemd-built Debian CLOUD IMAGE cannot be converted to SysVinit. It does **not** mean `debian-sysvinit` needs a VM: see `bench-leg-substrates-proof.yml`. |
| `bench-leg-substrates-proof.yml` | push of its own file to a working branch, `workflow_dispatch` | Proves the artix-dinit and debian-sysvinit legs need no VM: pacman and dinit together in the official Artix dinit image, and real SysVinit as PID 1 in a container. |
| `image-lint.yml` | called by both lanes, `workflow_dispatch` | `.github/scripts/check-image.sh`: hadolint, the COPY sources, the base image's tag, the scripts and the JSON and YAML of `.devcontainer/images/`, without a build. |
| `docker-images.yml`, `release.yml`, `post-commit.yml` | various | Inherited from the template. `post-commit.yml` is the required merge gate and stays on `ubuntu-latest` — see below. |

## Where the work runs

**Every job here runs on a GitHub-hosted runner.** None reaches the labs bench
(Proxmox guests 200-215) or the CI host's self-hosted `supervizio-runner`; check
it with `grep -n 'runs-on' .github/workflows/*.yml`. This repository is public,
so pointing a job at a self-hosted runner would let a fork's pull request run
code there.

The Linux jobs run on `ubuntu-26.04` and `ubuntu-26.04-arm`, and so do the Linux
legs `policy.json` names. Two exceptions, each with its reason where it is set:
`post-commit.yml` stays on `ubuntu-latest` (the fleet stub), and `e2e.yml`'s
`386-glibc` leg on `ubuntu-24.04` until 26.04's Docker lets an i386 glibc
container open a socket (actions/runner-images#14790). actionlint does not know
the 26.04 labels yet; `.github/actionlint.yaml` lists them.

- **Real kernels, real PID 1**, under QEMU+KVM on the hosted runner:
  `vmactions/*-vm` for the Alpine (openrc, runit, s6), Debian-systemd and BSD
  legs; `./.github/actions/qemu-vm` for Rocky, openSUSE and Arch.
  Rocky is on qemu-vm because vmactions strips AVX-512 from `-cpu host` on the
  AMD hosts that have it (EPYC 9V74), and Rocky 10 then never boots: its
  fallback, `qemu64`, lacks the x86-64-v3 that Rocky 10 requires. qemu-vm passes
  `-cpu host` through untouched.
  The Debian-systemd guest (and its arm64 container twin) also installs
  Debian's `pacman-package-manager` before the package: install.sh must still
  take the `.deb`, and agent's `validate-detection.sh` must see apt as the one
  primary and pacman available (`pkg_available` in agent's
  `e2e/expected-matrix.json`, column `debian-vm-amd64` / `debian-container-arm64`).
- **Containers** for `debian-sysvinit` and `artix-dinit`, measured in
  `bench-leg-substrates-proof.yml`. `debian:trixie` ships no init at all, so
  sysvinit is INSTALLED into it rather than converted from systemd, and none of
  the blockers `init-swap-proof.yml` recorded for a cloud image applies (PID 1
  comm=init, runlevel N 2, cron reparented to PID 1, no `--privileged`). The
  official `artixlinux/artixlinux:base-dinit` image carries pacman AND dinit,
  so the package-manager and init dimensions are proven together, seam
  included. `void-xbps` (amd64 and arm64) is a container of Void's own
  `void-glibc-full` image, pinned by index digest, booted with `runit-init` as
  PID 1 -- Void's real stages 1 and 2, runsvdir on
  `/run/runit/runsvdir/current` -- and installs agent's `.xbps` through
  install.sh; no VM image exists for Void (no cloud image, no vmactions
  action). Honest delta: a container covers install, start and supervision,
  not boot ordering or clean shutdown.
- **Channels, not packages: `gentoo-portage` and `nixos-nix`** (amd64 and
  arm64, one matrix job each). agent ships to Gentoo and NixOS through a
  manifest -- an overlay's ebuild, a flake's package and NixOS module -- that
  names the static `supervizio-linux-{amd64,arm64}-musl` by hash. Each leg
  renders that channel with agent's `setup/packaging/render-channels.py`, from
  the agent tree (or the release's kit) and both binaries under test, which is
  what agent's `deploy-repo.yml` publishes for a validated release. The binary
  under test is put where the package manager would fetch it to (Portage's
  DISTDIR; the Nix store, under the flake's own name and hash, the leg
  asserting that path IS the package's source), the containers run with
  `--network none`, and each leg compares the installed file's sha256 with
  the binary under test. Gentoo: `gentoo/stage3` and `gentoo/portage` of one
  day, pinned by digest, `openrc-init` as PID 1, `emerge` from the overlay
  configured as its README says, `rc-update`/`rc-service` as the ebuild's elog
  says, `emerge --unmerge`. NixOS 26.05: `.github/nixos-leg/flake.nix`, built
  on the runner by Nix installed from its sha256-pinned installer (never
  cachix/install-nix-action, which writes the job's token into a
  world-readable nix.conf), booted from an empty image with the host's store
  read-only, unprivileged like every other container leg (the stock services
  that would need `--cap-add SYS_ADMIN` and AppArmor off -- nscd, dbus-broker,
  oomd, the wrappers, the special-filesystem remounts -- are switched off in
  that flake, each with its measured reason); installing is switching to the
  specialisation that enables `services.supervizio`, removing is switching
  back. Both run validate-probe, `validate-detection.sh
  {gentoo,nixos}-container-<arch>` and the scenario battery. Status contexts:
  `e2e/vm/{gentoo-portage,nixos-nix}` (amd64), `e2e/linux-arm64/...` (arm64).
- **BSD legs** run under QEMU through `vmactions/*-vm`, pinned to a release; arm64
  guests are emulated (TCG) and slow. They install nothing from a package
  mirror: the guest records `--probe`, and `validate-probe.sh` judges it on the
  runner, which has jq (`.github/bsd-leg/CLAUDE.md`). OpenBSD deletes the
  packages of a release about a year after it ships, and four of the releases
  tested here are past that.
- **illumos and Solaris: `e2e-illumos-amd64`, `e2e-solaris-amd64`** (release
  legs `illumos/amd64`, `solaris/amd64`). A stock OmniOS r151054 and a stock
  Oracle Solaris 11.4 guest (`vmactions/omnios-vm`, `vmactions/solaris-vm`, no
  compiler), jq from each OS's own repository. The binary is agent's cgo
  cross build (its `build-solarish-cross`) and the `.p5p` the archive
  `agent-packages.yml` built from it (CI artifacts
  `supervizio-{illumos,solaris}-amd64[-pkg]`, release assets
  `supervizio-{illumos,solaris}-amd64[.p5p]`). `.github/solarish-leg/in-guest.sh`
  installs the raw binary through install.sh (which grafts the SMF manifest),
  then the archive through install.sh (pkg(5), whose actuator registers the
  same service): online under SMF after each, nothing left after each
  uninstall. validate-probe, `validate-detection.sh
  {omnios,solaris}-amd64`, an SMF cycle (disable, enable, SIGKILL then
  restarted) and the scenario battery run on the first. The merge lane reads
  agent's `packaging-inputs-e2e` artifact like every other leg, never agent's
  sources. Status contexts
  `e2e/illumos/omnios-amd64`, `e2e/solaris/amd64`.

  **When they run.** agent builds these two kernels on every release, but for
  a pull request only when it touches the paths agent lists in its
  `.github/solarish-paths.txt` -- the
  rule "Only what the agent run built" below applies to them as to every
  family.

## Only what the agent run built (merge lane)

agent's `ci.yml` runs only the jobs a pull request can affect, so a run may
carry the artifacts of some families only (linux, windows, darwin, freebsd,
netbsd, openbsd, illumos, solaris). Its dispatch says which: `built` in the
`client_payload` (a `workflow_dispatch` takes it as the `built` input).
`resolve` hands the word and the run's artifact list to
`.github/scripts/e2e_families.py`, which outputs one `<family>=true|false` each:

- with a word, a family is `true` iff the word names it. A declared family with
  no artifact still runs (its legs fail at their download: a broken producer);
  an undeclared one with artifacts does not. A word naming an unknown family,
  or none, fails `resolve`.
- without a word, a family is `true` iff the run carries a
  `supervizio-<family>-*` artifact; a run with none at all fails `resolve`.
- no word and no token to list with: every output is empty, and every leg runs.
- `linux=true` still requires `supervizio-linux-amd64` (the docker legs' floor).

Every leg's `if:` has `inputs.mode == 'release' || needs.resolve.outputs.<its
family> != 'false'`, so the legs of a family not built are skipped and post no
status, and `report` runs each leg through `not_built RESULT FAMILY`: a leg
`skipped` with its family `false` is `not-built`, which passes, and the
aggregate description names them. Every other skip is still a failure.
Release mode never consults any of this: the decision step does not run there,
every family output is empty, every leg runs, and `validate-release.yml` judges
them as required legs. `FamilyLegsNotBuilt`, `SolarishLegsInReleaseMode` and
`E2eFamilies` in `release-contract/tests/test_release_contract.py` pin it all
(`release-contract.yml` runs them when `e2e.yml` or `.github/scripts/` change).

## The stubs: logic in kodflow/runner-template

`agent-packages.yml`, `libprobe-solarish.yml`, `selftest.yml` and `sweep.yml`
are **stubs**: a few lines that call a reusable workflow of
[kodflow/runner-template](https://github.com/kodflow/runner-template) at a full
commit SHA (and pass the same SHA as `ref`). The logic, its guard-rails and
their tests live there, in one copy for every owner; the run, its log, its
artifacts, the `private-source` environment and the App key it reads are this
repository's. The stubs are owned by
[kodflow/post-commit](https://github.com/kodflow/post-commit)
(`stub/runner-template/supervizio/`), whose nightly `enforce` reverts a local
edit and moves the pin: change them there, not here. `PackagingLanesAreStubs`
in `release-contract/tests/test_release_contract.py` pins what the private
callers depend on (event type, run-name) and that no stub reads a secret.

## What the merge lane reads of agent: `packaging-inputs-e2e`, never a checkout

No job here checks `supervizio/agent` out. Every merge-lane leg of `e2e.yml`
downloads, with its read-only App token (`actions: read`), the
`packaging-inputs-e2e` artifact of the agent run that dispatched it -- one
`packaging-inputs.tar`, the files agent lists file by file for that group (its
`.github/packaging-inputs.txt`), modes kept -- and unpacks it where the
checkout used to be (`.`, or `agent/` for the Windows, Rocky, openSUSE and
Arch legs), then deletes the tar before anything is synced into a guest.
agent builds it at the commit it tested and refuses one carrying internal
notes or naming its private infrastructure. Release mode is unchanged: the
release's `e2e-kit.tar.gz`, through `.github/actions/release-candidate`.

## agent's packages and libprobe's illumos/Solaris suite

Both are stubs (above). What they build, what they read from agent and
libprobe, their guard-rails and why nothing stays public are documented where
the logic is: the headers of `reusable-agent-packages.yml` and
`reusable-libprobe-solarish.yml` in kodflow/runner-template, whose
`tests/test_supervizio_lanes.py` pins them. What agent and libprobe depend on
here is unchanged: the event types (`build-agent-packages`,
`run-libprobe-solarish`), the run-names (`agent-packages <request id>`,
`libprobe-solarish <request id>`) and the artifact names agent's release job
reads. `sweep.yml` deletes a run its caller never took back; neither is in
`cleanup-external-e2e.yml`, which deletes on completion, before the caller
could download anything.

## The kodflow-ci App: the only credential on private repositories

No personal token is used here. Every job that reads `supervizio/agent` or
`supervizio/libprobe`, or posts a commit status on them, runs in the
**`private-source` environment** (deployment branches: `main` only), where the
App's client ID (`vars.CI_APP_CLIENT_ID`) and key (`secrets.CI_APP_PRIVATE_KEY`) are stored,
and nowhere else. Its first step mints an installation token with
`actions/create-github-app-token` (pinned by SHA), scoped to the one repository
and the permissions that job uses, revoked by the action's post step:

| Workflow | Repository | Permissions |
|----------|------------|-------------|
| `e2e.yml` (merge lane only) | agent | contents: read, actions: read, statuses: write |
| `external-e2e.yml` | libprobe | actions: read, statuses: write (the `report` job: statuses: write) |
| `agent-packages.yml` (logic in kodflow/runner-template) | agent | contents: read, actions: read |
| `validate-release-doorbell.yml` | agent, libprobe | statuses: write |

Consequence: a branch run of these jobs stops at the environment (main only),
so the merge lane can no longer be proven by a branch `workflow_dispatch`; it is
proven on `main`, or by `validate-release` in release mode, which needs no
credential. `AppKeyStaysInTheEnvironment` in
`release-contract/tests/test_release_contract.py` fails if any job reads the key
outside that environment, if a personal-token secret comes back, or if a token
step drops its repository or permission scope.

## Upstream images: pinned hash or signature

A VM leg boots an upstream cloud image and gives it a root shell, so the image
is always verified. Alpine, Debian and Fedora publish each build under its
own name and keep it: those are pinned by sha256/sha512. openSUSE rebuilds in
place and keeps only the newest build, Rocky moves each build out of `pub/`
at the next point release, and Arch deletes a build after about three months, so
any pin goes stale (openSUSE's did on 2026-09-24:
`e2e/vm/opensuse-zypper` went red on every agent PR, the agent not involved).
Those three legs resolve the current build with
`.github/actions/qemu-vm/resolve-image.sh`, and qemu-vm takes its sha256 from
the checksum file the distribution signs (openSUSE, Rocky) or checks the
signature on the image itself (Arch), after `gpgv` proves the signer is the
key in `.github/keys/` whose fingerprint the workflow pins. See
`.github/keys/CLAUDE.md`.

## The release contract

`release-contract/` is the single source of truth for what a release of agent or
libprobe must prove before it leaves draft: the canonical asset manifest and its
digest, the receipt a release carries (`release-receipt.json`), the
`validate-release` dispatch payload, the required matrix (`policy.json`), and the
checks run right before `--draft=false`. `release-contract/README.md` is the
normative text; `release_contract.py` (stdlib Python) is its only implementation.
agent's and libprobe's release workflows pin that directory by commit SHA and call
the script; they do not re-implement a rule.

- **`release-contract.yml`** proves the validator refuses what it must — an altered
  manifest, a re-pointed tag, a missing, cancelled or timed-out leg, a receipt whose
  verdict does not follow from its results — on every OS family that will run it,
  and that the manifest format is reproducible without it.
- **`release-contract-proof.yml`** proves, on a live draft it creates and deletes,
  what the contract's design stands on, and fails if it stops being true: a draft
  release is readable only with push access (the `contents: read`, no-permission
  and anonymous probes assert a denial; the same probe with push access must see
  the draft, or the denials prove nothing); GitHub's asset `digest` is the sha256
  of the uploaded bytes; the validator passes a consistent draft and refuses it
  after an asset is replaced or the tag is re-pointed; a check run holds 65535
  characters of text; a 268-character run-name is kept whole. It runs on `main`
  when its file or `release-contract/tests/live_proof.py` changes, or by
  `workflow_dispatch`. The policy and receipt it stages come from `live_proof.py`,
  which `release-contract.yml` exercises offline (`test_live_proof.py`): an inline
  copy in the workflow went stale against the contract unnoticed, and the proof
  was red on `main` from 2026-09-25 to this fix.
- **`validate-release.yml`** is the release lane (README D3 and section 4). The
  candidate is an OCI artifact in the private repository's own GHCR package
  (`policy.json` `bridge_package`), named by digest in the dispatch: nothing
  binary is ever stored here. `admit` checks the artifact against the manifest
  without downloading it; each `leg/<id>` pulls by digest with `packages: read`,
  re-hashes, then runs its scenario with no token in its env; `verdict` says what
  the legs imply. No secret is referenced. Its runs are the evidence a promotion
  reads, so `cleanup-external-e2e.yml` must not delete them. Every agent leg is
  `scenario: "e2e"`: the `e2e` job calls `e2e.yml` in release mode. Every libprobe leg runs the `abi`
  scenario: `scenario --stage prepare`, then the harness
  (`release-contract/harness/libprobe/run.sh`) on the runner, in a `vmactions`
  guest or in a container per `matrix.leg.host`, then `scenario --stage check`
  (README section 5). The guests are FreeBSD, OpenBSD, NetBSD, OmniOS r151054
  (`-build` image, for the illumos archive) and Oracle Solaris 11.4 (`-gcc`
  image); each registers the custom shell `guestvm`, so one step runs the
  harness in whichever booted. A guest host in `HARNESS_HOSTS` that no step
  boots fails `test_release_contract.py`.
- **`validate-release-doorbell.yml`** posts `release-validation/<tag>/g<N>` on the
  private commit when a `repository_dispatch` run on `main` completes, with a
  kodflow-ci App token (statuses: write on agent and libprobe) minted in the
  `private-source` environment. It is the lane's only credential, kept out of
  the workflow that runs candidate bytes. The private side never believes it: it
  rebuilds the receipt from the run.
- To try the lane by hand: `workflow_dispatch` with the whole dispatch body and
  `policy: tests/proof-policy.json` (for agent, three integrity-only legs; for
  libprobe, the production legs with their `abi` scenario; both on the bridge
  probe package), or `tests/e2e-proof-policy.json` (every production agent leg,
  on a test candidate agent's `release.yml` pushed to the bridge probe package
  with `candidate_tag: v0.0.0-test.N`). Such a run can never become a receipt: `evidence` accepts only a
  `repository_dispatch` run on `main`. A workflow that is not on `main` yet can be
  dispatched only once registered: push it once on a branch it triggers on.
- Each `*-release-candidates` package must grant this repository Read, in the
  package's settings (Manage Actions access). That is a UI step, once per package.

When changing the contract: README, `release_contract.py` and the tests move
together; a new or changed receipt field is a new schema version; a new required
leg is a `policy.json` change, and a leg that only exists on an unmerged pull
request is `pending-merge`, never `required`.

## e2e.yml in release mode

`validate-release.yml`'s `e2e` job calls `e2e.yml` with `mode: release`, the
dispatch body, the policy, and **no `secrets:`** — every secret reads empty in
the called workflow, and nothing in release mode needs one:

- Every leg's `environment:` is `inputs.mode != 'release' && 'private-source'
  || ''`: the merge lane runs in the environment that holds the App's key,
  release mode in none (an expression evaluating to `''` runs the job with no
  environment and creates no deployment; measured on 2026-09-30). So a job that
  runs candidate bytes can never read the key, and each leg's App-token step is
  `if: inputs.mode != 'release'`.

- `resolve` outputs an empty `sha`, so every status step (gated on
  `sha != ''`) is skipped; `report` does not run. Nor does its artifact
  pre-check and family decision, so every family output is empty and every
  leg runs whatever the merge lane would have skipped (their `if:` also says
  `inputs.mode == 'release' ||` first).
- Each leg skips `Checkout agent code` and its `actions/download-artifact`
  step(s), and instead checks this repository out to `.release-lane` and runs
  `.github/actions/release-candidate`: `bridge pull` of the leg's assets, the
  manifest file and `e2e-kit.tar.gz` (by digest; a published asset of the
  release, or a support file for older candidates), `manifest verify-files` on
  the assets (and on the kit when it is an asset), the kit extracted where the agent checkout would have been (`.`
  or `agent/`), each asset copied to the directory the download used (`bin/`,
  `pkg/`, `dl/`). Every step after that is the merge lane's.
- The asset is the RELEASE's, under its release name. The normalise steps
  already resolve by extension, so the same code handles both; `e2e-linux-exotic`
  carries a `release_asset` per entry because agent renames arm7 → `arm`, arm6
  → `armhf`. `arm64-packages` is skipped: the release carries its own arm64
  packages, and `e2e-linux-arm64` installs those.
- Job names are `leg/<policy leg id>` (the merge-lane name otherwise), which
  GitHub reports as `e2e / leg/<id>`: that is what `release_contract.py`
  reads. A leg id here and in `policy.json` must match, or the leg reads
  `missing` and the candidate cannot pass.
- `permissions` gained `packages: read` for the pull. It cannot depend on the
  mode; in the merge lane it is unused.

To prove the merge lane is unchanged after touching this: a branch
`workflow_dispatch` no longer can (its legs stop at the main-only
`private-source` environment, see "The kodflow-ci App"); dispatch `e2e.yml` on
`main` after the promotion with an agent CI run whose artifacts have not expired (they
live one day), no `sha`, then delete the run.

## Two things that have cost real time here

**`uses:` takes no expression.** `${{ matrix.os }}` in a `uses:` is rejected,
so a matrix over two different actions needs two steps. Put the shared script
in a file rather than duplicating it inline — it is also the only way
shellcheck can read it. `supervizio/agent`'s `.github/scripts/bsd-package-in-guest.sh`
is the worked example; this repo has no such script yet.

**ssh forwards no environment.** A `run:` block passed to `vmactions/*-vm` or
`./.github/actions/qemu-vm` executes in the GUEST. Anything it reads must be
named in `envs:`, or it is empty there.

## Conventions

- Pin every action by SHA, with the version in a trailing comment.
- Run `actionlint` on anything edited here. `yq` proves the YAML parses; it does
  not prove GitHub will run it — an empty `${{ }}`, even inside a comment,
  starts a run with zero jobs and `yq` is perfectly happy with it.
- Know which shell a step runs: it decides what an expected failure does. With no
  `shell:`, Linux and macOS run `bash -e {0}` and Windows runs `pwsh`; `shell: bash`
  runs `bash --noprofile --norc -eo pipefail {0}` on every OS
  ([workflow syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax)).
  In bash, a step that expects a command to fail must `set +e` or capture it
  (`cmd || rc=$?`), or the first expected failure ends the step. In `pwsh`,
  `$ErrorActionPreference = 'stop'` is prepended and the step exits with the last
  `$LASTEXITCODE`: check `$LASTEXITCODE` right after the command, and end with
  `exit 0` once the failure is the expected one. `release-contract.yml` sets
  `shell: bash` on its Windows job, so one syntax covers all three OS families.
- A `GITHUB_TOKEN` cannot move a ref across commits whose workflow files differ —
  it never holds the `workflows` permission.
- This repository is public. Nothing private goes in it: no private branch names,
  no internal lab addresses or paths, no secrets.
