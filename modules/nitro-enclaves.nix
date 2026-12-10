# The host side of AWS Nitro enclaves: what AWS's RPM sets up on Amazon Linux.
#
# An enclave is carved out of this machine, so the host needs the kernel's
# driver, CPUs and hugepages set aside before an enclave starts, and the
# launcher.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.nitro-enclaves;

  allocatorConfig = pkgs.writeText "allocator.yaml" ''
    ---
    memory_mib: ${toString cfg.memoryMib}
    ${if cfg.cpuPool != null then "cpu_pool: ${cfg.cpuPool}" else "cpu_count: ${toString cfg.cpuCount}"}
  '';
in
{
  options.services.nitro-enclaves = {
    enable = lib.mkEnableOption "starting AWS Nitro enclaves from this machine";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../pkgs/nitro-cli/package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ../pkgs/nitro-cli/package.nix { }";
      description = "The package with `nitro-cli`, `vsock-proxy` and `nitro-enclaves-allocator`.";
    };

    memoryMib = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512;
      description = ''
        Memory to set aside for enclaves, in MiB. It is taken from the host as
        hugepages when the machine boots, and an enclave can't ask for more.
      '';
    };

    cpuCount = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 2;
      description = ''
        How many CPUs to take from the host for enclaves. On x86 an enclave
        takes whole cores, so this is a multiple of the threads in a core.
        Set {option}`cpuPool` to name the CPUs instead.
      '';
    };

    cpuPool = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "2,3";
      description = ''
        The CPUs to take from the host for enclaves, as a kernel CPU list.
        CPU 0 and its siblings must stay with the host.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.cpuPool != null) != (cfg.cpuCount != null);
        message = "services.nitro-enclaves: set cpuCount or cpuPool, and leave the other null.";
      }
    ];

    # The host reaches its enclaves through a virtio vsock device on PCI
    # (the kernel's Documentation/virt/ne_overview.rst). udev should load its
    # transport when the device appears; loading it here doesn't depend on
    # that.
    boot.kernelModules = [
      "nitro_enclaves"
      "vmw_vsock_virtio_transport"
    ];

    environment.systemPackages = [ cfg.package ];
    environment.etc."nitro_enclaves/allocator.yaml".source = allocatorConfig;

    # Members of `ne` may start enclaves, as on Amazon Linux.
    users.groups.ne = { };
    services.udev.extraRules = ''
      KERNEL=="nitro_enclaves", SUBSYSTEM=="misc", OWNER="root", GROUP="ne", MODE="0660", TAG+="systemd"
    '';

    # nitro-cli keeps a socket for each enclave in the first and logs to the
    # second. It refuses to start an enclave when it can't write its log.
    systemd.tmpfiles.rules = [
      "d /run/nitro_enclaves 0775 root ne -"
      "d /var/log/nitro_enclaves 0775 root ne -"
      "f /var/log/nitro_enclaves/nitro_enclaves.log 0664 root ne -"
    ];

    systemd.services.nitro-enclaves-allocator = {
      description = "Reserve CPUs and hugepages for Nitro enclaves";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-modules-load.service" ];
      restartTriggers = [ allocatorConfig ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe' cfg.package "nitro-enclaves-allocator";
      };
    };
  };
}
