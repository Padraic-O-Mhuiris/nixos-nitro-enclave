# Boots an enclave image on a NixOS machine under QEMU's `nitro-enclave`
# machine, which emulates the enclave's side: its devices, its boot and its
# security module.
#
# It doesn't emulate the host's side. On EC2 the kernel's nitro_enclaves
# driver asks the Nitro hypervisor for the enclave; here QEMU plays the
# hypervisor, and vhost-device-vsock stands in for the vsock between the two.
{
  pkgs,
  eif,
  expect,
}:

pkgs.testers.runNixOSTest {
  name = "nitro-enclave-emulated";

  nodes.host = {
    # The enclave is a VM inside this VM.
    boot.kernelModules = [
      "kvm-amd"
      "kvm-intel"
      "vsock_loopback"
    ];
    virtualisation.qemu.options = [ "-cpu host" ];
    virtualisation.cores = 4;
    virtualisation.memorySize = 4096;

    environment.systemPackages = [
      pkgs.qemu_kvm
      pkgs.socat
      pkgs.vhost-device-vsock
    ];
  };

  testScript = ''
    from datetime import timedelta

    host.wait_for_unit("multi-user.target")
    host.succeed("test -c /dev/kvm")

    # The enclave's vsock. Its connections to the host, CID 3 on EC2, come
    # out on this machine's loopback CID.
    host.succeed(
        "systemd-run --unit=enclave-vsock vhost-device-vsock"
        " --vm guest-cid=4,forward-cid=1,forward-listen=9001,socket=/run/enclave-vsock.socket"
    )
    host.wait_until_succeeds("test -S /run/enclave-vsock.socket")

    # The enclave's init sends one byte to port 9000 of the host when it has
    # booted, and waits to get it back. nitro-cli answers it on EC2.
    host.succeed("systemd-run --unit=enclave-heartbeat socat VSOCK-LISTEN:9000,fork PIPE")

    host.succeed(
        "systemd-run --unit=enclave qemu-system-x86_64"
        " -M nitro-enclave,vsock=c,id=trial"
        " -kernel ${eif}/image.eif"
        " -m 1G -enable-kvm -cpu host"
        " -chardev socket,id=c,path=/run/enclave-vsock.socket"
        " -display none -serial file:/run/enclave-console.log"
    )

    try:
        host.wait_until_succeeds(
            "grep -qF '${expect}' /run/enclave-console.log", timeout=timedelta(minutes=2)
        )
    finally:
        print(host.execute("cat /run/enclave-console.log")[1])
        print(host.execute("journalctl --no-pager -u enclave -u enclave-vsock -u enclave-heartbeat")[1])
  '';
}
