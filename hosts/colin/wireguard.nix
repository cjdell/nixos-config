{ config, lib, pkgs, ... }:

{
  networking.wg-quick.interfaces.wg0.configFile =
    config.sops.secrets.wireguard_config.path;

  # The Proton profile's AllowedIPs = 0.0.0.0/0, ::/0 and DNS = 10.2.0.1 make
  # wg-quick install a host-wide default route and nameserver. That captures
  # Tailscale's control connection (10.2.0.2 -> tailscale.home.chrisdell.info)
  # and repeatedly drops the tailnet whenever Proton resets it. The encrypted
  # profile stays authoritative for keys, address and endpoint; on the host we
  # only suppress wg-quick's route/DNS installation with Table = off. The full
  # tunnel is still used where it belongs: wg1 inside Stremio's shared namespace
  # (vpn.nix), which Polyfin and qBittorrent also use.
  systemd.services."wg-quick-wg0" = {
    script = lib.mkForce ''
      ${pkgs.kmod}/bin/modprobe wireguard
      ${pkgs.gnused}/bin/sed \
        -e '/^[[:space:]]*DNS[[:space:]]*=/d' \
        -e '/^[[:space:]]*\[Interface\]/a Table = off' \
        "${config.sops.secrets.wireguard_config.path}" > /tmp/wg0.conf
      chmod 600 /tmp/wg0.conf
      ${pkgs.wireguard-tools}/bin/wg-quick up /tmp/wg0.conf
    '';
  };

  # Use the supplied Proton wg-quick config through its encrypted sops runtime
  # file. A direct ./wireguard.txt reference would copy its private key into
  # the Nix store. Media uses the same profile inside Stremio's namespace in
  # vpn.nix; Tailscale remains independent of both tunnels.
  services.tailscale = {
    enable = true;
    authKeyFile = config.sops.secrets.tailscale_pre_auth_key.path;
    extraUpFlags = [
      "--login-server=https://tailscale.home.chrisdell.info"
      "--advertise-routes=192.168.178.0/24"
      # Accept the tailnet's approved subnet routes so the fleet LAN
      # (192.168.49.0/24, advertised by grafton-router) is reachable from this
      # box over the tailnet instead of dying at the TalkTalk gateway. Also
      # pulls in dbthr33 192.168.35.0/24 and gatling-services 10.0.1.0/24 —
      # none of them overlap this host's own subnets (192.168.178.0/24,
      # 192.168.12.0/24, podman0 10.88.0.0/16).
      # 100.64.0.0/10 stays in tailscale's own table 52 ahead of main, so an
      # SSH session in over the tailnet keeps its return path either way.
      "--accept-routes=true"
      "--accept-dns=false"
    ];
  };
}
