{
  config,
  ...
}:

let
  # Colin is behind TalkTalk NAT and cannot provide a public listener, so it
  # initiates an outbound peering to the router. The router trusts colin's
  # public key and permits its current public IPv4 source in the firewall.
  routerPublic = "51.148.168.145";
  routerPublicKey = "b58057d06a2da77e7206854c4e1e8265a5236f0751119def183e45e0fc9d3295";
in
{
  services.yggdrasil = {
    enable = true;
    settings = {
      PrivateKeyPath = config.sops.secrets.yggdrasil_private_key.path;
      IfName = "ygg0";
      Peers = [ "tcp://${routerPublic}:12345?key=${routerPublicKey}" ];
      AllowedPublicKeys = [ routerPublicKey ];
      NodeInfo.name = "colin";
    };
  };
}
