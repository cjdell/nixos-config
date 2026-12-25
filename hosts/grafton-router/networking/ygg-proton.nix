let
  c = import ./constants.nix;
in
{
  # Yggdrasil 0.5.14 no longer supports crypto-key routing. This GRE tunnel
  # carries public IPv6 between colin and the router while the outer packets
  # use their ordinary Ygg addresses. The router's nftables policy sends the
  # decapsulated global-unicast traffic to proton0; 200::/7 remains on ygg0.
  systemd.network = {
    netdevs."46-ygg-proton" = {
      netdevConfig = {
        Kind = "ip6gre";
        Name = c.YGG_PROTON_INTERFACE;
        MTUBytes = "1400";
      };
      tunnelConfig = {
        Independent = true;
        Local = c.ROUTER_YGG_IPV6;
        Remote = c.COLIN_YGG_IPV6;
        EncapsulationLimit = "none";
      };
    };

    networks."46-ygg-proton" = {
      matchConfig.Name = c.YGG_PROTON_INTERFACE;
      linkConfig.RequiredForOnline = "no";
      networkConfig.DHCP = "no";
      address = [ "${c.ROUTER_YGG_TUNNEL_IPV6}/128" ];
      routes = [
        {
          # Make the next hop reachable even before the peer's /64 is
          # configured; the more specific return route is below.
          Destination = "${c.COLIN_YGG_TUNNEL_IPV6}/128";
        }
        {
          # Replies de-NATed from proton0 return through this tunnel.
          Destination = c.COLIN_YGG_ROUTED_SUBNET;
          Gateway = c.COLIN_YGG_TUNNEL_IPV6;
          GatewayOnLink = true;
        }
      ];
    };
  };

  # yggdrasil creates ygg0 and assigns its addresses itself. Make networkd
  # configure the GRE netdev after that, rather than racing it at boot.
  systemd.services.yggdrasil.before = [ "systemd-networkd.service" ];
  systemd.services.systemd-networkd.after = [ "yggdrasil.service" ];
}
