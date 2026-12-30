# kabylakeitx-nixos — Kaby Lake ITX headless node (i7-7700 4c/8t, 32 GiB,
# RTX 2060 6 GB Turing), 192.168.49.55. Converted 2026-11-03 from the legacy
# inline module list in flake.nix + machines/kabylakeitx. Converted again
# 2026-12-16 to HEADLESS: common/desktop.nix (SDDM + Plasma 6 + PipeWire +
# Bluetooth + NetworkManager) and the two Sunshine modules are dropped, so
# the box boots to multi-user.target and the whole 6 GiB card belongs to the
# ./llm.nix lease (gpu-mode llm|dory|fah, ./gpu-mode.nix). Sunshine went with it:
# its unit is a *user session* service that captures a logged-in graphical
# display — with no display manager there is nothing to stream.
# Networking was already systemd-networkd (./networking.nix builds the br0
# bridge the router's .55 lease is pinned to), so losing desktop.nix's
# NetworkManager changes nothing.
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
  ./cpu-cap.nix
  ./dory2.nix
  ./folding.nix
  ./hardware-configuration.nix
  ./llm.nix
  ./networking.nix
  ./win11.nix

  # sops: the shared fleet key at /var/lib/sops-nix/key.txt decrypts
  # secrets/fah.yaml (the FAH account token, ./folding.nix). Installed on
  # this host 2026-11-03.
  sops-nix.nixosModules.sops
  ../../common/sops.nix

  ../../common/nfs.nix
  ../../common/nosleep.nix
]
