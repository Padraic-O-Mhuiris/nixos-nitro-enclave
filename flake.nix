{
  description = "Trial: a NixOS host for AWS Nitro enclaves, and an enclave image built by Nix";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      # QEMU emulates the enclave's machine on x86 only, and the checks boot
      # an image under it.
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      formatter.${system} = pkgs.nixfmt-tree;
    };
}
