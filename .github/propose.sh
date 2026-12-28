#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Puts the updated flake.lock in a commit on top of main, and opens or updates its pull request

set -euo pipefail

case $TARGET in
  latest | llm-agents) titles='flake: update llm-agents' ;;
  nixpkgs) titles='flake: update nixpkgs and treefmt-nix' ;;
  *) exit 1 ;;
esac
paths=(flake.lock)
branch=$TARGET-update/auto
onto=main
parents="[\"$BASE\"]"
if [ "$TARGET" = latest ]; then
  onto=latest
  if ! latest=$(gh api "repos/$REPO/git/ref/heads/latest" --jq .object.sha 2>/dev/null); then
    gh api --silent "repos/$REPO/git/refs" -f ref=refs/heads/latest -f sha="$BASE"
    latest=$BASE
  fi
  # A merge keeps every commit that latest ever had, so that no flake.lock loses the one it names
  if [ "$latest" != "$BASE" ]; then
    parents="[\"$BASE\",\"$latest\"]"
  fi
fi

tree_of() {
  gh api "repos/$REPO/git/commits/$1" --jq .tree.sha
}

# Without an author, a commit is github-actions[bot]'s, and GitHub signs it
commit() {
  jq -n --arg message "$1" --arg tree "$2" --argjson parents "$parents" '{$message, $tree, $parents}' |
    gh api "repos/$REPO/git/commits" --input - --jq .sha
}

close() {
  if gh api --silent "repos/$REPO/git/ref/heads/$branch" 2>/dev/null; then
    gh api --silent -X DELETE "repos/$REPO/git/refs/heads/$branch"
  fi
}

base_tree=$(tree_of "$BASE")
if [ "$TARGET" = latest ]; then
  latest_tree=$(tree_of "$latest")
fi

if [ -z "$TITLE" ]; then
  echo "There's nothing to update, so a pull request that's still open isn't needed."
  if [ "$TARGET" = latest ] && [ "$latest_tree" != "$base_tree" ]; then
    sha=$(commit "all: catch up with main" "$base_tree")
    gh api --silent -X PATCH "repos/$REPO/git/refs/heads/latest" -f sha="$sha" -F force=false
    echo "latest is at $sha, which has the same files as main."
  fi
  close
  exit 0
fi
if ! [[ $TITLE =~ ^($titles)$ ]]; then
  echo "This isn't the title of an update: $TITLE" >&2
  exit 1
fi

updated=$RUNNER_TEMP/updated
rm -rf "$updated"
mkdir -p "$updated"
wanted=$(printf '%s\n' "${paths[@]}" | jq -R . | jq -sc .)
extra=$(jq -r --argjson wanted "$wanted" 'keys - $wanted | .[]' <<<"$FILES")
if [ -n "$extra" ]; then
  echo "The update hands over files it has no business changing: $extra" >&2
  exit 1
fi
limit=$((4 * 1024 * 1024))
for path in "${paths[@]}"; do
  content=$(jq -er --arg path "$path" '.[$path]' <<<"$FILES")
  # Unpacking stops past the limit, which makes gzip fail; what's wrong is told apart below
  { base64 -d <<<"$content" | gzip -dc 2>/dev/null || true; } | head -c "$((limit + 1))" >"$updated/$path"
  size=$(wc -c <"$updated/$path")
  if [ "$size" -gt "$limit" ]; then
    echo "The update hands over a $path far bigger than a lock file" >&2
    exit 1
  fi
  if ! base64 -d <<<"$content" | gzip -t 2>/dev/null; then
    echo "The update hands over $path in a form that doesn't unpack" >&2
    exit 1
  fi
done
./.github/guard.sh "$TARGET" . "$updated"

for path in "${paths[@]}"; do
  jq -n --arg path "$path" --rawfile content "$updated/$path" '{$path, mode: "100644", type: "blob", $content}'
done >"$RUNNER_TEMP/items.json"
tree=$(jq -n --arg base "$base_tree" --slurpfile items "$RUNNER_TEMP/items.json" '{base_tree: $base, tree: $items}' |
  gh api "repos/$REPO/git/trees" --input - --jq .sha)
if [ "$TARGET" = latest ] && [ "$tree" = "$latest_tree" ]; then
  echo "latest already has this update."
  close
  exit 0
fi

# The last try's commit, if it's the same
if ! sha=$(gh api "repos/$REPO/commits/$branch" \
  --jq "select(.commit.tree.sha == \"$tree\" and [.parents[].sha] == $parents) | .sha" 2>/dev/null); then
  sha= # gh prints the error as if it were the answer
fi
if [ -z "$sha" ]; then
  sha=$(commit "$TITLE" "$tree")
  if ! gh api --silent -X PATCH "repos/$REPO/git/refs/heads/$branch" -f sha="$sha" -F force=true 2>/dev/null; then
    gh api --silent "repos/$REPO/git/refs" -f ref="refs/heads/$branch" -f sha="$sha"
  fi
fi

number=$(gh api "repos/$REPO/pulls?state=open&head=${REPO%%/*}:$branch" --jq '.[0].number // empty')
if [ -n "$number" ]; then
  gh api --silent -X PATCH "repos/$REPO/pulls/$number" -f title="$TITLE" -f body="$BODY"
else
  number=$(gh api "repos/$REPO/pulls" -f title="$TITLE" -f body="$BODY" -f head="$branch" -f base="$onto" --jq .number)
fi
echo "Pull request #$number has $sha."
printf 'number=%s\nsha=%s\n' "$number" "$sha" >>"$GITHUB_OUTPUT"
