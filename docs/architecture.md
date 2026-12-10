# Architecture

The drawings are Excalidraw scenes. Each `.svg` in `docs/diagrams/` has its `.excalidraw` source beside it, which <https://excalidraw.com> opens.

## Overview

An AWS Nitro enclave is a small virtual machine that the Nitro hypervisor splits off an EC2 instance, its host. The enclave has no disk, no shell and no network; its only channel is a vsock to the host. This repository holds the two things someone must bring: what the host needs to start an enclave, and the image the enclave boots.

Three parties sit outside it: the operator who starts enclaves, the hypervisor, and AWS KMS, which can release a secret to an enclave whose measurements it knows.

![The operator runs nitro-cli on the NixOS host. nitro-cli and the allocator drive the kernel's nitro_enclaves driver, which asks the Nitro hypervisor to start the enclave. The hypervisor boots and measures the enclave's kernel and init, which answer nitro-cli with a heartbeat over vsock and run the application. The application asks the security module for its measurements, and could ask AWS KMS for a secret.](diagrams/context.svg)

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

![The kernel, the kernel command line, and a bootstrap ramdisk made of the init, and nsm.ko with AWS's kernel, are measured into PCR1. A user ramdisk made of the root filesystem with hello and pcrs, and of the entrypoint and environment, is measured into PCR2. eif_build assembles them into image.eif and writes pcr.json. PCR0 measures the whole image.](diagrams/image.svg)

- A KMS key policy names these values, so they must not change between two builds of the same source. Every derivation of the image rebuilds bit for bit, the kernel from nixpkgs included.
- The split matters at an update. A new kernel moves PCR1 and PCR0 and leaves PCR2 alone, which the two images here show.
- `enclave/hello.nix` builds the image through monzo/aws-nitro-util. The init is AWS's ready-made one. The kernel is AWS's, or `enclave/kernel.nix`, where the enclave's drivers are built in.

### The check that stands in for EC2

`tests/emulated.nix` boots an image without EC2, and compares what the enclave measures with what the build printed.

![The test boots image.eif in QEMU's nitro-enclave machine on a NixOS test VM. QEMU boots the enclave's kernel and init and sets the PCRs. The init's heartbeat goes through vhost-device-vsock to socat on port 9000. The enclave runs pcrs and then hello, whose lines reach a console log. The test script reads the log and compares it with pcr.json.](diagrams/emulated.svg)

| On EC2 | In the check |
|---|---|
| The Nitro hypervisor, and its security module | QEMU's `nitro-enclave` machine |
| The vsock between host and enclave | `vhost-device-vsock`, onto the VM's loopback vsock |
| `nitro-cli` answering the heartbeat | `socat` on port 9000 |
| The kernel's driver | Nothing: QEMU starts the enclave itself |

QEMU computes the PCRs from the image file with its own code, so a match means it and AWS's `eif_build` agree. It says nothing about the hypervisor, and QEMU's attestation document isn't signed by AWS.

## Invariants

- **Every input of an image has a hash.** nixpkgs, aws-nitro-util and the crates come from lock files, and AWS's source from a fixed-output fetch. Nothing is downloaded while an image builds.
- **Two builds of an image are identical.** `pcr.json` follows from the lock files alone.
- **An enclave loads no code after boot.** The command line says `nomodules`. The one module, `nsm.ko`, comes from the measured bootstrap ramdisk, and only with AWS's kernel.
- **CPU 0 and its siblings stay with the host.** The allocator picks whole cores from the rest.
- **Only root and group `ne` start enclaves.** The device is `0660 root:ne`.
- **The checks start no real enclave.** Whatever a check says about the hypervisor comes from QEMU.

## Code map

| Path | Holds |
|---|---|
| `pkgs/nitro-cli/` | The package of `nitro-cli`, `vsock-proxy` and `nitro-enclaves-allocator` |
| `modules/nitro-enclaves.nix` | The NixOS module for a host, `services.nitro-enclaves` |
| `enclave/hello.nix` | The enclave image |
| `enclave/kernel.nix` | The enclave's kernel, from nixpkgs |
| `enclave/pcrs/` | The program that prints the enclave's measurements |
| `tests/host.nix` | The host module on a NixOS VM |
| `tests/emulated.nix` | An image under QEMU's `nitro-enclave` machine |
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
| `PCR<n>: <hex>` lines on the console | An image and `tests/emulated.nix` | `enclave/pcrs/src/main.rs` prints them |
