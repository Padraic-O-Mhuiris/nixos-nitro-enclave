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
      # Builds an enclave image around one program:
      #   enclaveImage { name = "app"; program = "${app}/bin/app"; }
      # with `kernel = self.packages.x86_64-linux.enclave-kernel;` for the
      # kernel from nixpkgs in place of AWS's. The image prints its PCRs on
      # the console, then execs the program.
      lib.${system}.enclaveImage =
        args:
        pkgs.callPackage ./enclave/image.nix (
          {
            inherit nitro;
            inherit (self.packages.${system}) nitro-cli pcrs;
          }
          // args
        );

      packages.${system} = {
        nitro-cli = pkgs.callPackage ./pkgs/nitro-cli/package.nix { };
        pcrs = pkgs.callPackage ./enclave/pcrs/package.nix { };
        hello-eif = self.lib.${system}.enclaveImage {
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
        signer-eif = self.lib.${system}.enclaveImage {
          name = "signer";
          program = "${self.packages.${system}.signer}/bin/signer";
          kernel = self.packages.${system}.enclave-kernel;
        };
        aws-nitro-root = pkgs.callPackage ./pkgs/aws-nitro-root.nix { };

        # The same signer with its key sealed in KMS, and a mock of KMS that
        # releases it only to this image.
        mock-kms = pkgs.callPackage ./signer/package.nix { bin = "mock-kms"; };
        sealed-signer-eif = self.lib.${system}.enclaveImage {
          name = "sealed-signer";
          program = pkgs.writeShellScript "sealed-signer" ''
            exec ${self.packages.${system}.signer}/bin/signer --key-from-kms
          '';
          kernel = self.packages.${system}.enclave-kernel;
        };
      };

      nixosModules.default = ./modules/nitro-enclaves.nix;

      nixosConfigurations.ec2-host = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          inherit (self.packages.${system})
            hello-eif
            signer-eif
            sealed-signer-eif
            signer-client
            mock-kms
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
          mock-kms
          aws-nitro-root
          ;
        describe-eif = pkgs.callPackage ./tests/describe-eif.nix {
          inherit (self.packages.${system}) nitro-cli;
          images = {
            inherit (self.packages.${system})
              hello-eif
              hello-eif-own-kernel
              signer-eif
              sealed-signer-eif
              ;
          };
        };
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
        sealed-key = import ./tests/sealed-key.nix {
          inherit pkgs;
          eif = self.packages.${system}.sealed-signer-eif;
          client = self.packages.${system}.signer-client;
          mockKms = self.packages.${system}.mock-kms;
          awsRoot = self.packages.${system}.aws-nitro-root;
        };
        ec2-host = self.nixosConfigurations.ec2-host.config.system.build.toplevel;
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
