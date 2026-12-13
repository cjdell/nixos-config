# Tailscale (headscale at tailscale.home.chrisdell.info). No `authKeyFile`:
# the machine is already paired — its node key persists in /var/lib/tailscale
# across rebuilds — so `tailscale up` from the original interactive login stays
# valid, and `--accept-routes` keeps the fleet LAN subnet route in place.
{ ... }:

{
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "client";
    extraUpFlags = [
      "--login-server=https://tailscale.home.chrisdell.info"
      "--accept-routes"
      "--accept-dns"
    ];
  };
}
