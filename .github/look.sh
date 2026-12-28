#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Finds something to update, for the jobs after it. It doesn't need Nix, so it can run often

set -euo pipefail

retry() {
  local pause
  for pause in 10 30 60; do
    if "$@"; then
      return
    fi
    sleep "$pause"
  done
  "$@"
}

main=$(retry gh api "repos/$REPO/git/ref/heads/main" --jq .object.sha)
if [ "$main" != "$BASE" ]; then
  echo "main moved after this run was started. The next one looks for updates."
  exit 0
fi

since=$(date -u -d '1 day ago' +%FT%TZ)
runs=$(retry gh api "repos/$REPO/actions/workflows/update.yml/runs?per_page=100&created=%3E%3D$since")
if jq -e "any(.workflow_runs[]; .status != \"completed\" and .id < $GITHUB_RUN_ID)" <<<"$runs" >/dev/null; then
  echo "An earlier run is still working on an update."
  exit 0
fi

# The update jobs of the runs that failed on this commit, whose names say what they tried
failed=$(jq -r --arg main "$main" '
  .workflow_runs[] | select(.status == "completed" and .conclusion != "success" and .head_sha == $main) | .id
' <<<"$runs")
tried=
for run in $failed; do
  jobs=$(retry gh api "repos/$REPO/actions/runs/$run/jobs" --jq '.jobs[].name')
  tried+=$jobs$'\n'
done

# Whether latest locks llm-agents.nix at $1, and otherwise has main's files and lock
latest_has() {
  local lock rest wanted
  lock=$(gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/flake.lock?ref=latest" 2>/dev/null) || return 1
  [ "$(jq -r '.nodes[.nodes.root.inputs["llm-agents"]].locked.rev' <<<"$lock")" = "$1" ] || return 1
  rest=$(./.github/tree.sh latest flake.lock) || return 1
  wanted=$(./.github/tree.sh "$main" flake.lock) || return 1
  [ "$rest" = "$wanted" ] || return 1
  rest=$(jq -S -L .github 'include "lock"; tree | del(.inputs["llm-agents"])' <<<"$lock") || return 1
  wanted=$(jq -S -L .github 'include "lock"; tree | del(.inputs["llm-agents"])' flake.lock)
  [ "$rest" = "$wanted" ]
}

due=$(retry ./update.sh due)
for target in ${WANTED:-latest llm-agents nixpkgs}; do
  version=$(awk -v target="$target" '$1 == target { print $2; exit }' <<<"$due")
  if [ "$target" = latest ]; then
    on_main=$(jq -r '.nodes[.nodes.root.inputs["llm-agents"]].locked.rev' flake.lock)
    version=${version:-$on_main}
    if latest_has "$version"; then
      version=
    fi
  fi
  if [ -z "$version" ]; then
    # A pull request that's still open may have become unnecessary, which the next job finds out
    if [ -z "$WANTED" ] && ! gh api --silent "repos/$REPO/git/ref/heads/$target-update/auto" 2>/dev/null; then
      continue
    fi
    version=newest
  fi
  times=$(grep -cFx "update $target to $version" <<<"$tried" || true)
  if [ -z "$WANTED" ] && [ "$times" -ge 2 ]; then
    echo "::notice::Updating $target to $version failed twice in the last day."
    continue
  fi
  echo "Updating $target to $version."
  printf 'target=%s\nversion=%s\n' "$target" "$version" >>"$GITHUB_OUTPUT"
  exit 0
done
echo "Nothing to update."
