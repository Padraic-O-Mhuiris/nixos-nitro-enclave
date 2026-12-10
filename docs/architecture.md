# Architecture

The drawings are Excalidraw scenes. Each `.svg` in `docs/diagrams/` has its `.excalidraw` source beside it, which <https://excalidraw.com> opens.

## Overview

An AWS Nitro enclave is a small virtual machine that the Nitro hypervisor splits off an EC2 instance, its host. The enclave has no disk, no shell and no network; its only channel is a vsock to the host. This repository holds the two things someone must bring: what the host needs to start an enclave, and the image the enclave boots. One image, the signer, shows what an enclave is for: a key that nothing outside it can use, and a proof of which code holds it.

Four parties sit outside: the operator who starts enclaves, the hypervisor, AWS's Nitro PKI, which signs every attestation document a real enclave produces, and whoever relies on the enclave, here `signer-client`.

![The operator runs nitro-cli on the NixOS host. nitro-cli and the allocator drive the kernel's nitro_enclaves driver, which asks the Nitro hypervisor to start the enclave. The hypervisor boots and measures the enclave's kernel and init, which answer nitro-cli with a heartbeat over vsock and run the signer. signer-client sends the signer a message and a nonce over vsock. The signer asks the security module for an attestation of its key, and AWS's Nitro PKI signs the security module's documents.](diagrams/context.svg)

The colours say how far the trial got. Green arrows ran on a NixOS VM. Blue ones ran with QEMU in the hypervisor's place. Orange ones need EC2, and haven't run.

## How it works

### A host starts an enclave

The host prepares once at boot, and then every enclave is one `nitro-cli` process that talks to the kernel's driver.

![At boot, systemd loads the nitro_enclaves driver and starts the allocator, which sets the driver's CPU pool and reserves hugepages. When the operator runs nitro-cli run-enclave, nitro-cli creates an enclave through the driver, adds CPUs and hugepages, loads the image and starts it. The driver asks the Nitro hypervisor, which boots the kernel and ramdisks and sets the PCRs. The enclave's init sends a heartbeat to nitro-cli on vsock port 9000, gets it back, and runs the entrypoint.](diagrams/start.svg)

- The enclave's CPUs and memory come out of the host. The allocator takes whole cores offline, never CPU 0's, and sets the memory aside as hugepages. An enclave can't ask for more than was reserved.
- The driver's device, `/dev/nitro_enclaves`, appears only on an instance launched with enclaves enabled. `tests/host.nix` runs everything above the driver's call to the hypervisor on a NixOS VM, and ends where `nitro-cli` fails to open the device.

`modules/nitro-enclaves.nix` is the boot half: it loads the driver, runs the allocator from its options, and gives group `ne` the device and the two directories `nitro-cli` writes to.

### An image and its measurements

An image is a kernel, its command line and two ramdisks in one file. Building it also gives three hashes, PCR0 to PCR2, which are what the hypervisor will report for an enclave that boots it.

