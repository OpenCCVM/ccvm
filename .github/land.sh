#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Moves main or latest to the commit that was tested, if every check passed

set -euo pipefail

state=failure
if [ "$RESULT" = success ]; then
  state=success
fi
gh api --silent "repos/$REPO/statuses/$SHA" -f state="$state" -f context=check -f target_url="$RUN"
if [ "$state" = failure ]; then
  echo "::error::The checks failed, so pull request #$PR stays open."
  exit 1
fi

main=$(gh api "repos/$REPO/git/ref/heads/main" --jq .object.sha)
if [ "$main" != "$BASE" ]; then
  echo "::warning::main moved during the checks. The next run tests #$PR on top of it."
  exit 0
fi

paths=(flake.lock)
onto=main
parents="[\"$BASE\"]"
case $TARGET in
  latest)
    onto=latest
    latest=$(gh api "repos/$REPO/git/ref/heads/latest" --jq .object.sha)
    if [ "$latest" != "$BASE" ]; then
      parents="[\"$BASE\",\"$latest\"]"
    fi
    ;;
  llm-agents | nixpkgs) ;;
  *) exit 1 ;;
esac
commit=$(gh api "repos/$REPO/commits/$SHA")
before=$(./.github/tree.sh "$BASE" "${paths[@]}")
after=$(./.github/tree.sh "$SHA" "${paths[@]}")
wrong=$(jq -r --argjson parents "$parents" --arg before "$before" --arg after "$after" '
  if [.parents[].sha] != $parents then "it is not a single commit on top of what is there"
  elif $before != $after then "it changes other files"
  elif .author.login != "github-actions[bot]" then "somebody else made it"
  elif .commit.verification.verified != true then "GitHub did not sign it"
  else empty end' <<<"$commit")
if [ -n "$wrong" ]; then
  echo "::error::$SHA can't land on $onto: $wrong."
  exit 1
fi
landing=$RUNNER_TEMP/landing
rm -rf "$landing"
mkdir -p "$landing"
for path in "${paths[@]}"; do
  gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/$path?ref=$SHA" >"$landing/$path"
done
./.github/guard.sh "$TARGET" . "$landing"

gh api --silent -X PATCH "repos/$REPO/git/refs/heads/$onto" -f sha="$SHA" -F force=false
echo "$onto is at $SHA."
for _ in {1..24}; do
  merged=$(gh api "repos/$REPO/pulls/$PR" --jq .merged)
  if [ "$merged" = true ]; then
    gh api --silent -X DELETE "repos/$REPO/git/refs/heads/$TARGET-update/auto"
    exit 0
  fi
  sleep 5
done
echo "::warning::GitHub hasn't marked #$PR as merged. The next run deletes its branch."
