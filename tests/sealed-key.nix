# The second way an enclave gets a key: KMS keeps it sealed, and releases it
# only to an enclave running the image its policy names.
#
# An admin seals a signing key under a mock KMS. The parent keeps the sealed
# key and relays the enclave's request to KMS, as AWS's vsock-proxy would,
# recording what passes through it. The signer boots with --key-from-kms,
# gets the key and signs with it.
#
# The mock checks what KMS checks, but QEMU's attestation documents carry no
# signature, so the KMS that releases the key runs with --unsigned. The last
# subtest shows that a KMS given AWS's root refuses them.
{
  pkgs,
  eif,
  client,
  mockKms,
  awsRoot,
}:
let
  qemu = import ./qemu-enclave.nix { inherit pkgs; };
in
pkgs.testers.runNixOSTest {
  name = "nitro-enclave-sealed-key";

  nodes.host = {
    imports = [ qemu.node ];
    environment.systemPackages = [
      client
      mockKms
      pkgs.openssl
    ];
  };

  testScript = ''
    import json

    with open("${eif}/pcr.json") as f:
        built = json.load(f)

    host.wait_for_unit("multi-user.target")

    # The admin makes a KMS key and seals a signing key under it. The seed
    # stays in /root only so that the test can look for it in the traffic,
    # and work out the public key it should see.
    host.succeed("mkdir -p /var/lib/kms /var/lib/parent")
    host.succeed("mock-kms new-key --out /var/lib/kms/key")
    host.succeed("head -c 32 /dev/urandom > /root/seed")
    host.succeed("mock-kms seal --key /var/lib/kms/key --in /root/seed --out /var/lib/parent/sealed-key")
    seed = host.succeed("od -An -v -tx1 /root/seed | tr -d ' \\n'").strip()
    # An Ed25519 private key in DER is a fixed prefix and the seed.
    public_key = host.succeed(
        "{ printf '\\x30\\x2e\\x02\\x01\\x00\\x30\\x05\\x06\\x03\\x2b\\x65\\x70\\x04\\x22\\x04\\x20'; cat /root/seed; }"
        " | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \\n'"
    ).strip()

    def kms(port, pcr0, trust):
        host.succeed(
            f"systemd-run --unit=kms-{port} mock-kms serve --key /var/lib/kms/key"
            f" --listen 127.0.0.1:{port} --pcr0 {pcr0} {trust}"
        )
        host.wait_for_open_port(port)

    # KMS, whose policy names this image.
    kms(6001, built["PCR0"], "--unsigned")

    # The parent: it hands out the sealed key, and relays to KMS, recording
    # each direction.
    host.succeed(
        "systemd-run --unit=parent-sealed-key"
        " socat VSOCK-LISTEN:7000,fork OPEN:/var/lib/parent/sealed-key,rdonly"
    )
    host.succeed(
        "systemd-run --unit=parent-kms-relay"
        " socat -r /run/to-kms -R /run/from-kms VSOCK-LISTEN:6000,fork TCP:127.0.0.1:6001"
    )

    ${qemu.boot {
      inherit eif;
      ports = [ 5000 ];
    }}
    ${qemu.checkPcrs {
      inherit eif;
      line = "signer: listening";
    }}

    try:
        with subtest("KMS released the sealed key to the measured image"):
            host.succeed("grep -q 'signer: KMS released the signing key' /run/enclave-console.log")
            listening = host.succeed("grep 'signer: listening' /run/enclave-console.log")
            assert public_key in listening, f"the signer holds another key than {public_key}"

        with subtest("the client trusts a signature from the released key"):
            host.succeed(
                "signer-client request --cid 1 --port 5000 --message 'release 1.2.3' --out /tmp/answer"
            )
            pin = " ".join(f"--pcr {i}={built[f'PCR{i}']}" for i in range(3))
            verified = host.succeed(
                f"signer-client verify --response /tmp/answer --message 'release 1.2.3' {pin} --unsigned 2>&1"
            )
            print(verified)
            assert f"signature: by the attested key {public_key}" in verified

        with subtest("the parent relayed the key only as ciphertext"):
            for dump in ("/run/to-kms", "/run/from-kms"):
                traffic = host.succeed(f"od -An -v -tx1 {dump} | tr -d ' \\n'").strip()
                assert traffic, f"nothing passed through {dump}"
                assert seed not in traffic, f"the seed crossed the parent in {dump}"

        with subtest("KMS refuses an image its policy doesn't name"):
            kms(6002, "00" * 48, "--unsigned")
            answer = host.succeed("socat -t 5 - TCP:127.0.0.1:6002 < /run/to-kms")
            print(answer)
            assert "the key policy doesn't name PCR0" in answer

        with subtest("with AWS's root, KMS refuses QEMU's unsigned document"):
            kms(6003, built["PCR0"], "--root ${awsRoot}")
            answer = host.succeed("socat -t 5 - TCP:127.0.0.1:6003 < /run/to-kms")
            print(answer)
            assert "the attestation's certificate isn't a certificate" in answer
    finally:
        print(host.execute("grep '^signer' /run/enclave-console.log")[1])
        print(host.execute("journalctl --no-pager -u kms-6001 -u kms-6002 -u kms-6003")[1])
  '';
}
