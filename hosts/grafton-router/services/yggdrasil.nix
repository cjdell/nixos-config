{
  config,
  ...
}:

let
  c = import ../networking/constants.nix;
in
{
  # Private two-node overlay with dbthr33-server. dbthr33 initiates the
  # peering connection to this router's public WAN address; this node only
  # accepts that connection. Keys are root-owned files outside the Nix store.
  services.yggdrasil = {
    enable = true;
    settings = {
      PrivateKeyPath = config.sops.secrets.yggdrasil_private_key.path;
      IfName = c.YGGDRASIL_INTERFACE;
      Listen = [ "tcp://${c.ROUTER_PUBLIC_IPV4}:${toString c.YGGDRASIL_PORT}" ];
      AllowedPublicKeys = [
        "9440f34c3d6150c0935c464b26ed4226365854def13e6d391ca7a4078f7f5307"
      ];
      NodeInfo.name = "grafton-router";
    };
  };
}
