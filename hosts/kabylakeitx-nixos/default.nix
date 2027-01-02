# kabylakeitx-nixos — Kaby Lake ITX node (i7-7700 4c/8t, 32 GiB, RTX 2060
# 6 GB Turing), 192.168.49.55. Converted 2026-11-03 from the legacy inline
# module list in flake.nix + machines/kabylakeitx.
#
# 2027-01-02: native Linux SteamVR/ALVR replaces the headless Looking Glass
# session for now. Plasma and the NVIDIA driver provide the desktop and NVENC;
# ./alvr.nix ports the working Precision integration. ./win11.nix remains in
# the tree but is not imported, so VFIO does not reclaim the RTX 2060. The LLM
# and folding leases remain available through ./gpu-mode.nix; no model loads at
# boot.
#
# mkHost (flake.nix) already supplies common/system.nix, users/cjdell,
# home-manager + homeManagerPrefs and commonModules, and sets
# networking.hostName from the directory name — so this file is only the
# host's own imports.
#
# Hardware notes (./hardware-configuration.nix): the RTX 2060 runs the open
# kernel modules of nvidiaPackages.latest, and that package carries the local
# patchelf-0.19.2 re-patch of the driver's bin/ programs — without it
# nvidia-smi segfaults on every call (AGENTS.md, "patchelf 0.19.2 breaks
# NVIDIA and CUDA binaries"). Networking is systemd-networkd, not
# NetworkManager: ./networking.nix builds the br0 bridge (with the MAC the
# router's lease for .55 is pinned to) and slaves en* into it. And
# ./cpu-cap.nix holds the i7-7700 at 2.4 GHz: this board exposes no fan
# control to Linux at all, so keeping the CPU cool is the only way to make its
# BIOS Smart Fan slow down.
{ sops-nix, ... }:

[
  ../../common/desktop.nix
  ../../common/nvidia-580-latest.nix
  ./alvr.nix
  ./cpu-cap.nix
  ./dory2.nix
  ./folding.nix
  ./hardware-configuration.nix
  ./llm.nix
  ./networking.nix

  # sops: the shared fleet key at /var/lib/sops-nix/key.txt decrypts
  # secrets/fah.yaml (the FAH account token, ./folding.nix). Installed on
  # this host 2026-11-03.
  sops-nix.nixosModules.sops
  ../../common/sops.nix

  ../../common/nfs.nix
  ../../common/nosleep.nix
]
