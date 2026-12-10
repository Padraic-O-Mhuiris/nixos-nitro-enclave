{
  lib,
  rustPlatform,
  fetchFromGitHub,
  makeWrapper,
  pkg-config,
  openssl,
  bash,
  coreutils,
  file,
  gnugrep,
  gnused,
  util-linux,
}:

rustPlatform.buildRustPackage (finalAttrs: {
  pname = "nitro-cli";
  version = "1.5.4";

  src = fetchFromGitHub {
    owner = "aws";
    repo = "aws-nitro-enclaves-cli";
    tag = "v${finalAttrs.version}";
    hash = "sha256-a/R6rWqPMRuqsFiYRgGcZTN7XJp9pzmANSF3wFVSUu8=";
  };

  cargoHash = "sha256-8voKM+MJZwdPZJJUPMZM8E9sGGbmvaSX9Ynb2VUVPEE=";

  nativeBuildInputs = [
    makeWrapper
    pkg-config
  ];
  buildInputs = [
    bash
    openssl
  ];

  # The workspace also holds samples and the image builder's library.
  # A host needs the launcher and the proxy.
  cargoBuildFlags = [
    "--package"
    "aws-nitro-enclaves-cli"
    "--package"
    "vsock-proxy"
  ];

  # The tests start enclaves, which needs the driver of an EC2 instance.
  doCheck = false;

  # The allocator reserves the enclave's CPUs and hugepages. It is a bash
  # script that upstream installs beside the launcher.
  postInstall = ''
    install -Dm755 bootstrap/nitro-enclaves-allocator $out/bin/nitro-enclaves-allocator
    install -Dm644 bootstrap/allocator.yaml $out/share/nitro_enclaves/allocator.yaml
    wrapProgram $out/bin/nitro-enclaves-allocator \
      --prefix PATH : ${
        lib.makeBinPath [
          coreutils
          file
          gnugrep
          gnused
          util-linux
        ]
      }
  '';

  meta = {
    description = "Tools that start and stop AWS Nitro enclaves on their parent instance";
    homepage = "https://github.com/aws/aws-nitro-enclaves-cli";
    changelog = "https://github.com/aws/aws-nitro-enclaves-cli/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.asl20;
    mainProgram = "nitro-cli";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
})
