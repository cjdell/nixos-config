{ pkgs, ... }:
{
  # The router terminates this tunnel and reuses its proton0 WireGuard peer.
  # Yggdrasil 0.5.14 has no crypto-key routing, so public IPv6 is carried in
  # ip6gre with Ygg addresses as the outer endpoints. Colin uses dhcpcd rather
  # than networkd; this oneshot runs after yggdrasil has created ygg0.
  systemd.services.ygg-proton = {
    description = "Yggdrasil public IPv6 to router Proton tunnel";
    wantedBy = [ "multi-user.target" ];
    after = [ "yggdrasil.service" ];
    script = ''
      set -euo pipefail
      ip=${pkgs.iproute2}/bin/ip

      if ! $ip link show ygg-proton >/dev/null 2>&1; then
        $ip -6 tunnel add ygg-proton mode ip6gre \
          remote 200:94ff:505f:2ba4:b103:1bf2:f567:63c2 \
          local 201:60ed:cc2b:8117:1ad2:bb19:695e:43d \
          encaplimit none
      fi
      $ip -6 addr replace 301:60ed:cc2b:8117::1/64 dev ygg-proton
      $ip link set ygg-proton mtu 1400 up
      $ip -6 route replace 300:94ff:505f:2ba4::1/128 dev ygg-proton
      $ip -6 route replace default via 300:94ff:505f:2ba4::1 dev ygg-proton
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = "yes";
    };
  };
}
