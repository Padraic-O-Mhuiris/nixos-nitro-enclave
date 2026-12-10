# nixos-nitro-enclave

A trial of a NixOS host for AWS Nitro enclaves, and of an enclave image built by Nix. `README.md` says what it showed, and `docs/architecture.md` how the parts fit. The repository lives on GitHub alone, and is public.

## Agents push master

Nothing deploys from this repository, so agents commit straight to `master`, without a pull request.

1. Work in a linked worktree, never in the main checkout.
2. Run `nix flake check` before each push. Every commit passes it.
3. Push with `git push origin HEAD:master`.

## Checks

- `nix fmt` formats the Nix files.
- `nix flake check` builds the tools, four images and the EC2 host's system, has `nitro-cli` describe each image, and runs five NixOS VM tests. It needs KVM with nested virtualisation.
- The first run builds the enclave's kernel, which no cache has: about 25 minutes on 32 threads. A change that leaves `enclave/kernel.nix` and the flake's lock alone reuses it.
- A change to an image's contents changes its PCRs. The `describe-eif`, `emulated`, `signing` and `sealed-key` checks compare them again, so they must pass before a push.

## What is public

Everything here is published. Name no client, host, user, path or private repository in a file or a commit message.

## Drawings

The drawings in `docs/diagrams/` are Excalidraw scenes. Change the `.excalidraw` file, render it with `excalidraw render <name>.excalidraw --out <name>.svg`, and commit both.
