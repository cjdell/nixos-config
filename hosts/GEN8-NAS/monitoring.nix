{ config, pkgs, ... }:

{
  services.prometheus.exporters = {
    node = {
      enable = true;
      port = 9100;
      enabledCollectors = [ "systemd" ];
      # Only allow monitoring server to scrape
      # openFirewall = true; # or manually configure firewall
    };
    systemd = {
      enable = true;
      port = 9558;
    };

    # ZFS exporter
    zfs = {
      enable = true;
      port = 9134;
    };

    # SMART exporter. Autodetects all disks (the device LETTERS on this box
    # move between boots — key on the LU id/WWN, see docs/gen8-drive.md).
    # nixpkgs' module hardcodes pkgs.prometheus-smartctl-exporter, and the
    # flake overlays a patch onto it that registers the SCSI `verify`
    # descriptors upstream 0.15.0 forgets — without it every SAS host here
    # returns HTTP 500 on /metrics and Prometheus sees no SMART data at all.
    smartctl = {
      enable = true;
      port = 9633;
      # Specify which devices to monitor (optional, auto-detects if not set)
      # devices = [ "/dev/sda" "/dev/sdb" "/dev/nvme0n1" ];
    };
  };
}
