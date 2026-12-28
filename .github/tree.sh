#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# Lists every file in a commit with its mode and hash, but leaves out the hashes of those that may
# differ: tree.sh <commit or branch> <file>...

set -euo pipefail

gh api "repos/$REPO/git/trees/$1?recursive=1" | jq -er '
  ($ARGS.positional) as $files
  | if .truncated then error("GitHub cut the list short") else
      [.tree[] | select(.type != "tree") | "\(.mode) \(if (.path | IN($files[])) then "" else .sha end) \(.path)"]
      | . as $list
      | if all($files[]; . as $file | any($list[]; endswith("  \($file)"))) then .[]
        else error("it lacks one of \($files | join(", "))") end
    end' --args "${@:2}"
