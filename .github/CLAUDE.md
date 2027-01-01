<!-- updated: 2026-02-27T13:00:00Z -->
# GitHub Configuration

## Purpose

GitHub-specific configurations: workflows, templates, and instructions.

## Structure

```
.github/
├── workflows/          # GitHub Actions — see workflows/CLAUDE.md for what each one is for
├── select              # which jobs of quick.yml a path reaches
├── flow-policy.json    # develop, then promotions to main (kodflow/post-commit, flow/README.md)
├── actions/
│   ├── qemu-vm/        # Throwaway QEMU+KVM guest on a hosted runner
│   │   ├── action.yml        # image verified by pinned hash, signed checksum or signed image
│   │   └── resolve-image.sh  # finds the build an upstream publishes now (openSUSE, Rocky, Arch)
│   ├── probe-evidence/ # collects and uploads what ../probe-evidence recorded in a leg
│   └── release-candidate/  # e2e.yml release mode: pull a candidate's files by digest, place them
├── keys/               # PUBLIC OpenPGP keys qemu-vm verifies upstream images with (keys/CLAUDE.md)
├── nixos-leg/flake.nix # the NixOS system e2e.yml's nixos-nix legs boot (supervizio's flake, overridden)
├── scripts/e2e_families.py # e2e.yml resolve (merge lane): which families the agent run built; the rest are not-built
├── scripts/check-lanes.py # the two lanes, the table and the sweeps agree; on every pull request
├── scripts/check_run_retention.py # one-day uploads, no product bytes in the Actions cache (root CLAUDE.md, "Product runs")
├── bsd-leg/            # what e2e.yml's BSD legs run in the guest (record the probe) and on the runner (judge it)
├── probe-evidence/     # merge lane: records the probe beside the system's own numbers (probe-evidence/CLAUDE.md)
├── upgrade-leg/        # merge lane: published version to candidate, on a leg's machine (upgrade-leg/CLAUDE.md)
├── solarish-leg/in-guest.sh # what e2e.yml's illumos and Solaris legs run in their guest
├── instructions/       # AI instructions (gitignored)
├── dependabot.yml      # Dependency updates
└── CLAUDE.md           # This file
```

## Workflows

This repository is supervizio's public E2E runner; the devcontainer-template
workflows it was forked from (`docker-images.yml`, `release.yml`) are
inheritance, not the work. `workflows/CLAUDE.md` lists every workflow, where
it runs (GitHub-hosted only) and why.

## Dependency Management

| File | Description |
|------|-------------|
| dependabot.yml | Automated dependency update configuration |

## Conventions

- Workflows use reusable actions where possible
- No repository-level secret for private repositories: the kodflow-ci App's key lives in the `private-source` environment (see workflows/CLAUDE.md)
- Pull requests go to `develop`; `main` takes promotions only (workflows/CLAUDE.md, "How a change reaches main")
