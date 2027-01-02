# precision-nixos — Dell Precision 5520 workstation, 192.168.49.68.
# Converted 2026-12-28 from the legacy inline config in flake.nix +
# machines/precision. mkHost (flake.nix) supplies common/system.nix, users/cjdell,
# home-manager and commonModules; this file only adds what is host-specific.
{ nixos-hardware, ... }:

[
  nixos-hardware.nixosModules.dell-precision-5520
  ../../common/desktop.nix
  ../../common/nfs.nix
  ../../common/podman.nix
  ../../common/wine.nix
  ./hardware-configuration.nix
  ../../common/nvidia-580-latest.nix
  ./alvr.nix
  ./win11.nix
]
