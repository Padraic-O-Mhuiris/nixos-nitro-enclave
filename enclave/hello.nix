# The smallest enclave image that says something about itself: it prints the
# measurements its security module holds, then one line every two seconds.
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
  busybox,
  writeShellScriptBin,
  # A kernel with the enclave's drivers built in (./kernel.nix), or null for
  # AWS's.
  kernel ? null,
}:
let
  blobs = "${nitro-cli.src}/blobs/x86_64";

  hello = writeShellScriptBin "hello" ''
    export PATH=${busybox}/bin
    ${pcrs}/bin/pcrs
    while true; do
      echo "hello from the enclave"
      sleep 2
    done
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
    name = "hello";
    arch = "x86_64";

    # aws-nitro-util's own init is written in Go, and doesn't evaluate against
    # this nixpkgs: it sets CGO_ENABLED twice.
    init = "${blobs}/init";

    copyToRoot = buildEnv {
      name = "hello-root";
      paths = [ hello ];
      pathsToLink = [ "/bin" ];
    };
    entrypoint = "/bin/hello";
    env = "";
  }
)
