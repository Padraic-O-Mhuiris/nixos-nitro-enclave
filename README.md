# nixos-nitro-enclave

A trial of two things: a NixOS machine as the host of AWS Nitro enclaves, and an enclave image built by Nix. Its last two checks are the enclave's purpose in miniature. A key that exists only inside the enclave signs a message, and a client trusts the signature because an attestation document ties the key to the image. Then a mock of AWS KMS releases a sealed key to that image and to no other.

It exists because no published report shows a NixOS host starting an enclave, and AWS packages the host's tools for Amazon Linux only. Everything short of EC2 works. Two steps need EC2 and haven't run: the kernel's driver asking the Nitro hypervisor for an enclave, and AWS's signature on the attestation document.

## What the trial shows

| Question | Result | Where |
|---|---|---|
| Do AWS's host tools build on nixpkgs? | Yes: `nitro-cli` 1.5.4, `vsock-proxy` and the allocator | `pkgs/nitro-cli` |
| Can NixOS be set up as AWS's RPM sets up Amazon Linux? | Yes, as far as a VM shows. The driver loads, the allocator takes two CPUs and 256 MiB of hugepages from the host, and a member of `ne` runs `nitro-cli` | `modules/`, `tests/host.nix` |
| Can Nix build an enclave image against this nixpkgs? | Yes, with monzo/aws-nitro-util and AWS's ready-made init | `enclave/image.nix` |
| Can the enclave's kernel come from nixpkgs? | Yes: Linux 6.18.56 with the enclave's drivers built in, in place of AWS's 4.14.256 of January 2022 | `enclave/kernel.nix` |
| Do two builds give the same image? | Yes. All thirteen derivations that assemble it rebuilt bit for bit, and so did the kernel from nixpkgs | `nix build --rebuild` |
| Does the image boot? | Yes, on either kernel, under QEMU's emulation of an enclave, on a NixOS VM | `tests/emulated.nix` |
| Does the enclave measure to the values the build printed? | Yes, under QEMU: PCR0 to PCR2 match `pcr.json` on either kernel | `tests/emulated.nix` |
| Does a key born in the enclave sign, and does the client trust only that? | Yes, under QEMU. The client accepts the signer's signature, and refuses a changed message, another image's PCRs, a replayed answer, and QEMU's unsigned document once given AWS's root | `signer/`, `tests/signing.nix` |
| Does KMS release a sealed key only to the measured image? | Yes, with a mock KMS under QEMU. The enclave gets the admin's key and signs with it, the seed never crosses the parent, and KMS refuses the same request under another image's PCR0 or AWS's root | `signer/src/bin/mock-kms.rs`, `tests/sealed-key.nix` |
| Is the attestation document signed by AWS? | Not run: QEMU's documents carry no signature | `--root`, of `signer-client verify` and `mock-kms serve` |
| Does a NixOS host start an enclave on EC2? | Not run | `hosts/ec2.nix` |

nixpkgs is nixos-unstable of 16 October 2026, with kernel 6.18.56 and QEMU 11.1.2.

