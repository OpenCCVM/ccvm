<!-- SPDX-License-Identifier: MIT
  -- Copyright (C) 2026 Jaxxen
  -->

<!-- Keep the PR focused. Describe the WHY, not just the what. -->

## What & why


## Checklist

CI runs every check on this PR: `nix flake check` (host-side guarantees, guest build, shellcheck)
against both the pinned nixpkgs and `nixos-unstable`, the full-boot smoke test (`tests/boot.sh`)
under KVM, and a plain `nix run . -- --version`. (See CLAUDE.md → "Definition of done".)

- [ ] `check` is green on this PR (or `./ci.sh` passes locally)
- [ ] Touches the TTY (zsh/ZLE/terminfo/`ssh -tt`)? Did a human `ccvm --shell` pass — resize, `vim`, `less`, vi-mode — since terminal fidelity isn't automated
- [ ] Security invariants still hold (no secret to disk/argv/seed; host key pinned; only the CWD shared) — see CLAUDE.md "Security invariants"
- [ ] Commit trailer is the exact ccvm form: `Co-authored-by: Claude <noreply@anthropic.com>`
