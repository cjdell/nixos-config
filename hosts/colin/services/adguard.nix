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
  users.users.adguard = {
    uid = constants.AD_GUARD;
    group = "users";
    isNormalUser = true;
  };

  systemd.services.podman-adguard = {
    restartTriggers = [
      ../utils/backend-auth-reconcile.py
      config.sops.secrets.adguard_webui_password.path
      config.sops.templates."adguard-nginx.conf".path
    ];
    preStart = ''
      ${pkgs.python3}/bin/python3 ${../utils/backend-auth-reconcile.py} \
        adguard \
        /srv/adguard/conf/AdGuardHome.yaml \
        ${config.sops.secrets.adguard_webui_password.path} \
        ${toString constants.AD_GUARD} 100 \
        ${pkgs.mkpasswd}/bin/mkpasswd
    '';
  };

  virtualisation.oci-containers.containers = {
    adguard = {
      hostname = "adguard";
      image = "adguard/adguardhome";
      autoStart = true;
      ports = [
        # "${constants.LAN_IP}:53:53/tcp"
        # "${constants.LAN_IP}:53:53/udp"
        # "127.0.0.1:53:53/tcp"
        # "127.0.0.1:53:53/udp"
        "53:53/tcp"
        "53:53/udp"
        "127.0.0.1:${toString constants.AD_GUARD}:80/tcp"
        # Keep the HTTPS/DoH listener off the LAN as well as the web UI. DNS
        # on 53 is intentionally unchanged; this only closes the direct UI path.
        "127.0.0.1:20443:443/tcp"
        "127.0.0.1:20443:443/udp"
        "127.0.0.1:23000:3000/tcp"
      ];
      volumes = [
        "/srv/adguard/work:/opt/adguardhome/work"
        "/srv/adguard/conf:/opt/adguardhome/conf"
      ];
      environment = {
        TZ = "Europe/London";
      };
      extraOptions = [
        "--user=${toString constants.AD_GUARD}:100"
        "--ip=10.88.0.19"
      ];
    };
  };

  services.nginx.virtualHosts."adguard.${constants.BASE_DOMAIN}" =
    (mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString constants.AD_GUARD}";
      recommendedProxySettings = false;
      extraLocationConfig = ''
        include ${config.sops.templates."adguard-nginx.conf".path};
        proxy_set_header Host $proxy_host;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-Proto $scheme;
      '';
    })
    // {
      serverAliases = [ "adguard.www.${constants.BASE_DOMAIN}" ];
    };
}