![The operator runs nitro-cli on the NixOS host. nitro-cli and the allocator drive the kernel's nitro_enclaves driver, which asks the Nitro hypervisor to start the enclave. The hypervisor boots and measures the enclave, which answers with a heartbeat and runs the signer. signer-client on the host sends the signer a message and a nonce; the signer asks its security module for an attestation of its key, whose documents AWS's Nitro PKI signs. Green arrows ran on a NixOS VM, blue ones under QEMU, and orange ones need EC2 and haven't run.](docs/diagrams/context.svg)

[docs/architecture.md](docs/architecture.md) explains the parts: how a host starts an enclave, what an image's measurements cover, how the signer earns the client's trust, and what the emulated checks stand in for.

## Run the checks

The checks need an x86_64 Linux machine whose Nix has the `kvm` and `nixos-test` system features, and nested virtualisation, because the enclave is a VM inside a test VM.

1. Run `nix flake check -L`.

   It builds the tools, four images and the EC2 host's system, and runs five NixOS VM tests. It ends with `all checks passed!`. The log of `emulated` holds the enclave's console, and three pairs of lines such as `PCR0 built …` and `PCR0 measured …`. The logs of `signing` and `sealed-key` hold what `signer-client verify` and `mock-kms` printed for each case, ending in `verified`, `released` or `refused: …`.

   The first run builds a kernel, which took 25 minutes on 32 threads.

2. To see that the image is reproducible, run `nix build .#hello-eif --rebuild`.

   It assembles the image again and compares the two. It prints `checking outputs of …`, and an error only when they differ. `nix build .#enclave-kernel --rebuild` does the same for the kernel, and takes as long as building it.

## What the checks can't show

- **The host starting an enclave.** The driver's device, `/dev/nitro_enclaves`, exists only on an EC2 instance launched with enclaves enabled. `tests/host.nix` ends where `nitro-cli run-enclave` fails to open it.
- **The Nitro hypervisor's measurements.** Under QEMU the values come from QEMU's reading of the image file. They agree with AWS's `eif_build`, which makes two implementations. The hypervisor is the third.
- **AWS's signature on the attestation document.** QEMU fills the document's certificate and signature with zeros, so the client and the mock KMS run with `--unsigned`. The tests show only that each refuses such a document once it is given AWS's root. Nothing here shows a document that passes that check.
- **AWS KMS itself.** The mock checks what KMS's Decrypt with a Recipient checks, the attestation and PCR0, and answers the same way, encrypted to the enclave's RSA key. It differs in transport and format: frames over TCP where KMS takes signed HTTPS calls, a sealed key under a key in a file, and bare RSA-OAEP where KMS answers in CMS. The signer speaks only the mock's protocol.

## The test on EC2

These steps haven't run. They come from AWS's documentation and from this repository's module.

1. Launch an instance from a NixOS image, with enclaves enabled.

   The NixOS project lists its images at <https://nixos.github.io/amis/>. Use an x86 type with four vCPUs, such as `m6a.xlarge`, and pass `--enclave-options Enabled=true` to `aws ec2 run-instances`. Enclaves can't be enabled later without stopping the instance.

2. From this repository, switch the instance to the trial's system:

   ```sh
   nixos-rebuild switch --flake .#ec2-host --target-host root@<address>
   ```

3. Reboot the instance, so that the driver loads and the allocator runs as they will on every boot.

4. On the instance, check the host's side:

   ```sh
   systemctl status nitro-enclaves-allocator
   ls -l /dev/nitro_enclaves
   ```

   The allocator's last line reads `Successfully allocated Nitro Enclaves resources: 512 MiB, 2 CPUs`, and the device belongs to group `ne`.

5. Start the image in debug mode and read its console:

   ```sh
   nitro-cli run-enclave --eif-path /etc/nitro_enclaves/hello.eif --cpu-count 2 --memory 512 --debug-mode
   nitro-cli console --enclave-name hello
   ```

   The console shows three `PCR` lines and then `hello from the enclave` every two seconds. In debug mode the measurements are zeros.

6. Stop it, start it again without `--debug-mode`, and compare its measurements with the build's:

   ```sh
   nitro-cli terminate-enclave --enclave-name hello
   nitro-cli run-enclave --eif-path /etc/nitro_enclaves/hello.eif --cpu-count 2 --memory 512
   nitro-cli describe-enclaves
   cat /etc/nitro_enclaves/hello.pcr.json
   ```

   `Measurements` in the first output equals the second file.

7. Stop it, start the signer, and have the client check a signature against AWS's root:

   ```sh
   nitro-cli terminate-enclave --enclave-name hello
   nitro-cli run-enclave --eif-path /etc/nitro_enclaves/signer.eif --cpu-count 2 --memory 512 --enclave-cid 16
   signer-client request --cid 16 --message 'release 1.2.3' --out /tmp/answer
   signer-client verify --response /tmp/answer --message 'release 1.2.3' --root /etc/nitro_enclaves/aws-root.pem \
     --pcr 0=$(jq -r .PCR0 /etc/nitro_enclaves/signer.pcr.json) \
     --pcr 1=$(jq -r .PCR1 /etc/nitro_enclaves/signer.pcr.json) \
     --pcr 2=$(jq -r .PCR2 /etc/nitro_enclaves/signer.pcr.json)
   ```

   The last command prints `attestation: signed by a certificate that chains to /etc/nitro_enclaves/aws-root.pem`, then a line for the nonce and each PCR, and ends with `verified`.

8. Stop it, seal a key under the mock KMS, play the parent's two ports, and start the sealed signer:

   ```sh
   nitro-cli terminate-enclave --enclave-name signer
   mkdir -p /var/lib/kms /var/lib/parent
   mock-kms new-key --out /var/lib/kms/key
   head -c 32 /dev/urandom > /root/seed
   mock-kms seal --key /var/lib/kms/key --in /root/seed --out /var/lib/parent/sealed-key
   shred -u /root/seed
   systemd-run --unit=kms mock-kms serve --key /var/lib/kms/key --listen 127.0.0.1:6001 \
     --pcr0 "$(jq -r .PCR0 /etc/nitro_enclaves/sealed-signer.pcr.json)" --root /etc/nitro_enclaves/aws-root.pem
   systemd-run --unit=parent-sealed-key socat VSOCK-LISTEN:7000,fork OPEN:/var/lib/parent/sealed-key,rdonly
   systemd-run --unit=parent-kms-relay socat VSOCK-LISTEN:6000,fork TCP:127.0.0.1:6001
   nitro-cli run-enclave --eif-path /etc/nitro_enclaves/sealed-signer.eif --cpu-count 2 --memory 512 --enclave-cid 16
   journalctl -u kms
   ```

   The journal ends with `mock-kms: released the key, encrypted to the enclave`: the mock checked a genuine attestation against AWS's root. Step 7's request and verify, with `sealed-signer.pcr.json`, then end with `verified`, and print the same public key after every restart of the enclave.

If step 5 prints `hello from the enclave`, a NixOS host can start an enclave. If step 7 ends with `verified`, a key that only that image can hold signed the message. If step 8 releases the key, an AWS-signed attestation passed the mock's checks; what remains for real use is a KMS client in the enclave, speaking signed HTTPS through `vsock-proxy`.

## What came up

- **The allocator calls `lscpu`.** With a CPU count it picks whole cores through `lscpu`, which the first package left off its path. The VM test found it.
- **aws-nitro-util's init doesn't evaluate here.** Its flake pins nixpkgs of March 2024. Following this nixpkgs, its Go init fails because `CGO_ENABLED` is set twice. Passing an init in avoids it, and the rest of the flake works.
- **AWS's ready-made kernel is 4.14.256,** built in January 2022. The image boots with it. It also boots on Linux 6.18.56 from nixpkgs, where the NSM driver is built in and AWS's init skips the missing `nsm.ko`. The change of kernel moved PCR1 and left PCR2 alone.
- **`nitro-cli` needs its log directory for everything,** even to list enclaves. The module creates it, with the group's rights.
- **The kernel logs `No CPUs available in CPU pool` when the allocator starts.** The allocator empties the pool before it fills it, and the reservation succeeds [inference].
- **QEMU's vsock forwarder drops a connection whose client writes first.** In both runs where the client sent its request as soon as it connected, `vhost-device-vsock` closed the connection before the request reached the enclave. The signer now greets each connection first, and the client waits for the greeting. Four runs passed after the change.

## Read next

[docs/architecture.md](docs/architecture.md) has the flows, the invariants and a map of the code.

## Licence

MIT: see [LICENSE](LICENSE). It covers this repository's own files. What the build fetches keeps its own licence, such as AWS's tools and init under Apache 2.0 and the Linux kernel under GPL 2.0.
