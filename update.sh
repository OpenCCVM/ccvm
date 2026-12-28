#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

hours=$((60 * 60))
# How long a change to claude-code waits on llm-agents.nix's main, where others may find what its
# checks miss, before ccvm's main takes it
wait=$((72 * hours))
# A change that llm-agents.nix replaced faster than this never goes on main. claude-code comes out
# about once a day, and a sixth of its releases are replaced within 12 hours, but few within 6
replaced=$((6 * hours))
agents=numtide/llm-agents.nix

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

github() {
  local auth=()
  if [ -n "${GH_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  curl -sSfL --proto =https --retry 3 "${auth[@]}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/$1"
}

# Field $3 of what flake.lock $1 locks for input $2
locked() {
  jq -er --arg input "$2" --arg field "$3" '.nodes[.nodes.root.inputs[$input]].locked[$field]' "$1"
}

branch() {
  jq -er '.nodes[.nodes.root.inputs.nixpkgs].original.ref' "$1"
}

# Every change to claude-code on llm-agents.nix's main, newest first, as "revision time": the merges
# GitHub made there, since a change lands on main when GitHub merges it
changes() {
  if [ ! -d "$tmp/agents" ]; then
    git clone -q --bare --filter=blob:none --single-branch --branch main "https://github.com/$agents" "$tmp/agents"
  fi
  git -C "$tmp/agents" log --first-parent --format='%H %ct %cn' main -- packages/claude-code |
    awk '$3 == "GitHub" { print $1, $2 }'
}

# Whether revision $1 of llm-agents.nix already has revision $2
has() {
  git -C "$tmp/agents" merge-base --is-ancestor "$2" "$1" 2>/dev/null
}

# What latest gets when main locks llm-agents.nix at $1: the newest change to claude-code
next_for_latest() {
  local list newest
  list=$(changes)
  newest=$(awk 'NR == 1 { print $1 }' <<<"$list")
  if [ -n "$newest" ] && ! has "$1" "$newest"; then
    echo "$newest"
  fi
}

# What main gets after $1: the newest change to claude-code that has waited, and that llm-agents.nix
# didn't replace right away
next_for_main() {
  local list now rev at newer_at=
  list=$(changes)
  now=$(date +%s)
  while read -r rev at; do
    [ -n "$rev" ] || continue
    if has "$1" "$rev"; then
      return
    fi
    if [ "$at" -le $((now - wait)) ] && { [ -z "$newer_at" ] || [ $((newer_at - at)) -ge "$replaced" ]; }; then
      echo "$rev"
      return
    fi
    newer_at=$at
  done <<<"$list"
}

# Whether llm-agents.nix revision $1 in flake.lock $2 is one ccvm may take: on main, merged and
# signed by GitHub, 72 hours ago or more if $3 is "waited", with the inputs it locks itself locked
# the same way in $2
verify_agents() {
  local rev=$1 lock=$2 commit at position upstream
  commit=$(github "repos/$agents/commits/$rev")
  jq -e '.commit.committer.name == "GitHub" and .commit.verification.verified' <<<"$commit" >/dev/null || {
    echo "GitHub didn't merge and sign llm-agents.nix $rev" >&2
    return 1
  }
  at=$(jq -r '.commit.committer.date | fromdateiso8601' <<<"$commit")
  if [ "$3" = waited ] && [ "$at" -gt $(($(date +%s) - wait)) ]; then
    echo "llm-agents.nix $rev came out less than 72 hours ago" >&2
    return 1
  fi
  # GitHub also serves the commits of a repository's forks as its own
  position=$(github "repos/$agents/compare/$rev...main?per_page=1" | jq -r .status)
  case $position in
    ahead | identical) ;;
    *)
      echo "llm-agents.nix $rev isn't on its main branch" >&2
      return 1
      ;;
  esac
  upstream=$(github "repos/$agents/contents/flake.lock?ref=$rev" | jq -r .content | base64 -d)
  jq -en --slurpfile ours "$lock" --argjson theirs "$upstream" '
    def same($a; $b; $x; $y):
      ($a.nodes[$x] | {locked, original}) == ($b.nodes[$y] | {locked, original})
      and all(($a.nodes[$x].inputs // {}) | to_entries[] | select(.value | type == "string");
        ($b.nodes[$y].inputs[.key] | type == "string") and same($a; $b; .value; $b.nodes[$y].inputs[.key]));
    $ours[0] as $o
    | all($o.nodes[$o.nodes.root.inputs["llm-agents"]].inputs | to_entries[] | select(.value | type == "string");
        ($theirs.nodes.root.inputs[.key] | type == "string") and same($o; $theirs; .value; $theirs.nodes.root.inputs[.key]))
  ' >/dev/null || {
    echo "flake.lock locks llm-agents.nix's own inputs differently than llm-agents.nix $rev does" >&2
    return 1
  }
}

# Whether revision $3 of $1 is on its branch $2
on_branch() {
  local position
  position=$(github "repos/$1/compare/$3...$2?per_page=1" | jq -r .status)
  case $position in
    ahead | identical) ;;
    *)
      echo "$3 isn't on $1's $2 branch" >&2
      return 1
      ;;
  esac
}

