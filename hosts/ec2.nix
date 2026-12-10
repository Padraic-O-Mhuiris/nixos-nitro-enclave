# The machine for the test this repository can't run: an EC2 instance
# launched with enclaves enabled. The checks build it, and nothing has booted
# it.
{ modulesPath, hello-eif, ... }:
{
  imports = [
    "${modulesPath}/virtualisation/amazon-image.nix"
    ../modules/nitro-enclaves.nix
  ];

  # The defaults: two CPUs and 512 MiB. On a four-vCPU x86 instance, two
  # CPUs are the one core the host can give up.
  services.nitro-enclaves.enable = true;

  # The image to start, and the measurements to compare it with.
  environment.etc."nitro_enclaves/hello.eif".source = "${hello-eif}/image.eif";
  environment.etc."nitro_enclaves/hello.pcr.json".source = "${hello-eif}/pcr.json";

  system.stateVersion = "26.11";
}
