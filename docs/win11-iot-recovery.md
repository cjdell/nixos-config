# win11-iot recovery and GPU-passthrough lessons

## Read this before touching the VM

- Host: `kabylakeitx-nixos` (`192.168.49.55`); NAS: `GEN8-NAS` (`192.168.49.23`).
- The active disk is the raw NBD export `nbd://192.168.49.23:10809/win11-iot`, backed by the 500 GiB zvol `sas-24tb/win11-iot`.
- The VM was working before the 2027-01-01 recovery session. The damage was caused by the earlier resize/forced-stop recovery workflow, not by the RTX, labwc, or Wayland configuration.
- `/var/lib/libvirt/images/win11-iot.before-c-resize` is **not** a known-good restore source. It has a backing chain and produced Windows Recovery error `0xc0000017` for missing `Windows\system32\config\system`.
- The separate NAS backup `/ds-public/win11-iot/win11-iot.qcow2` is the intended recovery source. It is a standalone 50 GiB qcow2 with no backing file.

## What went wrong

The resize overlay was used while the VM was repeatedly destroyed with `virsh destroy`. Those forced stops left the base image at Windows Setup and the overlay in Recovery. The later zvol restore copied that broken overlay into the active disk. A temporary no-GPU boot reached the same Recovery screen, proving that the failure was in the disk image rather than GPU passthrough.

The broken state was preserved as `sas-24tb/win11-iot@broken-restore`; `@restore-base` preserves the earlier restored state. Do not delete these snapshots until a clean Windows boot has been verified.

## Rules for future agents

1. Never treat a qcow2 filename as proof that it is good. Inspect `qemu-img info`, including backing files, and boot-test a copy while the VM is stopped.
2. Do not use `virsh destroy` as a routine shutdown. Prefer a clean Windows shutdown and verify `virsh domstate` before resizing or restoring a disk.
3. Before overwriting an active disk, take a named zfs snapshot and retain the old local images. A snapshot is not a substitute for a known-good source.
4. If an NFS-to-NBD restore is slow or a harness timeout kills it, inspect the process and zvol state first. Do not start a duplicate. A sparse local copy of the NAS qcow2 is the fallback used for this recovery.
5. Test the restored disk without the GPU before reattaching the RTX functions. A no-GPU boot isolates disk/boot failures from VFIO failures.
6. Keep all four RTX PCI functions under VFIO. `01:00.2` can be claimed by `xhci_hcd`; `hosts/kabylakeitx-nixos/win11.nix` now has the `vfio-rtx-bind` oneshot for this.
7. Looking Glass needs a Windows display output. B7 documentation requires a connected display or dummy plug; a headless VM can produce `Failed to locate a valid output device` even when the client and KVMFR are working.

## Recovery runbook

Stop the VM and preserve the current state before restoring:

```sh
sudo virsh -c qemu:///system domstate win11-iot
/tmp/opencode/win11-zvol-snapshot.sh NAME
```

Make a sparse local copy if the NAS source is slow to read:

```sh
cp --sparse=always /ds-public/win11-iot/win11-iot.qcow2 /tmp/opencode/win11-iot-nas-backup.qcow2
qemu-img info /tmp/opencode/win11-iot-nas-backup.qcow2
```

Restore the standalone backup into the existing raw NBD export:

```sh
sudo qemu-img convert -f qcow2 -O raw -n /tmp/opencode/win11-iot-nas-backup.qcow2 'nbd://192.168.49.23:10809/win11-iot'
```

After the command exits successfully, take a post-restore snapshot, boot once without hostdev entries, and verify Windows/SSH. Only then define the RTX-enabled domain and test Looking Glass and Alt+Tab.

## Saved artifacts

- `/ds-public/win11-iot/win11-iot.qcow2` — NAS recovery backup.
- `/ds-public/win11-iot/win11-iot-zvol-rtx.xml` — saved RTX-enabled raw-NBD domain XML.
- `/ds-public/win11-iot/win11-iot-zvol-rtx-quest-usb-audio.xml` — current domain with Quest-only USB passthrough and PipeWire-backed `ich9` audio.
- `/ds-public/win11-iot/looking-glass-b7-host.exe` — stable B7 Windows host installer.
- `/ds-public/win11-iot/README.md` — VM accounts, connection notes, and recovery instructions; do not copy credentials into agent documentation.
- `/tmp/opencode/win11-iot-nas-backup.qcow2` — local sparse copy used for the restore; temporary storage, not a permanent backup.

## Verification checklist

- `virsh domblklist win11-iot` shows the raw NBD `win11-iot` export.
- The inactive domain contains four RTX `hostdev` entries, KVMFR, SPICE, and virtio input, with no HID USB hostdev entries. A Quest-only USB `hostdev` is required for ALVR wired mode.
- Windows boots and acquires its LAN address; SSH and the NVIDIA driver are verified.
- The Looking Glass host service is running, the client receives a display, input works, and Alt+Tab switches between labwc and Windows.
- The minimal Wayland desktop remains labwc/Waybar/Fuzzel/Chromium/Thunar, with no Plasma, SDDM, or Xorg session.

## RTX boot-stall diagnosis

- A SeaBIOS debug boot stopped at `Running option rom at c000:0003` immediately after `PCI: Using 00:08.0 for primary VGA`; this is RTX option-ROM initialization, not a Windows disk failure.
- q35/OVMF reached the UEFI shell on the RTX, proving that this firmware path can initialize the passed-through GPU. The recovered disk is MBR/NTFS with no EFI system partition, so OVMF cannot boot it directly.
- SeaBIOS with `rombar=0` on `01:00.0`, while retaining the other three RTX functions, booted from the hard disk and displayed Windows on the RTX. This is the current working fallback; no disk conversion was needed.
- `vfio-pci.disable_vga=1` must remain absent when using `x-vga=on`, because it prevents QEMU from requesting the VGA region. The host configuration no longer contains that parameter.
- `@pre-partition-grow` was taken after a clean Windows shutdown. WinRE partition 3 was then removed with DiskPart's explicit protected-partition override, and partition 2 (`C:`) was extended to approximately 499 GiB. The disk remains the raw NBD zvol; no local image was used.

## VM disk caching

- The persistent `win11-iot` domain and `/ds-public/win11-iot/win11-iot-zvol-rtx-norom.xml` use `cache='writeback'` on the raw NBD disk to reduce guest-visible write latency.
- This is intentionally not `unsafe`: writes may be acknowledged before they are durable on GEN8-NAS, so a host or NAS crash can still lose data. Keep ZFS `sync=always` and use clean shutdowns plus ZFS snapshots for recovery checkpoints.
- The setting takes effect after a VM restart; defining the XML does not change the running QEMU process.