case ${1:-} in
  due)
    current=$(locked flake.lock llm-agents rev)
    rev=$(next_for_latest "$current")
    if [ -n "$rev" ]; then
      echo "latest $rev"
    fi
    rev=$(next_for_main "$current")
    if [ -n "$rev" ]; then
      echo "llm-agents $rev"
    fi
    locked_rev=$(locked flake.lock nixpkgs rev)
    locked_at=$(locked flake.lock nixpkgs lastModified)
    if [ "$locked_at" -lt $(($(date +%s) - 7 * 24 * hours)) ]; then
      rev=$(git ls-remote https://github.com/nixos/nixpkgs "refs/heads/$(branch flake.lock)" | cut -f1)
      if [ -n "$rev" ] && [ "$rev" != "$locked_rev" ]; then
        echo "nixpkgs ${rev:0:12}"
      fi
    fi
    exit 0
    ;;
  verify)
    case $2 in
      nixpkgs)
        on_branch nixos/nixpkgs "$(branch "$4")" "$(locked "$4" nixpkgs rev)"
        on_branch numtide/treefmt-nix main "$(locked "$4" treefmt-nix rev)"
        ;;
      latest) verify_agents "$(locked "$4" llm-agents rev)" "$4" now ;;
      llm-agents) verify_agents "$(locked "$4" llm-agents rev)" "$4" waited ;;
      *) exit 1 ;;
    esac
    exit
    ;;
  latest | llm-agents | nixpkgs) ;;
  *)
    echo "usage: ./update.sh [latest [revision] | llm-agents [revision] | nixpkgs | due | verify <target> <current> <updated>]" >&2
    exit 1
    ;;
esac

if [ -z "${CCVM_UPDATE_SHELL:-}" ]; then
  rm -rf "$tmp"
  CCVM_UPDATE_SHELL=1 exec nix shell --inputs-from . \
    nixpkgs#bash nixpkgs#coreutils nixpkgs#curl nixpkgs#gawk nixpkgs#git nixpkgs#gnugrep \
    nixpkgs#gnused nixpkgs#gzip nixpkgs#jq \
    -c "$PWD/update.sh" "$@"
fi
shopt -s inherit_errexit

# Writes a pull request's title and body, and the files after them, to $GITHUB_OUTPUT. The files go
# compressed, since Linux holds no environment variable over 128 KiB, and propose.sh gets them in one
report() {
  local title=$1 body=$2 files='{}' path
  shift 2
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    for path in "$@"; do
      gzip -9 -n -c "$path" | base64 -w 0 >"$tmp/encoded"
      files=$(jq -c --arg path "$path" --rawfile content "$tmp/encoded" '. + {($path): $content}' <<<"$files")
    done
    {
      echo "title=$title"
      echo "body<<CCVM_UPDATE_EOF"
      echo "$body"
      echo "CCVM_UPDATE_EOF"
      echo "files=$files"
    } >>"$GITHUB_OUTPUT"
  fi
  echo "$title"
  echo
  echo "$body"
}

# claude-code's version in revision $1 of llm-agents.nix, or "unknown"
claude_version() {
  nix eval --impure --raw --expr \
    "(builtins.getFlake \"github:$agents/$1\").packages.x86_64-linux.claude-code.version" 2>/dev/null ||
    echo unknown
}

case $1 in
  nixpkgs)
    old=$(locked flake.lock nixpkgs rev)
    old_fmt=$(locked flake.lock treefmt-nix rev)
    nix flake update --flake "path:$PWD" nixpkgs treefmt-nix
    new=$(locked flake.lock nixpkgs rev)
    new_fmt=$(locked flake.lock treefmt-nix rev)
    if [ "$old" = "$new" ] && [ "$old_fmt" = "$new_fmt" ]; then
      echo "flake.lock is up to date at nixpkgs ${old:0:12}."
      exit 0
    fi
    changes=()
    if [ "$old" != "$new" ]; then
      changes+=("nixpkgs on $(branch flake.lock) from ${old:0:12} to ${new:0:12} \
([changes](https://github.com/NixOS/nixpkgs/compare/$old...$new))")
    fi
    if [ "$old_fmt" != "$new_fmt" ]; then
      changes+=("treefmt-nix from ${old_fmt:0:12} to ${new_fmt:0:12} \
([changes](https://github.com/numtide/treefmt-nix/compare/$old_fmt...$new_fmt))")
    fi
    body="Updates ${changes[0]}"
    if [ "${#changes[@]}" -eq 2 ]; then
      body+=", and ${changes[1]}"
    fi
    report "flake: update nixpkgs and treefmt-nix" "$body." flake.lock
    ;;
  latest | llm-agents)
    old=$(locked flake.lock llm-agents rev)
    rev=${2:-newest}
    if [ "$rev" = newest ]; then
      if [ "$1" = latest ]; then
        rev=$(next_for_latest "$old")
      else
        rev=$(next_for_main "$old")
      fi
      rev=${rev:-$old}
    fi
    if ! [[ $rev =~ ^[0-9a-f]{40}$ ]]; then
      echo "$rev isn't a revision of llm-agents.nix" >&2
      exit 1
    fi
    nix flake update --flake "path:$PWD" llm-agents --override-input llm-agents "github:$agents/$rev"
    new=$(locked flake.lock llm-agents rev)
    if [ "$old" = "$new" ]; then
      echo "flake.lock is up to date at llm-agents.nix ${old:0:12}."
      exit 0
    fi
    if [ "$1" = latest ]; then
      which="the newest change to claude-code on its main branch"
    else
      which="the newest change to claude-code that GitHub merged on its main branch at least 72 hours \
ago, and that it didn't replace within 6 hours"
    fi
    report "flake: update llm-agents" "Updates llm-agents.nix from ${old:0:12} to ${new:0:12} \
([changes](https://github.com/$agents/compare/$old...$new)), $which: claude-code \
$(claude_version "$old") → $(claude_version "$new")." flake.lock
    ;;
esac
