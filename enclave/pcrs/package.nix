{ rustPlatform }:

rustPlatform.buildRustPackage {
  pname = "pcrs";
  version = "0.1.0";

  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Prints an enclave's measurements as its security module reports them";
    mainProgram = "pcrs";
    platforms = [ "x86_64-linux" ];
  };
}
