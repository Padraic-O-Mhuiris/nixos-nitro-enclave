# The machine for the test this repository can't run: an EC2 instance
# launched with enclaves enabled. The checks build it, and nothing has booted
# it.
{
  modulesPath,
  pkgs,
  hello-eif,
  signer-eif,
  sealed-signer-eif,
  signer-client,
  mock-kms,
  aws-nitro-root,
  ...
}:
{
  imports = [
    "${modulesPath}/virtualisation/amazon-image.nix"
    ../modules/nitro-enclaves.nix
  ];

  # The defaults: two CPUs and 512 MiB. On a four-vCPU x86 instance, two
  # CPUs are the one core the host can give up.
  services.nitro-enclaves.enable = true;

  # The images to start, and the measurements to compare them with.
  environment.etc."nitro_enclaves/hello.eif".source = "${hello-eif}/image.eif";
  environment.etc."nitro_enclaves/hello.pcr.json".source = "${hello-eif}/pcr.json";
  environment.etc."nitro_enclaves/signer.eif".source = "${signer-eif}/image.eif";
  environment.etc."nitro_enclaves/signer.pcr.json".source = "${signer-eif}/pcr.json";
  environment.etc."nitro_enclaves/sealed-signer.eif".source = "${sealed-signer-eif}/image.eif";
  environment.etc."nitro_enclaves/sealed-signer.pcr.json".source = "${sealed-signer-eif}/pcr.json";

  # What the signer's client and the mock KMS need to trust a real enclave:
  # AWS's root. jq reads the PCRs to pin out of the build's pcr.json, and
  # socat plays the parent's two ports for the sealed signer.
  environment.etc."nitro_enclaves/aws-root.pem".source = aws-nitro-root;
  environment.systemPackages = [
    signer-client
    mock-kms
    pkgs.jq
    pkgs.socat
  ];

  system.stateVersion = "26.11";
}
