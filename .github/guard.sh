#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Lets an updated flake.lock through only if nothing but the target's inputs changed, to revisions
# upstream vouches for: guard.sh <latest | llm-agents | nixpkgs> <directory with the current flake.lock> <directory with the updated one>

set -euo pipefail

target=$1 current=$2/flake.lock updated=$3/flake.lock
here=$(dirname "${BASH_SOURCE[0]}")

refuse() {
  echo "The guard refuses this update: $1" >&2
  exit 1
}

[ -f "$updated" ] && [ ! -L "$updated" ] || refuse "there's no flake.lock"
jq -e '.version == 7 and (.nodes | type == "object")' "$updated" >/dev/null 2>&1 || refuse "flake.lock isn't a lock file"

case $target in
  nixpkgs)
    rest='include "lock"; tree | del(.inputs["nixpkgs", "treefmt-nix"].locked | .rev, .narHash, .lastModified)'
    old=$(jq -S -L "$here" "$rest" "$current")
    new=$(jq -S -L "$here" "$rest" "$updated")
    [ "$old" = "$new" ] || refuse "more than the revisions of nixpkgs and treefmt-nix changed"
    jq -en -L "$here" --slurpfile old "$current" --slurpfile new "$updated" 'include "lock";
      all("nixpkgs", "treefmt-nix"; . as $input | node($new[0]; $input).locked as $l
        | ($l | revision) and $l.lastModified >= node($old[0]; $input).locked.lastModified)
      and any("nixpkgs", "treefmt-nix"; . as $input | node($new[0]; $input).locked.rev != node($old[0]; $input).locked.rev)
    ' >/dev/null || refuse "nixpkgs and treefmt-nix aren't at newer revisions, or nothing changed"
    ;;
  latest | llm-agents)
    # llm-agents and the inputs it locks itself are upstream's to decide, and update.sh verify checks them
    rest='include "lock"; tree | del(.inputs["llm-agents"])'
    old=$(jq -S -L "$here" "$rest" "$current")
    new=$(jq -S -L "$here" "$rest" "$updated")
    [ "$old" = "$new" ] || refuse "more than llm-agents and the inputs it locks itself changed"
    jq -en -L "$here" --slurpfile old "$current" --slurpfile new "$updated" 'include "lock";
      node($old[0]; "llm-agents") as $o | node($new[0]; "llm-agents") as $n
      | ($n.locked | revision and .type == "github"
          and (.owner | ascii_downcase) == "numtide" and (.repo | ascii_downcase) == "llm-agents.nix")
      and $n.original == $o.original and $n.inputs.nixpkgs == ["nixpkgs"]
      and $n.locked.lastModified >= $o.locked.lastModified and $n.locked.rev != $o.locked.rev
    ' >/dev/null || refuse "llm-agents isn't at a newer revision of numtide/llm-agents.nix that follows ccvm's nixpkgs"
    ;;
  *) refuse "there's no such target as $target" ;;
esac

./update.sh verify "$target" "$current" "$updated" || refuse "upstream doesn't vouch for every change"
echo "The guard lets this update through."
