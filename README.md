# nixos-nitro-enclave

A NixOS machine as the host of AWS Nitro enclaves, an enclave image built reproducibly by Nix, and two proofs of what an enclave is for: a key that exists only inside it, and a key that KMS releases only to the measured image.

No published report shows a NixOS host starting an enclave, and AWS packages the host's tools for Amazon Linux only. This trial shows that everything short of EC2 works, under QEMU's emulation of an enclave. Three things stand between it and production:

- **A run on EC2.** The kernel's driver asking the Nitro hypervisor for an enclave, and AWS's signature on an attestation document, have not run. [The test on EC2](#the-test-on-ec2) lists the steps.
- **A real KMS client in the enclave.** The KMS here is a mock that checks what KMS checks, over its own protocol.
- **A plan for updates.** A key policy names the image's measurements, so every new image needs the policy changed.

![The operator runs nitro-cli on the NixOS host. nitro-cli and the allocator drive the kernel's nitro_enclaves driver, which asks the Nitro hypervisor to start the enclave. The hypervisor boots and measures the enclave, which answers with a heartbeat and runs the signer. signer-client on the host sends the signer a message and a nonce; the signer asks its security module for an attestation of its key, whose documents AWS's Nitro PKI signs. Green arrows ran on a NixOS VM, blue ones under QEMU, and orange ones need EC2 and haven't run.](docs/diagrams/context.svg)

## What the trial shows

| Question | Result | Where |
|---|---|---|
| Do AWS's host tools build on nixpkgs? | Yes: `nitro-cli` 1.5.4, `vsock-proxy` and the allocator | `pkgs/nitro-cli` |
| Can NixOS be set up as AWS's RPM sets up Amazon Linux? | Yes, as far as a VM shows. The driver and the vsock transport load, the allocator takes two CPUs and 256 MiB of hugepages from the host, and a member of `ne` runs `nitro-cli`. The module doesn't run `vsock-proxy` as a service, as the RPM can | `modules/`, `tests/host.nix` |
| Can Nix build an enclave image against this nixpkgs? | Yes, with monzo/aws-nitro-util and AWS's ready-made init | `enclave/image.nix` |
| Can the enclave's kernel come from nixpkgs? | Yes: Linux 6.18.56 with the enclave's drivers built in, in place of AWS's 4.14.256 of January 2022 | `enclave/kernel.nix` |
| Do two builds give the same image? | Yes, on one machine: every derivation of the four images, and the kernel, rebuilt bit for bit. A second machine hasn't been tried | `nix build --rebuild` |
| Does AWS's `nitro-cli` read the images, and predict the build's PCRs? | Yes, for all four, with `nitro-cli describe-eif` | `tests/describe-eif.nix` |
| Does the image boot, and measure to the build's PCRs? | Yes, on either kernel, under QEMU's emulation of an enclave on a NixOS VM | `tests/emulated.nix` |
| Does a key born in the enclave sign, and does a client trust only that? | Yes, under QEMU. The client accepts the signer's signature, and refuses a changed message, another image's PCRs, a replayed answer, and QEMU's unsigned document once given AWS's root | `signer/`, `tests/signing.nix` |
| Does KMS release a sealed key only to the measured image? | Yes, with a mock KMS under QEMU. The enclave gets the admin's key and signs with it, the key never crosses the parent, and KMS refuses the same request under another image's PCR0 or AWS's root | `signer/src/bin/mock-kms.rs`, `tests/sealed-key.nix` |
| Is the attestation document signed by AWS? | Not run: QEMU's documents carry no signature | `--root`, of `signer-client verify` and `mock-kms serve` |
| Does a NixOS host start an enclave on EC2? | Not run | `hosts/ec2.nix` |

nixpkgs is nixos-unstable of 16 October 2026, with kernel 6.18.56 and QEMU 11.1.2.

## How it compares

- **AWS's path** is Amazon Linux 2023 on the host, with `dnf install aws-nitro-enclaves-cli`, and images built from Docker images by `nitro-cli build-enclave`. That needs a Docker daemon, and it timestamps the image file, so two builds differ.
- **monzo/aws-nitro-util** builds images reproducibly with Nix, and has nothing for the host. This repository builds its images with it.
- **Other projects** that build images with Nix run them from Amazon Linux or from a container, or test them under QEMU on NixOS, as ArkLabs' `enclave` does.

What is new here is the host: a NixOS module and a `nitro-cli` package. So is putting the pieces together with a kernel from nixpkgs and checks that run end to end.

## Use it

From another flake, import the module into a host's configuration:

```nix
{
  inputs.nixos-nitro-enclave.url = "github:Padraic-O-Mhuiris/nixos-nitro-enclave";

  outputs = { nixpkgs, nixos-nitro-enclave, ... }: {
    nixosConfigurations.host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        nixos-nitro-enclave.nixosModules.default
        {
          services.nitro-enclaves = {
            enable = true;
            memoryMib = 1024;
          };
          users.users.alice.extraGroups = [ "ne" ];
        }
      ];
    };
  };
}
```

| Option of `services.nitro-enclaves` | Default | What it sets |
|---|---|---|
| `enable` | `false` | The driver and the vsock transport, the allocator at boot, group `ne` with a udev rule, and `nitro-cli`'s two directories |
| `package` | this flake's `nitro-cli` | The package with `nitro-cli`, `vsock-proxy` and the allocator |
| `memoryMib` | `512` | Memory taken from the host as hugepages for enclaves. An enclave needs at least four times its image's size |
| `cpuCount` | `2` | CPUs taken from the host. On x86 they are whole cores, never CPU 0's |
| `cpuPool` | `null` | The CPUs to take, as a kernel CPU list, in place of `cpuCount` |

To build an image around a program of your own:

```nix
nixos-nitro-enclave.lib.x86_64-linux.enclaveImage {
  name = "app";
  program = "${app}/bin/app";
  # Optional: the kernel from nixpkgs, in place of AWS's.
  kernel = nixos-nitro-enclave.packages.x86_64-linux.enclave-kernel;
}
```

The result holds `image.eif` and `pcr.json`. The image prints its PCRs on its console, then runs the program.

## Caveats

- **Attestation proves which code holds a key, not who asked it to sign.** The signer signs whatever reaches its vsock port, and any process on the host can reach it. A real service decides inside the enclave what it will sign, for instance only what approvers have signed.
- **The host can't read the enclave, but it can starve it.** It carries every byte, so it can delay, drop or replay them. The client's nonce stops a replayed answer. Nothing stops the host refusing service.
- **Debug mode gives up the guarantees.** Its console is readable, and its PCRs are zeros. A client or a policy that pins real PCRs refuses it; nothing should ever pin zeros.
- **A policy on PCR0 binds a key to one image.** Every new kernel, program or dependency changes PCR0, so an update means changing the policy, or sealing the key again.
- **The mock KMS has no access control.** Anyone who reaches its port may ask; real KMS checks IAM first. It is for tests only.
- **Trust rests on AWS:** the Nitro hypervisor, which isolates and measures the enclave, and its PKI, which signs the documents.

## Run the checks

The checks need an x86_64 Linux machine whose Nix has the `kvm` and `nixos-test` system features, and nested virtualisation, because the enclave is a VM inside a test VM.

1. Run `nix flake check -L`.

   It builds the tools, four images and the EC2 host's system, has `nitro-cli` describe each image, and runs five NixOS VM tests. It ends with `all checks passed!`. The log of `emulated` holds the enclave's console, and three pairs of lines such as `PCR0 built …` and `PCR0 measured …`. The logs of `signing` and `sealed-key` hold what `signer-client verify` and `mock-kms` printed for each case, ending in `verified`, `released` or `refused: …`.

   The first run builds a kernel, which took 25 minutes on 32 threads.

2. To see that an image is reproducible, run `nix build .#signer-eif --rebuild`.

   It assembles the image again and compares the two. It prints `checking outputs of …`, and an error only when they differ. `nix build .#enclave-kernel --rebuild` does the same for the kernel, and takes as long as building it.

## What the checks can't show

- **The host starting an enclave.** The driver's device, `/dev/nitro_enclaves`, exists only on an EC2 instance launched with enclaves enabled. `tests/host.nix` ends where `nitro-cli run-enclave` fails to open it.
- **The Nitro hypervisor's measurements.** Under QEMU the values come from QEMU's reading of the image file. They agree with AWS's `eif_build` and with `nitro-cli describe-eif`, but the hypervisor computes its own.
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

   The last command prints `attestation: signed by a certificate that chains to /etc/nitro_enclaves/aws-root.pem`, then a line for the nonce and each PCR, and ends with `verified`. Verify straight after the request: the document's certificate is short-lived.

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

If step 5 prints `hello from the enclave`, a NixOS host can start an enclave. If step 7 ends with `verified`, a key that only that image can hold signed the message. If step 8 releases the key, an AWS-signed attestation passed the mock's checks.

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