![The kernel, the kernel command line, and a bootstrap ramdisk made of the init, and nsm.ko with AWS's kernel, are measured into PCR1. A user ramdisk made of the root filesystem, which holds pcrs and the program, and of the entrypoint and environment, is measured into PCR2. eif_build assembles them into image.eif and writes pcr.json. PCR0 measures the whole image.](diagrams/image.svg)

- A KMS key policy or a client pins these values, so they must not change between two builds of the same source. On one machine, every derivation of the four images rebuilds bit for bit, the kernel from nixpkgs included. A build on a second machine hasn't been compared.
- `nitro-cli describe-eif`, AWS's own prediction of what the hypervisor will report, computes the same three values for each image (`tests/describe-eif.nix`).
- The split matters at an update. A new kernel moves PCR1 and PCR0 and leaves PCR2 alone, which the two hello images here show.
- `enclave/image.nix` builds every image through monzo/aws-nitro-util, around one program: `hello`, or the signer. The flake exports it as `lib.x86_64-linux.enclaveImage`. The entrypoint prints the PCRs, then runs the program. The init is AWS's ready-made one. The kernel is AWS's, or `enclave/kernel.nix`, where the enclave's drivers are built in.

### The signer earns a client's trust

The signer makes its key in memory at boot, so the key exists only in that enclave. A client trusts a signature from it only when an attestation document ties the key to an image the client knows.

![signer-client connects to the signer on vsock port 5000, and the signer greets it. The client sends a nonce and a message. The signer asks the security module for an attestation of its public key and the nonce, gets back a document with the PCRs, the public key and the nonce, signs the message, and returns the document and the signature. The client checks that AWS's root signed the document, which only EC2 can show, that the nonce and the PCRs are the ones it expects, and that the attested key signed the message.](diagrams/signing.svg)

Each check stops one attack:

| Check | Refuses | Tested |
|---|---|---|
| The document chains to AWS's root | A document the host made up, with a key the host holds | Only that QEMU's unsigned document is refused |
| The nonce is this request's | An old answer replayed by the host | Yes |
| The PCRs are the pinned ones | A signer built from other code, which could leak its key | Yes |
| The attested key verifies the message | A signature from any other key, or over another message | Yes |

On EC2 the first check carries the rest: without AWS's signature, the host could write any PCRs and key into a document. Under QEMU it can't run, so the signing test proves the protocol and the client's refusals, but not that a document is genuine.

The signer speaks first on each connection. That tells the client it reached the signer, and works around QEMU's vsock forwarder, which drops a connection whose client writes before the enclave accepts it.

### KMS releases a sealed key to the measured image

A key made at boot dies with the enclave. A key that must survive restarts, or that someone else issued, such as an API token, is sealed under a KMS key instead. KMS opens it only for an enclave whose attestation its key policy names, and encrypts the answer to a key that exists only in that enclave.

![An admin seals a signing key under the KMS key and gives the sealed key to the parent. At boot the signer fetches it from the parent's port 7000, makes a throwaway RSA key pair, and gets an attestation document carrying the RSA public key. It sends Decrypt, the sealed key and the document to the parent's port 6000, which relays them to mock-kms. KMS checks AWS's signature and whether its key policy names PCR0, and answers with the signing key encrypted to the RSA key. The parent relays the answer, which it can't open, and the signer decrypts it and signs with it.](diagrams/sealed-key.svg)

- **The parent holds everything but the key.** It keeps the sealed key and relays both directions, and the test records that relay: the key's bytes never appear in it.
- **The policy is the gate.** The same request, sent to a KMS whose policy names another PCR0, is refused. So is a document QEMU made, once KMS is given AWS's root.
- **Every boot of the image gets the same key,** and no other image gets it. Changing the image changes PCR0, so an update means changing the policy, the key ceremony of a real deployment.

`signer/src/bin/mock-kms.rs` stands in for KMS:

| | AWS KMS | mock-kms |
|---|---|---|
| Request | Signed HTTPS call to `Decrypt`, with a `Recipient` | Three frames over TCP |
| Who may ask | IAM, then the key policy | Anyone who reaches the port |
| Policy on the image | `kms:RecipientAttestation:ImageSha384`, or any PCR | PCR0 |
| Checks the document's signature | Always | Unless `--unsigned` |
| Sealed key | KMS ciphertext blob | AES-256-GCM under a key in a file |
| Answer | `CiphertextForRecipient`: CMS EnvelopedData to the RSA key | Bare RSA-OAEP-SHA-256 to the RSA key |

The signer speaks only the mock's protocol. A real deployment needs a KMS client in the enclave that signs its calls with the instance role's credentials and talks HTTPS through `vsock-proxy`.

### The checks that stand in for EC2

`tests/emulated.nix`, `tests/signing.nix` and `tests/sealed-key.nix` boot an image without EC2, through `tests/qemu-enclave.nix`. The first compares what the enclave measures with what the build printed. The second runs `signer-client` against the signer, and the third adds the mock KMS and the parent's two ports, played by `socat`.

![The test boots image.eif in QEMU's nitro-enclave machine on a NixOS test VM. QEMU boots the enclave's kernel and init and sets the PCRs. The init's heartbeat goes through vhost-device-vsock to socat on port 9000. The enclave runs pcrs and then hello, whose lines reach a console log. The test script reads the log and compares it with pcr.json.](diagrams/emulated.svg)

| On EC2 | In the checks |
|---|---|
| The Nitro hypervisor, and its security module | QEMU's `nitro-enclave` machine |
| The vsock between host and enclave | `vhost-device-vsock`, onto the VM's loopback vsock, CID 1 |
| `nitro-cli` answering the heartbeat | `socat` on port 9000 |
| The kernel's driver | Nothing: QEMU starts the enclave itself |
| AWS's signature on attestation documents | Nothing: QEMU fills the certificate and the signature with zeros |

QEMU computes the PCRs from the image file with its own code, so a match means it and AWS's `eif_build` agree. It says nothing about the hypervisor.

## Invariants

- **Every input of an image has a hash.** nixpkgs, aws-nitro-util and the crates come from lock files, and AWS's source and root certificate from fixed-output fetches. Nothing is downloaded while an image builds.
- **Two builds of an image are meant to be identical.** Nix builds each part in a sandbox from those inputs, and every part rebuilt bit for bit on the machine that checked it. That `pcr.json` follows from the lock files alone on any machine is the aim, not yet a result.
- **An enclave loads no code after boot.** The command line says `nomodules`. The one module, `nsm.ko`, comes from the measured bootstrap ramdisk, and only with AWS's kernel.
- **The signer's private key never leaves the enclave.** It is made in memory at boot, or comes from KMS encrypted to a throwaway key the enclave made. Nothing writes it out.
- **The client and KMS trust nothing that passes through the host.** The client takes the PCRs to expect from its caller, the nonce from itself, and the key only from the attestation document. KMS takes the image from the document and the key to encrypt to from the document.
- **The enclave image holds the signer, not its clients.** `signer-client` and `mock-kms` are built from the same crate as separate packages, and stay out of the image. The signer links OpenSSL, for the RSA key it receives KMS's answer with.
- **CPU 0 and its siblings stay with the host.** The allocator picks whole cores from the rest.
- **Only root and group `ne` start enclaves.** The device is `0660 root:ne`.
- **The checks start no real enclave.** Whatever a check says about the hypervisor or AWS's signature comes from QEMU.

## Code map

| Path | Holds |
|---|---|
| `pkgs/nitro-cli/` | The package of `nitro-cli`, `vsock-proxy` and `nitro-enclaves-allocator` |
| `pkgs/aws-nitro-root.nix` | AWS's Nitro root certificate, checked against AWS's published fingerprint |
| `modules/nitro-enclaves.nix` | The NixOS module for a host, `services.nitro-enclaves` |
| `enclave/image.nix` | Builds an enclave image around one program |
| `enclave/hello.nix` | The hello program |
| `enclave/kernel.nix` | The enclave's kernel, from nixpkgs |
| `enclave/pcrs/` | The program that prints the enclave's measurements |
| `signer/src/lib.rs` | The ports and frames, shared by the signer and the tools outside it |
| `signer/src/attestation.rs` | Reading an attestation document and checking its signature, for the tools outside |
| `signer/src/bin/signer.rs` | The signer, which runs in the enclave |
| `signer/src/bin/signer-client.rs` | The client: `request` and `verify` |
| `signer/src/bin/mock-kms.rs` | The mock KMS: `new-key`, `seal`, `serve` |
| `tests/host.nix` | The host module on a NixOS VM |
| `tests/describe-eif.nix` | `nitro-cli describe-eif` against each image's `pcr.json` |
| `tests/qemu-enclave.nix` | What a test needs to boot an image under QEMU |
| `tests/emulated.nix` | The hello image, and its PCRs |
| `tests/signing.nix` | The signer and the client's checks |
| `tests/sealed-key.nix` | The sealed signer, the mock KMS and the parent's relay |
| `hosts/ec2.nix` | The system for the test on EC2 |
| `docs/diagrams/` | The drawings, as Excalidraw scenes and SVGs |

## Boundaries

| Interface | Between | Defined in |
|---|---|---|
| ioctls on `/dev/nitro_enclaves` | `nitro-cli` and the kernel | Linux, `include/uapi/linux/nitro_enclaves.h` |
| `/etc/nitro_enclaves/allocator.yaml` | The module and AWS's allocator script | `modules/nitro-enclaves.nix` writes it |
| The heartbeat: one byte to CID 3, port 9000 | The enclave's init and `nitro-cli` | AWS's `init.c`, in aws-nitro-enclaves-sdk-bootstrap |
| The image file and its PCRs | The build and the hypervisor | aws-nitro-enclaves-image-format |
| Requests on `/dev/nsm` | A program in the enclave and the security module | aws-nitro-enclaves-nsm-api |
| `PCR<n>: <hex>` lines on the console | An image and `tests/qemu-enclave.nix` | `enclave/pcrs/src/main.rs` prints them |
| Greeting, nonce, message, document, signature on vsock port 5000 | The signer and its client | `signer/src/lib.rs` |
| Sealed key on the parent's vsock port 7000 | The parent and the signer | Sent whole, then the connection closes |
| `Decrypt`, sealed key, document; status, ciphertext, on the parent's port 6000 | The signer and KMS, through the parent | `signer/src/lib.rs` |
| The attestation document: COSE_Sign1 over CBOR, with `pcrs`, `public_key`, `nonce`, `certificate`, `cabundle` | The security module and the client | AWS's Nitro Enclaves guide, "Verifying the root of trust" |
