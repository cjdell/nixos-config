# Hardware configuration for services3.
#
# Measured on the box on 2026-11-11 (`bootctl`, `lsblk`, `findmnt`, `lspci`,
# `nvidia-smi`, `uname -r`) and cross-checked against the `nixos-generate-config`
# output its previous flake carried (`cjdell/nixos-config`,
# `hosts/asus-i7-6700-nixos/hardware-configuration.nix`), which is still accurate
# about this disk and this board.  The per-machine bits the other boxes carry are
# added here too: the deliberate `mitigations=off` tradeoff (paired with
# `security.sudo.wheelNeedsPassword = false` in common/base.nix, as on services2).
#
# ASUS Z170 PRO GAMING: i7-6700 (Skylake 4c/8t — **no usable iGPU on this bus**, see the
# note at the end of this file), 40 GiB DDR4,
# **one disk: `nvme0n1`** (476.9 GiB SK hynix PC601; GPT with `p1` 512 MiB vfat label
# BOOT + `p2` ext4 label ROOT holding the OS, the store, the generations **and**
# `/srv/strata`), UEFI with systemd-boot, and a **GTX 1080 Ti (GP102, Pascal)** in
# the x16 slot.
#
# **The SATA SSD is gone (2026-12-19).** It failed at the link level on the bench:
# `ata1: link is slow to respond (ready=0)` ×3, `limiting SATA link speed to 3.0 Gbps`,
# `hardreset failed`, `reset failed, giving up` — the drive never asserted READY, never
# enumerated under `/dev/disk/by-id`, and `smartctl` could not reach it. The other five
# ports report a clean `SATA link down`, so the Z170 controller is fine and the drive is
# dead. The NVMe took over the `BOOT`/`ROOT` labels the old SSD carried, so every
# by-label mount below changed not a byte.  Note what that last clause means for anyone arriving from the old
# flake's docs: the machine is the same box, the cards are not — its previous owner's
# write-up describes a GTX 1060 + GTX 970, and `lspci` answers exactly one discrete
# GPU now, a 1080 Ti on 01:00.0 with the 580.178.04 driver loaded by that other tree.
{
  config,
  lib,
  modulesPath,
  ...
}: {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  # UEFI + systemd-boot, which is what is installed: `bootctl` reports
  # `Product: systemd-boot 262` as the current boot loader, firmware UEFI 2.40
  # (American Megatrends), Secure Boot disabled, no TPM2.  Same shape as every other
  # box here, so common/base.nix's bootloader settings apply unchanged.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # `ahci` and `sd_mod` left with the SATA SSD (2026-12-19, header above); `nvme` is
  # now the only disk driver that matters and the USB pair still carries the dongle
  # and any console stick.
  boot.initrd.availableKernelModules = [
    "xhci_pci" # the USB 3.0 controller the Wi-Fi dongle is plugged into
    "nvme" # nvme0n1 — the only disk
    "usb_storage"
  ];
  boot.kernelModules = ["kvm-intel"];
  boot.extraModulePackages = [];

  # Performance tradeoff, decided deliberately, and the same decision the other three
  # deployable boxes made (see machines/services2/hardware-configuration.nix for the
  # wording and the pairing with passwordless wheel).  It is also what the box was
  # already running: `mitigations=off` is on the live command line
  # (`cat /proc/cmdline`, 2026-11-11), so nothing is being weakened by this move.
  boot.kernelParams = [
    "mitigations=off"
  ];

  # The by-label mounts, on **one disk** since 2026-12-19: `nvme0n1p1` is the ESP
  # (label `BOOT`) and `nvme0n1p2` is the whole rest of the drive (label `ROOT`).
  # Labels not UUIDs, as always here: a label is readable at a console when a uuid is
  # not, and these are the same two labels the dead SATA SSD carried.  The vfat mask
  # is the box's current `0077`, not services2's `0022` — changed only by deciding
  # to, not by copying a neighbour.
  #
  # **Two partitions, not one, and that is the floor.** UEFI firmware reads only FAT,
  # so systemd-boot needs a real ESP; an ext4-only disk cannot be booted by this
  # board's UEFI 2.40. 512 MiB is the size services2's `NIXBOOT` uses, and it is the
  # only space the layout gives up: `/srv/strata` is an ordinary directory on `ROOT`,
  # so the model data and the store share all 476 GiB with no fixed split to size.
  fileSystems."/" = {
    device = "/dev/disk/by-label/ROOT";
    fsType = "ext4";
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/BOOT";
    fsType = "vfat";
    options = [
      "fmask=0077"
      "dmask=0077"
    ];
  };

  # **`/srv/strata` is a directory on `ROOT`, not a mount, since 2026-12-19.** Before
  # the move, `nvme0n1` (476.9 GB, SK hynix PC601) was one ext4 volume labelled
  # `STRATA` holding Strata's GGUF, prepared pack and MTP draft (./strata.nix), while
  # `/` sat on the SATA SSD that has now failed at the link level (header). The NVMe's
  # `STRATA` volume was wiped with the old partition table on install — the models
  # re-fetch per ./strata.nix's hand-run preparation — and its 476 GiB is `ROOT`.
  # Nothing else changed: the unit's `ConditionPathExists` and every path under
  # `/srv/strata/` are identical.

  # **Swap: 8 GiB, added 2026-12-21, and it is bought for the conversation cache.**
  # The earlier argument for none ("the arena is RAM-resident, and a swap file on the
  # same NVMe that serves the PLE table would compete with the one tier this box is
  # short of") is still true as a cost. What it never weighed is what the swap file
  # *is* for on this box: the park gate reads `MemAvailable`, and `MemAvailable` is RAM
  # only — swap is not in it — so the only way swap opens that gate is by giving the
  # kernel somewhere to put the arena's overflow, which is the thing that raises the
  # number the gate reads.
  #
  # Measured on the boot this replaces (2026-12-19 21:14 start, 4,799 log lines):
  # 152 park attempts, **94 refused by physical-RAM admission** (`skip parking … short
  # by 428–1912 MiB`), 23 prompts read from token 0, each of those a 120K-token turn at
  # ~250 s. `MemAvailable` held 3.6–4.4 GiB against a 2560 MiB floor, so a ~2 GiB park
  # — the size every agent conversation here actually is — was refused more often than
  # admitted.
  #
  # **The arena is pageable, and that is what makes swap usable here rather than a
  # placebo.** `grep Mlocked /proc/meminfo` on this box answers **0 kB**: nothing is
  # page-locked, `Shmem: 30241964 kB` is the expert complement and shmem is swappable.
  # `LimitMEMLOCK = infinity` in ./strata.nix permits locking; it does not lock.
  #
  # **The precedent, read on the sibling box the same day.** services2: 30.7 GiB of RAM,
  # a 16 GiB swap file with 6.1 GiB of it in use, `MemAvailable` 2.78 GiB, strata RSS
  # 27–30 GiB — and its log parks four conversations at once with `evictions=0`. A box
  # whose engine RSS exceeds its RAM parks reliably only because the overflow has
  # somewhere to go.
  #
  # 8 GiB, not services2's 16: this box's parks are ~2 GiB each and its ceiling flag is
  # `--conversation-cache-mib 8192`; 8 GiB covers the park budget plus the arena
  # overflow without letting the kernel quietly move the expert tier onto the NVMe.
  # Re-verify after any start: `swapon --show` (the file, in use), `sudo grep -aE 'skip parking \(physical RAM' /var/lib/strata/strata.log | tail -3` (the `short by` lines should stop), and the decode rate in `prompt … generated in …` against ./README.md's 24 tok/s.
  swapDevices = [
    {
      device = "/var/swap/services3";
      size = 8192; # MiB; see the block above
    }
  ];

  # **The GTX 1080 Ti is driven by ./nvidia.nix**, not here, and the reason it is a
  # separate file is the same one services2 has an nvidia.nix for: the driver branch is
  # a hardware decision (Pascal ⇒ `legacy_580`, `open = false`) with its own verification
  # steps, and it is worth being able to read on its own.  What this file keeps is the
  # part that is about the board rather than the card: the CPU microcode, kvm-intel, the
  # by-label mounts and the `mitigations=off` tradeoff.
  #
  # The iGPU is **not** a device on this bus at all, so there is nothing here to configure
  # and nothing to exclude from `vulkanDevice`: measured 2026-11-12 with
  # `lspci -nn | grep -ciE 'intel.*(vga|display|3d)'` → **0** (the firmware has the HD
  # Graphics 530 off, which is the usual default once a discrete card is fitted).  This
  # replaces a claim that the 530 was "a second Vulkan device" — never measured, and wrong
  # in a way that would have misled whoever picked a `--device` index: the second Vulkan
  # device on this box is Mesa's `llvmpipe`, and llama.cpp filters it out of
  # `--list-devices`, which prints exactly one line here.  ./README.md "Measured" carries
  # the whole one-GPU question, including where the network's other Pascal card is.

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
