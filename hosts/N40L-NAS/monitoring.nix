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

    # SMART exporter. Same upstream 0.15.0 SCSI/`verify` descriptor bug as
    # GEN8-NAS: the flake patches the exporter (common/patches/…), otherwise
    # this box's SAS drives make every scrape fail with HTTP 500.
    # See docs/gen8-drive.md.
    smartctl = {
      enable = true;
      port = 9633;
      # Specify which devices to monitor (optional, auto-detects if not set)
      # devices = [ "/dev/sda" "/dev/sdb" "/dev/nvme0n1" ];
    };
  };
}
