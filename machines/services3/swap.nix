# MODULE — make the swap file this box needs actually come up at boot.
#
# The decision (why this box has swap at all) is in ./hardware-configuration.nix and
# `./strata.nix`'s "2026-12-21: the park refusals" section: the conversation park gate
# reads `MemAvailable`, the expert arena is unlocked shared memory, and swap is what
# keeps that number above the floor so a park is admitted instead of refused.
#
# This file exists because of what the first switch that carried swap measured
# (2026-12-21 02:47:54, this box):
#
#   mkswap-var-swap-services3-start[303325]: stat: cannot read file system information for '/var/swap': No such file or directory
#   mkswap-var-swap-services3-start[303331]: truncate: cannot open '/var/swap/services3' for writing: No such file or directory
#   Failed to start Initialisation of swap device /var/swap/services3.
#   swapon[303338]: swapon: cannot open /var/swap/services3: No such file or directory
#   switching to system configuration ... failed (status 4)
#
# nixpkgs' own `mkswap-<device>` helper writes the swap file but never creates its
# parent directory: inside the helper `truncate --size 0 "$DEVICE"` runs *before*
# `mkdir -p "$(dirname "$DEVICE")"`. On a system where `/var/swap` has never existed
# the helper exits 1, the swap unit fails, and `switch-to-configuration` reports status
# 4 — an activation that is called failed even though every other unit took. services2
# never hit this because its swap file was created by hand before its first switch
# (`machines/services2/hardware-configuration.nix`'s comment says so); a hand-made file
# is exactly the kind of state a reinstall loses silently.
#
# So the directory is declared, not hand-made, and it is ordered before the helper.
# Re-verify after any switch of this box:
#   swapon --show                                   # the file, in use
#   journalctl -u mkswap-var-swap-services3.service -b -n 5   # must not say "No such file or directory"
#   ls -l /var/swap/services3                       # 8589934592 bytes
{
  pkgs,
  config,
  lib,
  ...
}: let
  swapDir = "/var/swap";
in {
  config = lib.mkIf (config.swapDevices != []) {
    systemd.services.prepare-var-swap-dir = {
      description = "Create /var/swap before mkswap writes the swap file into it";
      # Wanted by the swap unit itself, so it runs whenever the swap is brought up,
      # and before the helper that writes into it.
      wantedBy = ["var-swap-services3.swap"];
      unitConfig.Before = ["mkswap-var-swap-services3.service"];
      # **Default dependencies must be off, or systemd deletes this job.** Measured on
      # the switch that shipped this unit (2026-12-21 03:02:38): `Found ordering cycle:
      # prepare-var-swap-dir.service/start after basic.target/start after sysinit.target/start
      # after swap.target/start after var-swap-services3.swap/start after
      # mkswap-var-swap-services3.service/start` and then `Job prepare-var-swap-dir.service/start
      # deleted to break ordering cycle`. A plain service is ordered after `basic.target`; swap
      # units come up before it, so the wanted-by link closes a loop and systemd drops the very
      # unit that makes the directory. `mkswap-var-swap-services3.service` is
      # `DefaultDependencies=false` for the same reason.
      unitConfig.DefaultDependencies = "no";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/mkdir -p ${swapDir}";
      };
    };
  };
}
