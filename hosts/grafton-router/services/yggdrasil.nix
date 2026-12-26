{
  config,
  ...
}:

let
  c = import ../networking/constants.nix;
in
{
  # Private overlay with dbthr33-server, colin and leighhack. The peers initiate
  # the peering connection to this router's paid static public WAN address; this
  # node accepts them. Their ISP source addresses may change dynamically. Keys are
  # root-owned files outside the Nix store.
  services.yggdrasil = {
    enable = true;
    settings = {
      PrivateKeyPath = config.sops.secrets.yggdrasil_private_key.path;
      IfName = c.YGGDRASIL_INTERFACE;
      # pppd assigns ROUTER_PUBLIC_IPV4 after yggdrasil starts, so binding that
      # specific address can fail at boot. The firewall and AllowedPublicKeys
      # still restrict who can establish a peering session.
      Listen = [ "tcp://0.0.0.0:${toString c.YGGDRASIL_PORT}" ];
      AllowedPublicKeys = [
        "9440f34c3d6150c0935c464b26ed4226365854def13e6d391ca7a4078f7f5307"
        "67c48cf51fba394b5139a5a87ef0b41479aecbaa54f1fad69b997f3b4544a435"
        "39b1ae305bbc11c674fa7ee57134e6c69c9b23d15e8f9e4374a399d671bc62e7"
      ];
      NodeInfo.name = "grafton-router";
    };
  };
}
