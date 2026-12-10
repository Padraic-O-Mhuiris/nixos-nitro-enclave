# An enclave image: it prints the measurements its security module holds,
# then runs `program`.
#
# The init is AWS's ready-made one, taken from nitro-cli's source. So are the
# kernel and its NSM module, unless `kernel` names one built from nixpkgs.
# What Nix adds is the root filesystem and the assembly, through
# monzo/aws-nitro-util.
{
  nitro,
  nitro-cli,
  pcrs,
  buildEnv,
  writeShellScriptBin,
  # The image's name, which its file records.
  name,
  # The executable the enclave runs once it has printed its PCRs.
  program,
  # A kernel with the enclave's drivers built in (./kernel.nix), or null for
  # AWS's.
  kernel ? null,
}:
let
  blobs = "${nitro-cli.src}/blobs/x86_64";

  entrypoint = writeShellScriptBin "entrypoint" ''
    ${pcrs}/bin/pcrs
    exec ${program}
  '';

  awsKernel = {
    kernel = "${blobs}/bzImage";
    kernelConfig = "${blobs}/bzImage.config";
    nsmKo = "${blobs}/nsm.ko";
  };

  ownKernel = {
    kernel = "${kernel}/bzImage";
    kernelConfig = kernel.configfile;
    # The module is built into the kernel, and the init skips a missing file.
    nsmKo = null;
  };
in
nitro.buildEif (
  (if kernel == null then awsKernel else ownKernel)
  // {
    inherit name;
    arch = "x86_64";

    # aws-nitro-util's own init is written in Go, and doesn't evaluate against
    # this nixpkgs: it sets CGO_ENABLED twice.
    init = "${blobs}/init";

    copyToRoot = buildEnv {
      name = "${name}-root";
      paths = [ entrypoint ];
      pathsToLink = [ "/bin" ];
    };
    entrypoint = "/bin/entrypoint";
    env = "";
  }
)
