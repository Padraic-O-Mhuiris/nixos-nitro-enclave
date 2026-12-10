# One binary of the signer crate: `signer`, which runs in the enclave, or
# `signer-client`, which asks it to sign and checks the answer. Each is its
# own package, so that the enclave's image holds the signer alone.
{
  lib,
  rustPlatform,
  pkg-config,
  openssl,
  bin,
}:

rustPlatform.buildRustPackage {
  pname = bin;
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;

  cargoBuildFlags = [
    "--bin"
    bin
  ];

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ openssl ];

  meta = {
    description = "A signing service for a Nitro enclave, and the client that checks its signatures";
    license = lib.licenses.mit;
    mainProgram = bin;
    platforms = [ "x86_64-linux" ];
  };
}
