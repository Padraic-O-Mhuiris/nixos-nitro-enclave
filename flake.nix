{
  description = "Trial: a NixOS host for AWS Nitro enclaves, and an enclave image built by Nix";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Builds enclave image files reproducibly. Its own nixpkgs is from March
    # 2024; it follows ours so that one nixpkgs builds everything.
    nitro-util = {
      url = "github:monzo/aws-nitro-util";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nitro-util,
    }:
    let
      # QEMU emulates the enclave's machine on x86 only, and the checks boot
      # an image under it.
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      nitro = nitro-util.lib.${system};
    in
    {
      packages.${system} = {
        nitro-cli = pkgs.callPackage ./pkgs/nitro-cli/package.nix { };
        pcrs = pkgs.callPackage ./enclave/pcrs/package.nix { };
        hello-eif = pkgs.callPackage ./enclave/hello.nix {
          inherit nitro;
          inherit (self.packages.${system}) nitro-cli pcrs;
        };
      };

      nixosModules.default = ./modules/nitro-enclaves.nix;

      nixosConfigurations.ec2-host = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs.hello-eif = self.packages.${system}.hello-eif;
        modules = [ ./hosts/ec2.nix ];
      };

      checks.${system} = {
        inherit (self.packages.${system}) nitro-cli hello-eif;
        host = import ./tests/host.nix {
          inherit pkgs;
          module = self.nixosModules.default;
        };
        emulated = import ./tests/emulated.nix {
          inherit pkgs;
          eif = self.packages.${system}.hello-eif;
        };
        ec2-host = self.nixosConfigurations.ec2-host.config.system.build.toplevel;
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
