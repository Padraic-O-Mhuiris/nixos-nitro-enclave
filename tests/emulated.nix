# Boots an enclave image on a NixOS machine under QEMU's `nitro-enclave`
# machine, which emulates the enclave's side: its devices, its boot and its
# security module.
#
# It doesn't emulate the host's side. On EC2 the kernel's nitro_enclaves
# driver asks the Nitro hypervisor for the enclave; here QEMU plays the
# hypervisor, and vhost-device-vsock stands in for the vsock between the two.
#
# The image must print its PCR0 to PCR2 as `PCR<n>: <hex>` on its console.
# The test compares them with the ones the build wrote to pcr.json: a key
# policy names those, so the enclave must measure to the same values.
{ pkgs, eif }:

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
    import json
    import re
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
        with subtest("the image boots and runs its entrypoint"):
            host.wait_until_succeeds(
                "grep -qF 'hello from the enclave' /run/enclave-console.log",
                timeout=timedelta(minutes=2),
            )
    finally:
        console = host.execute("cat /run/enclave-console.log")[1]
        print(console)
        print(host.execute("journalctl --no-pager -u enclave -u enclave-vsock -u enclave-heartbeat")[1])

    with subtest("the enclave measures to the values the build printed"):
        with open("${eif}/pcr.json") as f:
            built = json.load(f)
        measured = dict(re.findall(r"^(PCR\d): ([0-9a-f]+)", console, re.MULTILINE))
        for name in ("PCR0", "PCR1", "PCR2"):
            print(f"{name} built    {built[name]}")
            print(f"{name} measured {measured.get(name)}")
            assert measured.get(name) == built[name], f"{name} differs"
  '';
}
