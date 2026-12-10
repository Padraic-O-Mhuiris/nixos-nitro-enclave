# Boots a NixOS machine with the host module and checks what can be checked
# away from EC2: the driver loads, the allocator takes CPUs and hugepages
# from the host, and a member of `ne` can run nitro-cli.
#
# The driver's device, /dev/nitro_enclaves, appears only on an EC2 instance
# launched with enclaves enabled, so nothing here starts an enclave.
{ pkgs, module }:

pkgs.testers.runNixOSTest {
  name = "nitro-enclaves-host";

  nodes.host = {
    imports = [ module ];

    services.nitro-enclaves = {
      enable = true;
      memoryMib = 256;
      cpuCount = 2;
    };

    users.users.alice = {
      isNormalUser = true;
      extraGroups = [ "ne" ];
    };

    virtualisation.cores = 4;
    virtualisation.memorySize = 2048;
  };

  testScript = ''
    host.wait_for_unit("multi-user.target")

    with subtest("the driver and the vsock transport are loaded"):
        host.succeed("grep -q '^nitro_enclaves ' /proc/modules")
        host.succeed("grep -q '^vmw_vsock_virtio_transport ' /proc/modules")

    with subtest("the allocator took two CPUs from the host"):
        host.wait_for_unit("nitro-enclaves-allocator.service")
        pool = host.succeed("cat /sys/module/nitro_enclaves/parameters/ne_cpus").strip()
        offline = host.succeed("cat /sys/devices/system/cpu/offline").strip()
        print(f"pool: {pool}, offline: {offline}")
        assert pool != "", "the CPU pool is empty"
        assert pool == offline, f"pool {pool} differs from offline CPUs {offline}"
        assert host.succeed("nproc").strip() == "2"

    with subtest("the allocator reserved 256 MiB of hugepages"):
        # One line for each page size: its directory name, then the count.
        counts = host.succeed(
            "cd /sys/devices/system/node/node0/hugepages && grep -H . hugepages-*kB/nr_hugepages"
        )
        reserved = 0
        for line in counts.splitlines():
            directory, count = line.split("/nr_hugepages:")
            reserved += int(directory.removeprefix("hugepages-").removesuffix("kB")) * int(count) // 1024
        print(f"hugepages: {reserved} MiB")
        assert reserved >= 256, f"only {reserved} MiB reserved"

    with subtest("a member of ne can run nitro-cli"):
        host.succeed("nitro-cli --version | grep -q 'Nitro CLI 1.5.4'")
        listed = host.succeed("su alice -c 'nitro-cli describe-enclaves'").strip()
        assert listed == "[]", f"describe-enclaves printed {listed}"

    with subtest("starting an enclave fails on the missing device only"):
        out = host.fail("su alice -c 'nitro-cli run-enclave --eif-path /dev/null --cpu-count 2 --memory 256' 2>&1")
        print(out)
        assert "/dev/nitro_enclaves" in out, "run-enclave failed for another reason"
  '';
}
