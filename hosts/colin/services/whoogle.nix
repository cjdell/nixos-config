{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

let
  constants = import ../constants.nix;
  mkSSOVirtualHost = import ../utils/nginx-sso-helper.nix;
in
{
  virtualisation.oci-containers.containers = {
    whoogle = {
      hostname = "whoogle";
      image = "benbusby/whoogle-search";
      autoStart = true;
      ports = [
        "127.0.0.1:${toString constants.WHOOGLE}:5000"
      ];
      environment = {
        TZ = "Europe/London";
      };
      extraOptions = [ "--ip=10.88.0.17" ];
    };
  };

  services.nginx.virtualHosts."search.${constants.BASE_DOMAIN}" =
    (mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString constants.WHOOGLE}";
    })
    // {
      serverAliases = [ "search.www.${constants.BASE_DOMAIN}" ];
    };
}
