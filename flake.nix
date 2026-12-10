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
        hello-eif = pkgs.callPackage ./enclave/image.nix {
          inherit nitro;
          inherit (self.packages.${system}) nitro-cli pcrs;
          name = "hello";
          program = pkgs.callPackage ./enclave/hello.nix { };
        };
        # The same image on a kernel built from nixpkgs. The kernel takes
        # about 25 minutes to build on 32 threads, and no cache has it.
        enclave-kernel = pkgs.callPackage ./enclave/kernel.nix { };
        hello-eif-own-kernel = self.packages.${system}.hello-eif.override {
          kernel = self.packages.${system}.enclave-kernel;
        };

        # The signer, in the enclave, and its client, on the host.
        signer = pkgs.callPackage ./signer/package.nix { bin = "signer"; };
        signer-client = pkgs.callPackage ./signer/package.nix { bin = "signer-client"; };
        signer-eif = pkgs.callPackage ./enclave/image.nix {
          inherit nitro;
          inherit (self.packages.${system}) nitro-cli pcrs;
          name = "signer";
          program = "${self.packages.${system}.signer}/bin/signer";
          kernel = self.packages.${system}.enclave-kernel;
        };
        aws-nitro-root = pkgs.callPackage ./pkgs/aws-nitro-root.nix { };
      };

      nixosModules.default = ./modules/nitro-enclaves.nix;

      nixosConfigurations.ec2-host = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          inherit (self.packages.${system})
            hello-eif
            signer-eif
            signer-client
            aws-nitro-root
            ;
        };
        modules = [ ./hosts/ec2.nix ];
      };

      checks.${system} = {
        inherit (self.packages.${system})
          nitro-cli
          hello-eif
          signer-client
          aws-nitro-root
          ;
        host = import ./tests/host.nix {
          inherit pkgs;
          module = self.nixosModules.default;
        };
        emulated = import ./tests/emulated.nix {
          inherit pkgs;
          eif = self.packages.${system}.hello-eif;
        };
        emulated-own-kernel = import ./tests/emulated.nix {
          inherit pkgs;
          eif = self.packages.${system}.hello-eif-own-kernel;
        };
        signing = import ./tests/signing.nix {
          inherit pkgs;
          eif = self.packages.${system}.signer-eif;
          client = self.packages.${system}.signer-client;
          awsRoot = self.packages.${system}.aws-nitro-root;
        };
        ec2-host = self.nixosConfigurations.ec2-host.config.system.build.toplevel;
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
