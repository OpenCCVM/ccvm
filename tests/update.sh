#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Runs update.sh and the guard against GitHub, on a copy of the flake: ./tests/update.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)

cp -R .github flake.nix flake.lock update.sh "$tmp/"
expected=$PWD
cd "$tmp"
export GITHUB_OUTPUT=$tmp/output
mkdir before

github() {
  local auth=()
  if [ -n "${GH_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  curl -sSfL --proto =https --retry 3 "${auth[@]}" "https://api.github.com/$1"
}
month_ago=$(date -u -d '30 days ago' +%FT%TZ)
branch=$(jq -er '.nodes[.nodes.root.inputs.nixpkgs].original.ref' flake.lock)

refused() { # refused <what> <guard args...>: the guard has to refuse, and say why
  if ./.github/guard.sh "${@:2}" 2>"$tmp/why"; then
    echo "the guard let through $1" >&2
    exit 1
  fi
  sed 's/^/    /' "$tmp/why"
}

echo "» looking for updates"
sed -E 's/("lastModified": )[0-9]+/\10/; s/("rev": ")[0-9a-f]+/\10/' "$expected/flake.lock" >flake.lock
./update.sh due | tee due
grep -Ex 'nixpkgs [0-9a-f]{12}' due
now=$(date +%s)
sed -E "s/(\"lastModified\": )[0-9]+/\1$now/" "$expected/flake.lock" >flake.lock
if ./update.sh due | grep '^nixpkgs '; then
  exit 1
fi
cp "$expected/flake.lock" .

echo "» updating nixpkgs from a month-old $branch"
old=$(github "repos/nixos/nixpkgs/commits?sha=$branch&until=$month_ago&per_page=1" | jq -er '.[0].sha')
nix flake lock "path:$tmp" --override-input nixpkgs "github:nixos/nixpkgs/$old"
cp flake.lock before/flake.lock
rm -f output
./update.sh nixpkgs | grep -F "from ${old:0:12} to "
grep -Fx 'title=flake: update nixpkgs and treefmt-nix' output
sed -n 's/^files=//p' output | jq -er '.["flake.lock"]' | base64 -d | gzip -dc | cmp - flake.lock
./.github/guard.sh nixpkgs before .
nix flake metadata "path:$tmp" --no-update-lock-file >/dev/null

echo "» refusing a nixpkgs update that changes another input"
mkdir forged
jq '.nodes[.nodes.root.inputs["llm-agents"]].locked.narHash = "sha256-'"$(printf 'A%.0s' {1..43})"'="' flake.lock >forged/flake.lock
refused "a changed llm-agents in a nixpkgs update" nixpkgs before forged

echo "» updating latest to the newest change to claude-code"
old=$(github "repos/numtide/llm-agents.nix/commits?sha=main&until=$month_ago&per_page=1" | jq -er '.[0].sha')
cp "$expected/flake.lock" .
nix flake lock "path:$tmp" --override-input llm-agents "github:numtide/llm-agents.nix/$old"
cp flake.lock before/flake.lock
rm -f output
./update.sh latest | grep -F "from ${old:0:12} to "
grep -Fx 'title=flake: update llm-agents' output
./.github/guard.sh latest before .
nix flake metadata "path:$tmp" --no-update-lock-file >/dev/null

echo "» updating main's llm-agents to the newest change that waited"
cp before/flake.lock .
rm -f output
./update.sh llm-agents | grep -F "from ${old:0:12} to "
grep -Fx 'title=flake: update llm-agents' output
./.github/guard.sh llm-agents before .
nix flake metadata "path:$tmp" --no-update-lock-file >/dev/null

echo "» refusing an llm-agents update that locks llm-agents' own inputs differently"
node=$(jq -er '.nodes[.nodes.root.inputs["llm-agents"]].inputs.bun2nix' flake.lock)
jq --arg node "$node" '.nodes[$node].locked.narHash = "sha256-'"$(printf 'A%.0s' {1..43})"'="' flake.lock >forged/flake.lock
refused "a forged $node" llm-agents before forged

echo "» refusing to go back to an older llm-agents"
refused "an older llm-agents" llm-agents . before

echo "» refusing an llm-agents revision that hasn't waited 72 hours"
head=$(github "repos/numtide/llm-agents.nix/commits/main" | jq -er .sha)
cp flake.lock before/flake.lock
nix flake lock "path:$tmp" --override-input llm-agents "github:numtide/llm-agents.nix/$head"
refused "llm-agents $head" llm-agents before .

echo "✓ update.sh and the guard behave"
