let
  c = import ../networking/constants.nix;
in
{
  config,
  ...
}:

{
  # Proton VPN split tunnel for Yggdrasil internet egress.
  #
  # AllowedIPs describes the provider's full-tunnel peer, but RouteTable keeps
  # those routes in table 101. The IPv6 policy rule below is used only for the
  # dedicated mark set by networking/firewall.nix on original-direction public
  # packets arriving on ygg0 or ygg-proton. Main routes and LAN/VLAN10/podman
  # traffic remain unchanged; the firewall module supplies the mark, forwarding
  # and NAT rules.
  systemd.network.netdevs."45-proton" = {
    netdevConfig = {
      Kind = "wireguard";
      Name = c.PROTON_INTERFACE;
      MTUBytes = "1420";
    };
    wireguardConfig = {
      PrivateKeyFile = config.sops.secrets.proton_wireguard_key.path;
      RouteTable = c.PROTON_ROUTE_TABLE;
    };
    wireguardPeers = [
      {
        PublicKey = "xRos1I7E1V29S5DrzSe7+EDWPcIgYmlDm8GwUT0+nXs=";
        AllowedIPs = [
          "0.0.0.0/0"
          "::/0"
        ];
        Endpoint = "138.199.7.225:51820";
        PersistentKeepalive = 25;
      }
    ];
  };

  systemd.network.networks."45-proton" = {
    matchConfig.Name = c.PROTON_INTERFACE;
    linkConfig.RequiredForOnline = "no";
    networkConfig.DHCP = "no";
    routingPolicyRules = [
      {
        # Only original-direction public IPv6 packets arriving on ygg0 or
        # ygg-proton are marked by networking/firewall.nix. Replies stay
        # unmarked and follow the main-table route back to the sender.
        FirewallMark = c.YGG_PROTON_MARK;
        Table = c.PROTON_ROUTE_TABLE;
        Priority = 90;
        Family = "ipv6";
      }
    ];
    address = [
      "10.2.0.2/32"
      "2a07:b944::2:2/128"
    ];
    dns = [
      "10.2.0.1"
      "2a07:b944::2:1"
    ];
  };
}
