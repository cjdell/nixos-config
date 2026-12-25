{
  config,
  ...
}:

{
  # Proton VPN handshake-only tunnel.
  #
  # AllowedIPs describes the provider's full-tunnel peer, but RouteTable keeps
  # those routes in table 101 and this module declares no routingPolicyRules.
  # Consequently proton0 can handshake without changing the router's main
  # routes or sending LAN/VLAN10/podman traffic through Proton. Before enabling
  # actual VPN routing, add the intended policy rules and firewall/NAT rules.
  systemd.network.netdevs."45-proton" = {
    netdevConfig = {
      Kind = "wireguard";
      Name = "proton0";
      MTUBytes = "1420";
    };
    wireguardConfig = {
      PrivateKeyFile = config.sops.secrets.proton_wireguard_key.path;
      RouteTable = 101;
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
    matchConfig.Name = "proton0";
    linkConfig.RequiredForOnline = "no";
    networkConfig.DHCP = "no";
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
