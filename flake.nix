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
      packages.${system} = {
        nitro-cli = pkgs.callPackage ./pkgs/nitro-cli/package.nix { };
      };

      nixosModules.default = ./modules/nitro-enclaves.nix;

      checks.${system} = {
        inherit (self.packages.${system}) nitro-cli;
        host = import ./tests/host.nix {
          inherit pkgs;
          module = self.nixosModules.default;
        };
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
