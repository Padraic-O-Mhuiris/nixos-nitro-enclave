# What a NixOS test needs to boot an enclave image under QEMU's
# `nitro-enclave` machine, which emulates the enclave's side: its devices,
# its boot and its security module.
#
# It doesn't emulate the host's side. On EC2 the kernel's nitro_enclaves
# driver asks the Nitro hypervisor for the enclave; here QEMU plays the
# hypervisor, and vhost-device-vsock stands in for the vsock between the two.
{ pkgs }:
{
  # The test machine: the enclave is a VM inside it.
  node = {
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

  # Python that boots `eif`, with its console in /run/enclave-console.log.
  # The machine reaches each of the enclave's `ports` on vsock CID 1.
  boot =
    {
      eif,
      ports ? [ ],
    }:
    ''
      host.wait_for_unit("multi-user.target")
      host.succeed("test -c /dev/kvm")

      # The enclave's vsock. Its connections to the host, CID 3 on EC2, come
      # out on this machine's loopback CID, and the machine's connections to
      # CID 1 on the listed ports go to the enclave.
      host.succeed(
          "systemd-run --unit=enclave-vsock vhost-device-vsock"
          " --vm guest-cid=4,forward-cid=1,forward-listen=${
            pkgs.lib.concatMapStringsSep "+" toString ([ 9001 ] ++ ports)
          },socket=/run/enclave-vsock.socket"
      )
      host.wait_until_succeeds("test -S /run/enclave-vsock.socket")

      # The enclave's init sends one byte to port 9000 of the host when it
      # has booted, and waits to get it back. nitro-cli answers it on EC2.
      host.succeed("systemd-run --unit=enclave-heartbeat socat VSOCK-LISTEN:9000,fork PIPE")

      host.succeed(
          "systemd-run --unit=enclave qemu-system-x86_64"
          " -M nitro-enclave,vsock=c,id=trial"
          " -kernel ${eif}/image.eif"
          " -m 1G -enable-kvm -cpu host"
          " -chardev socket,id=c,path=/run/enclave-vsock.socket"
          " -display none -serial file:/run/enclave-console.log"
      )
    '';

  # Python that waits for `line` on the console, then checks that the
  # enclave's `PCR<n>: <hex>` lines match the build's pcr.json.
  checkPcrs =
    { eif, line }:
    ''
      import json
      import re
      from datetime import timedelta

      try:
          with subtest("the image boots and runs its program"):
              host.wait_until_succeeds(
                  "grep -qF '${line}' /run/enclave-console.log",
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
