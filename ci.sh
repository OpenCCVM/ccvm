#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Local CI — runs the SAME checks as .github/workflows/check.yml, every job's steps, by pulling
# each step's `run:` script straight from that workflow, so the command list lives in exactly one
# place. Run before every commit. Like the boot test on GitHub, it needs KVM. It leaves out only the
# `check` job, which just collects the other jobs' results, and the workflow's GH_TOKEN, so the
# update test asks GitHub's API without one unless you export it. Each step runs on its own, with
# nothing on its stdin, as on GitHub, and a failed one doesn't stop the others.
#
# Safety: these `run:` scripts, and the scripts and formatter they call, execute as your user with
# NO sandbox. If anything that decides them differs from origin/main (an unreviewed/unexpected
# change), the difference is shown and confirmation is required first — a silent edit can't run
# behind your back. (A compromised origin/main is out of scope: it auto-deploys the docs site to
# GitHub Pages anyway.)
#
# `--inputs-from .` resolves every `nixpkgs#tool` against this flake's locked
# nixpkgs, so the tools are hash-pinned to flake.lock (no unpinned registry fetch).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

workflow=.github/workflows/check.yml
decides=(.github flake.nix flake.lock treefmt.nix update.sh tests)

# Gate: if what decides the commands deviates from the trusted remote, show it and confirm.
ref=origin/main
if git rev-parse --verify --quiet "$ref" >/dev/null &&
  ! git diff --quiet "$ref" -- "${decides[@]}"; then
  echo "⚠  These differ from $ref, and they decide what runs as $(whoami):"
  echo "----------------------------------------"
  git --no-pager diff "$ref" -- "${decides[@]}"
  echo "----------------------------------------"
  [ -t 0 ] || {
    echo "refusing to auto-run changed checks non-interactively."
    exit 1
  }
  read -rp "Proceed? [y/N] " reply
  [ "$reply" = y ] || [ "$reply" = Y ] || {
    echo "aborted."
    exit 1
  }
fi

names=()
runs=()
steps=$(nix run --inputs-from . nixpkgs#yq -- -r '
  .jobs | to_entries[] | select(.key != "check") | .value.steps[] | select(.run)
  | "names+=(\(.name | @sh)); runs+=(\(.run | @sh))"' "$workflow")
eval "$steps"
[ "${#runs[@]}" -gt 0 ] || {
  echo "found no steps to run in $workflow." >&2
  exit 1
}

duration() {
  if [ "$1" -ge 60 ]; then
    printf '%dm %02ds' $(($1 / 60)) $(($1 % 60))
  else
    printf '%ds' "$1"
  fi
}

results=()
width=0
for name in "${names[@]}"; do
  [ "${#name}" -gt "$width" ] && width=${#name}
done
failed=0
for i in "${!runs[@]}"; do
  echo
  echo "» ${names[i]}"
  start=$SECONDS
  if bash -euo pipefail -c "${runs[i]}" </dev/null; then
    mark=✓
  else
    mark=✗
    failed=$((failed + 1))
  fi
  took=$(duration $((SECONDS - start)))
  result=$(printf '%s %-*s  %s' "$mark" "$width" "${names[i]}" "$took")
  results+=("$result")
done

echo
printf '%s\n' "${results[@]}"
echo
if [ "$failed" -eq 0 ]; then
  echo "✓ local CI passed"
else
  echo "✗ local CI failed: $failed of ${#runs[@]} steps"
fi
[ "$failed" -eq 0 ]
