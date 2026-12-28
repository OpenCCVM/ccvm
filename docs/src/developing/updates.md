<!-- SPDX-License-Identifier: MIT
  -- Copyright (C) 2026 Jaxxen
  -->

# Automatic updates

ccvm updates its own `flake.lock`, and a person steps in only for a change the updater can't make.
claude-code still comes from llm-agents.nix: the updater only chooses which of its revisions to
lock. The [update workflow](https://github.com/openccvm/ccvm/blob/main/.github/workflows/update.yml)
runs every hour, though GitHub can start it hours late, and looks for something to update:

- **`latest`** is always `main` with the newest change to claude-code on llm-agents.nix's `main`,
  as soon as it passes the checks. Use `github:openccvm/ccvm/latest` for a claude-code release the
  day it's packaged.
- **`llm-agents`** brings the same change to `main` once GitHub merged it on llm-agents.nix's `main`
  at least 72 hours ago, and skips one that llm-agents.nix replaced within 6 hours. The wait leaves
  time for others to find what upstream's checks miss. claude-code comes out about once a day, and
  a sixth of its releases are replaced within 12 hours, but only a few within 6, which is what a
  release that needed fixing at once looks like.
  Only changes to `packages/claude-code` count, so llm-agents.nix's many updates to other tools
  don't each become a commit here.
- **`nixpkgs`** moves `main`'s nixpkgs to the newest revision of the branch `flake.nix` names once
  the locked one is a week old, together with treefmt-nix.

`update.sh` reads the history of claude-code from a blobless clone of llm-agents.nix, where the
merges on its `main` tell when each change landed. No branch is ever rewritten, so the commit in a
`flake.lock` stays available.

Every update goes the same way, and every job runs the scripts of the commit on `main` that started
the run:

1. `look` picks a target, without Nix, so it can run often: `latest` if it lacks the newest change
   or anything else `main` has, then `llm-agents`, then `nixpkgs`, then a target whose pull request
   may still be open. It stops if an earlier run is still working, and skips a target that already
   failed twice in the last day on the same `main`. It finds earlier tries by the `update` job's
   name, so keep the two in step. Running the workflow by hand with a target skips the limit.
2. `update` runs `update.sh` and hands over the new `flake.lock`. It reads what others publish, so it
   can't write anything, and nothing it says decides what the jobs after it run.
3. `propose` runs `.github/guard.sh`. For `nixpkgs`, it lets through nothing but newer revisions of
   nixpkgs and treefmt-nix, each on its branch. For `latest` and `llm-agents`, it lets through a
   newer revision of llm-agents.nix that still follows ccvm's nixpkgs and that GitHub merged and
   signed on its `main`, 72 hours ago or more for `main`, with llm-agents.nix's own inputs locked
   exactly as that revision locks them, and nothing else changed. Then it puts the file in a commit
   with no author, which makes it `github-actions[bot]`'s and has GitHub sign it, and opens or
   updates a pull request. A commit for `latest` builds on both `main` and `latest`, so `latest`
   keeps every commit it ever had. With nothing to update, it closes a pull request that's no
   longer needed, and gives `latest` the same files as `main` without testing them again.
4. `check` runs `check.yml` on that commit: formatting, lints and `nix flake check` on x86_64 and
   aarch64 Linux, gitleaks, the full-boot test (`tests/boot.sh`) under KVM, a plain
   `nix run . -- --version` of the real package, and `tests/update.sh`.
5. `land` checks the commit once more — a single commit on what's there, changing only
   `flake.lock`, made by `github-actions[bot]` and signed by GitHub — runs the guard again, and
   fast-forwards the branch to it. Never replace that with a merge or a squash: they'd make a commit
   nothing tested, with other authorship. If `main` moved during the checks, the next run starts
   over.

A failed check leaves the pull request open and the run red. The second try is enough when the
failure was the network's.

`tests/workflow.py`, part of `nix flake check`, runs `look`, `propose` and `land` against a stand-in
for GitHub and llm-agents.nix: what each target is due, the pull requests and their landing, and
the attacks the guard turns down. `tests/update.sh` runs `update.sh` and the guard against the real
GitHub.

The repository needs "Allow GitHub Actions to create and approve pull requests" under Settings,
Actions, General, and `main` and `latest` have to accept the fast-forward from `GITHUB_TOKEN`: no
rule that requires a pull request or a status check other than `check`, which `land` sets itself.

Moving nixpkgs to another release, such as from `nixos-26.11` to `nixos-27.05`, is a person's change
to `flake.nix`: the updater only follows the branch it names.
