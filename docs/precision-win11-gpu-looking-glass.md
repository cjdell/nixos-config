# precision-nixos GPU passthrough and Looking Glass notes

Date: 2027-01-02. Host: `precision-nixos` at `192.168.49.68`. These notes consolidate the agent log and the active domain/configuration artifacts.

## Goal and safety

The goal was to clone the Windows 11 zvol for `precision-nixos`, assign its Quadro M1200 to the VM, and obtain a working Windows dGPU/Looking Glass session. The original `kabylakeitx-nixos` VM and `sas-24tb/win11-iot` zvol had to remain unchanged. Clean Windows shutdowns were required; clone-only recovery stops were approved. Native Linux SteamVR/ALVR on the laptop was abandoned after the GPU handoff.

The clone is `sas-24tb/win11-iot-precision`, exported through GEN8-NAS NBD as `nbd://192.168.49.23:10809/win11-iot-precision`. The original zvol and the original kabylake VM were not modified.

## Final VM architecture

The active domain is `win11-iot-precision`, using q35/SeaBIOS, the cloned NBD disk, libvirt `default` NAT, `virtio-vga`, SPICE on `127.0.0.1:5900`, VFIO PCI device `0000:01:00.0`, and a 64 MiB KVMFR/IVSHMEM shared-memory device. The Quadro is passed through with `rombar=0`; the host ACPI `_ROM` image is supplied through QEMU `fw_cfg` and guest SSDT tables. Hyper-V is hidden with vendor ID `lookinglass`, and `<ioapic driver='kvm'/>` is enabled.

The active XML is `/tmp/opencode/win11-iot-precision-host-rom.xml`. The host firmware image is `/var/lib/libvirt/roms/Precision.QuadroM1200.4096.BB0012.rom`; the six generated SSDT chunks are `/var/lib/libvirt/roms/hostrom_s08_chunk_1.aml` through `hostrom_s08_chunk_6.aml`. Additional tables provide root-port power/method handling and a fake battery.

## Host configuration

`hosts/precision-nixos/win11.nix` enables `vfio-pci`, `intel_iommu=on`, `vfio-pci.ids=10de:13b6`, `vfio-pci.disable_idle_d3=1`, and `kvmfr.static_size_mb=64`. It loads the KVMFR module, installs udev rules for KVMFR/VFIO, adds `cjdell` and `qemu-libvirtd` to the `kvm` group, and configures libvirt's cgroup device ACL for `/dev/vfio/2`, `/dev/vfio/*`, and `/dev/kvmfr0`.

A `vfio-quadro-bind` oneshot explicitly unbinds any other driver and binds `0000:01:00.0` to `vfio-pci` before libvirt/SDDM. The device is in IOMMU group 2. While VFIO owns the card, native host `nvidia-smi`/NVIDIA container access is expected to be unavailable.

## Bring-up and troubleshooting chronology

1. Created `sas-24tb/win11-iot@precision-clone-base` and cloned it to `sas-24tb/win11-iot-precision`. Added the NBD export and snapshot policy on GEN8-NAS.
2. Booted a separate no-GPU domain first. QEMU read the raw NBD clone, SeaBIOS and the Windows desktop appeared through SPICE, and ACPI shutdown completed cleanly. Saved snapshot `sas-24tb/win11-iot-precision@clean-nogpu-boot`.
3. Added the GPU domain and explicit VFIO binding. The first start failed with `EPERM` opening `/dev/vfio/2`. Correct udev permissions alone were insufficient because QEMU runs as `qemu-libvirtd`; adding that user to `kvm` and adding the concrete `/dev/vfio/2` cgroup ACL entry fixed the start.
4. Installed NVIDIA R580 `582.78` (`32.0.15.8278`) because the newer 621.47 branch no longer supports Maxwell. Removed stale non-present RTX 2060/USB/audio device nodes and old display INF packages. The Quadro initially remained at Code 43 with DxgKrnl `STATUS_INSUFFICIENT_RESOURCES` (`0xC000009A`).
5. Tested `rombar=1`, `x-vga=on`, a Dell VBIOS, q35/SeaBIOS, OVMF, Hyper-V changes, fake-battery `_BIF`/`_BST`, KVM IOAPIC, nested PCIe root ports, and capability-aware `_DSM` tables. These did not resolve Code 43. `x-vga=on` was rejected because this VFIO device does not support VGA region requests; ROM-BAR tests could stall SeaBIOS and required clone-only recovery stops.
6. Determined that this muxless Dell supplies VBIOS through ACPI `_ROM`, not the PCI ROM BAR. With the clone stopped, temporarily enabled the host ROM BAR for a full read and preserved/restored its original value. Sysfs and `/dev/mem` probes were insufficient; a temporary read-only kernel module captured the host ACPI `_ROM` image (`0x30000` bytes) at `/tmp/opencode/host-acpi-full-rom.bin` and was unloaded afterward.
7. Identified the host image as `GM107 E2704 SKU 0010`, VBIOS `82.07.BB.00.12`, distinct from the Dell image's `P2757 SKU 0512`, `82.07.B1.00.15`. Deployed the host image and generated SSDT chunks; the active clone then reported the Quadro as `Status: OK`, `ConfigManagerErrorCode: 0`, and `nvidia-smi` worked with 4096 MiB.
8. Do not repeat host NVIDIA driver/MMIO/ROM-BAR probes while QEMU is running. Use a clean clone shutdown for firmware reads, preserve the original ROM BAR and power-control values, and restore VFIO ownership afterward.

