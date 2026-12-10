# The enclave's kernel, built from nixpkgs.
#
# An enclave is a small virtual machine with no PCI bus: its devices are
# virtio-mmio ones named on the kernel's command line. AWS's init loads no
# modules but nsm.ko, and the command line says `nomodules`, so everything
# the enclave needs is built in.
{ lib, linux_6_18 }:

linux_6_18.override {
  structuredExtraConfig = with lib.kernel; {
    VIRTIO = yes;
    VIRTIO_MMIO = yes;
    VIRTIO_MMIO_CMDLINE_DEVICES = yes;

    # The only channel to the host.
    VSOCKETS = yes;
    VIRTIO_VSOCKETS = yes;
    VIRTIO_VSOCKETS_COMMON = yes;

    # The Nitro Security Module, in mainline since 6.8. It gives the enclave
    # its attestation document and its entropy.
    NSM = yes;
  };
}
