# Boots an enclave image under QEMU and compares the measurements it reports
# with the ones the build wrote to pcr.json: a key policy names those, so the
# enclave must measure to the same values.
#
# The image must print its PCR0 to PCR2 as `PCR<n>: <hex>`, as every image
# from ../enclave/image.nix does, and then `hello from the enclave`.
{ pkgs, eif }:
let
  qemu = import ./qemu-enclave.nix { inherit pkgs; };
in
pkgs.testers.runNixOSTest {
  name = "nitro-enclave-emulated";

  nodes.host = qemu.node;

  testScript = ''
    ${qemu.boot { inherit eif; }}
    ${qemu.checkPcrs {
      inherit eif;
      line = "hello from the enclave";
    }}
  '';
}
