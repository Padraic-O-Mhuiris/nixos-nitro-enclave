# The smallest enclave image that says something about itself: it prints the
# measurements its security module holds, then one line every two seconds.
#
# The kernel, the init and the NSM module are AWS's ready-made ones, taken
# from nitro-cli's source. What Nix adds is the root filesystem and the
# assembly, through monzo/aws-nitro-util.
{
  nitro,
  nitro-cli,
  pcrs,
  buildEnv,
  busybox,
  writeShellScriptBin,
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
in
nitro.buildEif {
  name = "hello";
  arch = "x86_64";

  kernel = "${blobs}/bzImage";
  kernelConfig = "${blobs}/bzImage.config";
  nsmKo = "${blobs}/nsm.ko";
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
