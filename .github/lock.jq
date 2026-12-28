# SPDX-License-Identifier: MIT
# Copyright (C) 2026 Jaxxen

# What flake.lock $lock locks for its input $input
def node($lock; $input): $lock.nodes[$lock.nodes.root.inputs[$input]];

def revision:
  (.rev | test("^[0-9a-f]{40}$")) and (.narHash | test("^sha256-[A-Za-z0-9+/]{43}=$"))
  and (.lastModified | type == "number");

# The lock as a tree from root, each input in place of the node it names, since Nix renames nodes
# when the inputs around them change. GitHub doesn't care about the case of an owner or a
# repository, and neither does Nix
def tree:
  def inline($n; $name):
    $n[$name] | if .inputs then .inputs |= with_entries(if (.value | type) == "string" then .value = inline($n; .value) else . end) else . end;
  .nodes as $n | inline($n; "root")
  | walk(if type == "object" and (.locked | type) == "object" and .locked.type == "github"
      then .locked.owner |= ascii_downcase | .locked.repo |= ascii_downcase else . end);