## Looking Glass troubleshooting

The legacy host initially reported `Failed to locate a valid output device`; `virtio-vga` provided a usable output. The B7-895 IDD was installed after importing its HostFission catalog chain and creating root IDD/input devices. It selected the Quadro and opened IVSHMEM, but swap-chain assignment failed repeatedly with `0x887A0004`.

The IDD source requests only `D3D_FEATURE_LEVEL_11_1`; guest `dxdiag` shows the Quadro M1200 exposes feature levels through `11_0` only. The stable B7 legacy host's DXGI path accepts `11_0` and is the working fallback for this Maxwell GPU. The IDD helper/display were disabled so only one server uses KVMFR.

The Looking Glass download endpoints returned ZIP wrappers rather than executables; the actual NSIS B7 host installer was extracted from the wrapper. `Looking Glass (host)` was set to Automatic and started. Its log shows capture of the Quadro's `DISPLAY3` output at 1920x1080 with D3D feature level `0xb000`.

Frame delivery was verified with `looking-glass-client -f /dev/kvmfr0`: the client received `FRAME_TYPE_BGR_32 1920x1080`. Input was verified with a temporary uinput device and capture-enabled client config: `Win+R`, `notepad`, Enter opened `C:\Windows\system32\notepad.exe` in the guest. The test Notepad process and client were then stopped.

A clean Windows reboot verified that `Looking Glass (host)` starts automatically, `LGIddHelper` remains disabled, the active Quadro is OK, and `nvidia-smi` reports `Quadro M1200, 4096 MiB, 582.78`. A final client run again received 1920x1080 frames.

## Current state and artifacts

The VM is running from the local sparse raw image `/var/lib/libvirt/images/win11-iot-precision.raw` (250 GiB virtual, approximately 61 GiB allocated). The libvirt disk is `type='file'`; the NBD zvol is no longer used by QEMU. Windows C: is 249 GiB, the Quadro reports `nvidia-smi` `Quadro M1200, 4096 MiB, 582.78`, and Looking Glass again delivered 1920x1080 frames. The resized clone zvol and snapshot `sas-24tb/win11-iot-precision@pre-local-250g` remain on GEN8-NAS as backups.

Relevant artifacts: `.agent-logs/precision-win11.md`; `hosts/precision-nixos/win11.nix`; `hosts/GEN8-NAS/win11-zvol.nix`; `/tmp/opencode/host-acpi-full-rom.bin`; `/var/lib/libvirt/roms/Precision.QuadroM1200.4096.BB0012.rom`; `/tmp/opencode/win11-iot-precision-local.xml`; `/tmp/opencode/win11-iot-precision-nbd-backup.xml`; `/var/lib/libvirt/images/win11-iot-precision.raw`; `/tmp/opencode/acpi_rom_module/`.

The Linux client icon was also created at `/home/cjdell/.local/share/icons/hicolor/256x256/apps/looking-glass.png`, using the official `lg-logo.png` artwork composited over a dark background. The launcher is `/home/cjdell/.local/share/applications/looking-glass-client.desktop`.
