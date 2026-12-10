# The enclave's purpose, end to end: a key born inside the enclave signs a
# message, and a client trusts the signature only because an attestation
# document binds that key to the image's measurements.
#
# QEMU's security module doesn't sign its attestation documents, so the
# client runs with --unsigned here, and the one step only EC2 can show is
# AWS's signature on the document. The last subtest shows that the client
# refuses QEMU's documents once it is asked for AWS's root.
{
  pkgs,
  eif,
  client,
  awsRoot,
}:
let
  qemu = import ./qemu-enclave.nix { inherit pkgs; };
  port = 5000;
in
pkgs.testers.runNixOSTest {
  name = "nitro-enclave-signing";

  nodes.host = {
    imports = [ qemu.node ];
    environment.systemPackages = [ client ];
  };

  testScript = ''
    ${qemu.boot {
      inherit eif;
      ports = [ port ];
    }}
    ${qemu.checkPcrs {
      inherit eif;
      line = "signer: listening";
    }}

    # The measurements a client would pin: what the build printed.
    pin = " ".join(f"--pcr {i}={built[f'PCR{i}']}" for i in range(3))
    other_image = "--pcr 0=" + "00" * 48

    def request(message, out):
        printed = host.succeed(
            f"signer-client request --cid 1 --port ${toString port} --message '{message}' --out {out}"
        )
        return printed.split()[1]

    def verify(response, message, trust="--unsigned", extra=""):
        return f"signer-client verify --response {response} --message '{message}' {pin} {trust} {extra} 2>&1"

    try:
        with subtest("the enclave signs, and the client trusts the signature"):
            request("release 1.2.3", "/tmp/first")
            print(host.succeed(verify("/tmp/first", "release 1.2.3")))

        with subtest("a changed message is refused"):
            print(host.fail(verify("/tmp/first", "release 1.2.4")))

        with subtest("another image's signature is refused"):
            print(host.fail(f"signer-client verify --response /tmp/first --message 'release 1.2.3' {other_image} --unsigned 2>&1"))

        with subtest("an answer to an earlier request is refused"):
            nonce = request("release 1.2.3", "/tmp/second")
            print(host.fail(verify("/tmp/first", "release 1.2.3", extra=f"--nonce {nonce}")))

        with subtest("with AWS's root, QEMU's unsigned document is refused"):
            print(host.fail(verify("/tmp/first", "release 1.2.3", trust="--root ${awsRoot}")))

        with subtest("the signer stays up between requests"):
            host.succeed("grep -c 'signer: signed' /run/enclave-console.log | grep -qx 2")
    finally:
        print(host.execute("grep '^signer' /run/enclave-console.log")[1])
        print(host.execute("journalctl --no-pager -u enclave-vsock")[1])
  '';
}
