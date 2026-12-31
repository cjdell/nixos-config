# Read-only machine/network status dashboard at
# https://status.electronerds.com
#
# The collector only inspects host interfaces and qBittorrent's existing network
# namespace. It never creates, restarts or reconfigures a tunnel.
{
  lib,
  pkgs,
  ...
}:
let
  constants = import ../constants.nix;
  mkSSOVirtualHost = import ../utils/nginx-sso-helper.nix;
  PORT = 8184;

  # Keep this aligned with the terminal's privileged-range gate: Grafton's
  # static IPv4, LAN, tailnet and Yggdrasil overlay.
  TRUSTED_RANGES = [
    "51.148.168.145/32"
    "192.168.0.0/16"
    "10.0.0.0/8"
    "100.64.0.0/10"
    "2a02:8010:6680:49::/64"
    "fd7a:115c:a1e0::/48"
    "200::/7"
  ];
in
{
  systemd.services.status-dashboard = {
    description = "Read-only machine and network status metrics";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "podman-bittorrent.service"
      "media-vpn.service"
      "wg-quick-wg0.service"
      "tailscaled.service"
    ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${../status-dashboard/server.py} --host 127.0.0.1 --port ${toString PORT} --static-dir ${../status-dashboard/web}";
      Restart = "always";
      RestartSec = 5;
    };
    # The collector invokes these read-only inspection commands. Keep them in
    # the service PATH rather than relying on an interactive login shell.
    environment.PATH = lib.mkForce (
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.iproute2
        pkgs.podman
        pkgs.util-linux
        pkgs.zfs
      ]
    );
  };

  # Machine details are available only to authenticated users on the trusted
  # home WAN, LAN and Tailnet ranges, matching the web terminal's access model.
  services.nginx.virtualHosts."status.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
    proxyPass = "http://127.0.0.1:${toString PORT}";
    catch403 = false;
    extraServerConfig = ''
      ${lib.concatMapStringsSep "\n" (range: "allow ${range};") TRUSTED_RANGES}
      deny all;
    '';
  };
}
