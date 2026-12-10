# nixos-nitro-enclave

A trial of two things: a NixOS machine as the host of AWS Nitro enclaves, and an enclave image built by Nix.

It exists because no published report shows a NixOS host starting an enclave, and AWS packages the host's tools for Amazon Linux only. Everything short of EC2 works. The one step that needs EC2 hasn't run: the kernel's driver asking the Nitro hypervisor for an enclave.

## What the trial shows

| Question | Result | Where |
|---|---|---|
| Do AWS's host tools build on nixpkgs? | Yes: `nitro-cli` 1.5.4, `vsock-proxy` and the allocator | `pkgs/nitro-cli` |
| Can NixOS be set up as AWS's RPM sets up Amazon Linux? | Yes, as far as a VM shows. The driver loads, the allocator takes two CPUs and 256 MiB of hugepages from the host, and a member of `ne` runs `nitro-cli` | `modules/`, `tests/host.nix` |
| Can Nix build an enclave image against this nixpkgs? | Yes, with monzo/aws-nitro-util and AWS's ready-made init | `enclave/hello.nix` |
| Can the enclave's kernel come from nixpkgs? | Yes: Linux 6.18.56 with the enclave's drivers built in, in place of AWS's 4.14.256 of January 2022 | `enclave/kernel.nix` |
| Do two builds give the same image? | Yes. All thirteen derivations that assemble it rebuilt bit for bit, and so did the kernel from nixpkgs | `nix build --rebuild` |
| Does the image boot? | Yes, on either kernel, under QEMU's emulation of an enclave, on a NixOS VM | `tests/emulated.nix` |
| Does the enclave measure to the values the build printed? | Yes, under QEMU: PCR0 to PCR2 match `pcr.json` on either kernel | `tests/emulated.nix` |
| Does a NixOS host start an enclave on EC2? | Not run | `hosts/ec2.nix` |

nixpkgs is nixos-unstable of 16 October 2026, with kernel 6.18.56 and QEMU 11.1.2.

```mermaid
flowchart LR
  subgraph host["NixOS host"]
    setup["driver, allocator, group, nitro-cli"]
  end
  device["/dev/nitro_enclaves"]
  hypervisor["Nitro hypervisor"]
  subgraph enclave["Enclave"]
    image["kernel, init, security module, hello"]
  end
  setup -->|"tests/host.nix"| device
  device -.->|"EC2 only: not run"| hypervisor
  hypervisor -.->|"QEMU stands in: tests/emulated.nix"| image
```

## Run the checks

The checks need an x86_64 Linux machine whose Nix has the `kvm` and `nixos-test` system features, and nested virtualisation, because the enclave is a VM inside a test VM.

1. Run `nix flake check -L`.

   It builds the tools, both images and the EC2 host's system, and runs three NixOS VM tests. It ends with `all checks passed!`. The log of `emulated` holds the enclave's console, and three pairs of lines such as `PCR0 built …` and `PCR0 measured …`.

   The first run builds a kernel, which took 25 minutes on 32 threads.

2. To see that the image is reproducible, run `nix build .#hello-eif --rebuild`.

   It assembles the image again and compares the two. It prints `checking outputs of …`, and an error only when they differ. `nix build .#enclave-kernel --rebuild` does the same for the kernel, and takes as long as building it.

## What the checks can't show

- **The host starting an enclave.** The driver's device, `/dev/nitro_enclaves`, exists only on an EC2 instance launched with enclaves enabled. `tests/host.nix` ends where `nitro-cli run-enclave` fails to open it.
- **The Nitro hypervisor's measurements.** Under QEMU the values come from QEMU's reading of the image file. They agree with AWS's `eif_build`, which makes two implementations. The hypervisor is the third.
- **Attestation.** QEMU's attestation document isn't signed by AWS, so nothing here shows a KMS key releasing a secret to the image.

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

If step 5 prints `hello from the enclave`, a NixOS host can start an enclave. What remains after that is attestation: a KMS key whose policy names PCR0, and a program in the enclave that asks it for a secret.

## What came up

- **The allocator calls `lscpu`.** With a CPU count it picks whole cores through `lscpu`, which the first package left off its path. The VM test found it.
- **aws-nitro-util's init doesn't evaluate here.** Its flake pins nixpkgs of March 2024. Following this nixpkgs, its Go init fails because `CGO_ENABLED` is set twice. Passing an init in avoids it, and the rest of the flake works.
- **AWS's ready-made kernel is 4.14.256,** built in January 2022. The image boots with it. It also boots on Linux 6.18.56 from nixpkgs, where the NSM driver is built in and AWS's init skips the missing `nsm.ko`. The change of kernel moved PCR1 and left PCR2 alone.
- **`nitro-cli` needs its log directory for everything,** even to list enclaves. The module creates it, with the group's rights.
- **The kernel logs `No CPUs available in CPU pool` when the allocator starts.** The allocator empties the pool before it fills it, and the reservation succeeds [inference].

## Layout

| Path | Holds |
|---|---|
| `pkgs/nitro-cli/` | The package of `nitro-cli`, `vsock-proxy` and `nitro-enclaves-allocator` |
| `modules/nitro-enclaves.nix` | The NixOS module for a host, `services.nitro-enclaves` |
| `enclave/hello.nix` | The enclave image |
| `enclave/kernel.nix` | The enclave's kernel, from nixpkgs |
| `enclave/pcrs/` | The program that prints the enclave's measurements |
| `tests/host.nix` | The host module on a NixOS VM |
| `tests/emulated.nix` | The image under QEMU's `nitro-enclave` machine |
| `hosts/ec2.nix` | The system for the test on EC2 |
