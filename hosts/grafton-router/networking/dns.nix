{
  pkgs,
  ...
}:

let
  constants = import ../constants.nix;
  net = import ./constants.nix;
in
{
  environment.systemPackages = [ pkgs.dnsmasq ];

  # TFTP server: 192.168.49.50
  # /etc/tftp/ipxe.efi
  # /etc/tftp/undionly.kpxe
  # http://zen3-nixos.grafton.lan/boot/netboot.ipxe

  # cat /var/lib/dnsmasq/dnsmasq.leases
  services.dnsmasq = {
    enable = true;
    resolveLocalQueries = false;
    settings = {
      # bind to 8053, we want adguard to provide DNS
      # and we'll let resolved own the loopback port 53
      port = net.DNSMASQ_PORT;
      no-resolv = true;
      bind-dynamic = true;
      dhcp-authoritative = true;
      domain-needed = true;
      enable-ra = true;

      addn-hosts = "${pkgs.writeText "service-hosts" ''
        ${net.LAN_IPV4}    router.grafton.lan
        ${net.ROUTER_YGG_IPV6}    grafton-router-ygg.grafton.lan
        ${net.DBTHR33_YGG_IPV6}    dbthr33-ygg.grafton.lan
        ${net.COLIN_YGG_IPV6}    colin-ygg.grafton.lan
        ${net.LAN_IPV4}    ${constants.HOME_ASSISTANT_HOSTNAME}
        ${net.LAN_IPV4}    mqtt.grafton.lan
      ''}";

      domain = "grafton.lan";
      local = "/grafton.lan/";

      dhcp-range = [
        "set:lan,${net.LAN_DHCP_V4_RANGE},255.255.255.0,${net.DHCP_LEASE_TIME}"
        "set:vlan10,${net.VLAN10_DHCP_V4_RANGE},255.255.255.0,${net.DHCP_LEASE_TIME}"

        "set:lan,${net.LAN_IPV6_PREFIX},slaac,static,64"
      ];

      dhcp-option = [
        "tag:lan,option:dns-server,${net.LAN_IPV4}"
        "tag:vlan10,option:dns-server,${net.VLAN10_IPV4}"
        # "tag:IsIPXE,option:bootfile-name,http://zen3-nixos.grafton.lan/boot/netboot.ipxe"
      ];

      dhcp-boot = [
        "tag:IsBIOS,/etc/tftp/undionly.kpxe,192.168.49.50,192.168.49.50"
        "tag:IsEFI,/etc/tftp/ipxe.efi,192.168.49.50,192.168.49.50"
        "tag:IsIPXE,http://zen3-nixos.grafton.lan/boot/netboot.ipxe,10.3.14.32,10.3.14.32"
        # RPi 5 eeprom bootloader (tagged by its dhcp-host entry below). It
        # also matches IsEFI (option 93=9) and would pick up ipxe.efi; this
        # line makes the Pi self-contained: the eeprom only uses the
        # next-server field (option 66) for TFTP and ignores the bootfile.
        "tag:pi5,pi5,192.168.49.50"
      ];

      dhcp-match = [
        "set:IsBIOS,93,0"
        "set:IsEFI,93,7"
        "set:IsEFI,93,8"
        "set:IsEFI,93,9"
        "set:IsIPXE,77,iPXE"
      ];

      dhcp-host = [
        "40:f2:01:55:d9:46,Lab-OpenWRT                ,192.168.49.2,1h"
        "e0:91:f5:48:5a:c9,Front-OpenWrt              ,192.168.49.3,1h"
        "d4:35:1d:7b:b3:9f,Back-Vodafone              ,192.168.49.4,1h"
        "60:b5:8d:89:1c:5d,spare-fritzbox             ,192.168.49.5,1h"

        "c0:7b:bc:13:01:46,cisco24poe                 ,192.168.49.10,1h"

        "grafton-hackspace-client                     ,${constants.GRAFTON_HACKSPACE_CLIENT_IP},1h"

        "e4:11:5b:12:c2:ab,N40L-NAS                   ,192.168.49.21,[${net.LAN_IPV6_PREFIX}21],1h"
        "00:e0:4d:02:cd:56,N100-NAS                   ,192.168.49.22,1h"
        "3c:a8:2a:a0:1e:4c,GEN8-NAS                   ,192.168.49.23,1h"
        "24:05:0f:6d:be:4e,experiments                ,192.168.49.25,1h"

        "b8:27:eb:0c:2e:3b,inverter-pi                ,192.168.49.30,1h"
        "30:83:98:16:51:c3,zigbee                     ,192.168.49.31,1h"
        "c0:49:ef:f0:0a:bc,jk-bms-can                 ,192.168.49.32,1h"
        "c0:49:ef:f0:0f:34,jk-bms-can-2               ,192.168.49.33,1h"
        "7c:2c:67:d1:66:a4,front-house-wled           ,192.168.49.34,1h"
        "84:28:59:e9:c4:ab,fire-tv                    ,192.168.49.35,1h"

        "2c:cf:67:c6:64:78,pi-pico                    ,192.168.49.39,1h"

        "c4:dd:57:3e:5a:b2,plug-01                    ,192.168.49.41,1h"
        "c4:dd:57:1f:a8:f9,plug-02                    ,192.168.49.42,1h"
        "70:03:9f:68:b5:bd,plug-03                    ,192.168.49.43,1h"
        "c4:dd:57:21:12:28,plug-04                    ,192.168.49.44,1h"

        "zen3-nixos                                   ,192.168.49.50,[${net.LAN_IPV6_PREFIX}50],1h"
        "zen1-nixos                                   ,192.168.49.51,1h"
        "haswellmatx-nixos                            ,192.168.49.53,1h"
        "haswellatx-nixos                             ,192.168.49.54,1h"
        "kabylakeitx-nixos                            ,192.168.49.55,1h"
        "coffeelakelenovo-nixos                       ,192.168.49.56,1h"
        "hp-elitedesk-ryzen-2400-nixos                ,192.168.49.57,1h"
        "lenovo-thinkcentre-core-11400-nixos          ,192.168.49.58,1h"
        # HP Z240 SFF folding heater (Xeon E3-1240 v6 + GTX 970), adopted
        # 2026-11-14; was dynamic .156 on its first install.
        "3c:52:82:60:de:a9,hp-z240-xeon-1240v6-nixos  ,192.168.49.59,1h"
        "3d-printer-server                            ,192.168.49.60,1h"
        "coffeelakedell-nixos                         ,192.168.49.61,1h"
        "dell-vostro-kabylake-nixos                   ,192.168.49.62,1h"
        "asus-xeon-1270v5-nixos,                      ,192.168.49.63,1h"
        "lenovo-thinkcentre-core-8400-c-nixos         ,192.168.49.64,1h"
        "70:8b:cd:a8:50:bc,asus-i7-6700-nixos         ,192.168.49.65,1h"
        "AirM5                                        ,192.168.49.66,1h"
        "rocketlakelatitude-nixos                     ,192.168.49.67,1h"
        "precision-nixos                              ,192.168.49.68,1h"
        # macbookair-nixos — the aarch64 Nix build machine zen3-nixos dispatches
        # the Pi 5 netboot bundle to (nix.buildMachines in
        # hosts/zen3-nixos/default.nix). Adopted into the fleet flake 2026-12-13
        # as hosts/macbookair-nixos (dir name == hostname == flake attr); the
        # reservation must name the MAC it actually leases on: the wired
        # USB-dock interface `enu1` = 00:0e:c6:8e:b3:ff (verified 2026-10-08 —
        # the previous entry used 18:3e:ef:c6:1c:2f, which has no lease and is
        # not in the ARP table, so the box fell through to a *dynamic* .191 and
        # the .69 reservation was dead config). Hostname is its real hostname so
        # macbookair-nixos.grafton.lan resolves. Wi-Fi (`wld0`) is down and
        # MAC-randomised — if it ever joins on Wi-Fi, add that MAC here too or
        # pin the MAC in NetworkManager, otherwise it gets a dynamic address.
        "macbookair-nixos                             ,192.168.49.69,1h"

        # ASUS X555LA laptop (i3-4030U Haswell, 11 GiB, 120 GB SSD), adopted
        # 2026-11-18 as hosts/asus-x555la-nixos; was dynamic .152 under its
        # own hostname `asus-haswell`. Reserved on the **ath9k Wi-Fi MAC**,
        # which is its only link: the r8169 gigabit port (f0:79:59:30:7b:42)
        # reads carrier=0 — no cable. When it gets wired, REPLACE this line
        # with that MAC rather than adding a second one: two reservations on
        # the same IP collide the moment Wi-Fi and the cable are up together.
        "40:e2:30:9e:9f:4a,asus-x555la-nixos          ,192.168.49.70,1h"

        "d4:f5:47:2f:76:93,Small-Bedroom-Speaker      ,192.168.49.71,1h"
        "e4:f0:42:08:e3:1e,Front-Bedroom-Speaker      ,192.168.49.72,1h"
        "a4:77:33:4f:17:5e,Kitchen-Speaker            ,192.168.49.73,1h"
        "54:2a:1b:92:3e:7e,Living-Room-Sonos          ,192.168.49.74,1h"

        "ec:71:db:d1:21:8a,HallwayCamera              ,192.168.49.81,1h"

        "nixos-phone                                  ,192.168.49.91,1h"

        # Raspberry Pi 5, network boots NixOS from zen3 (see pi5-progress.md).
        # tag:pi5 selects the tag:pi5 dhcp-boot line above.
        # Format: [hwaddr][,set:<tag>][,<ipaddr>][,<hostname>][,lease-time] —
        # set:pi5 tags this host so the tag:pi5 dhcp-boot line above applies.
        "set:pi5,98:fe:54:18:17:e9,192.168.49.92,pi5,1h"
      ];
    };
  };
}
