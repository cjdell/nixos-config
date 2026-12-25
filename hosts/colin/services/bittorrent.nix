{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

let
  constants = import ../constants.nix;
  RENDER_GID = "303";
  mkSSOVirtualHost = import ../utils/nginx-sso-helper.nix;
in
{
  users.users.bittorrent = {
    uid = constants.BITTORRENT;
    group = "users";
    isNormalUser = true;
  };

  virtualisation.oci-containers.containers = {
    bittorrent = {
      hostname = "bittorrent";
      image = "linuxserver/qbittorrent:latest";
      autoStart = true;
      # Stremio owns the shared VPN network namespace and publishes these
      # ports; Podman discards port mappings on containers that join another
      # namespace.
      dependsOn = [ "stremio" ];
      extraOptions = [ "--network=container:stremio" ];
      volumes = [
        "/srv/bittorrent/config:/config"
        "/electronerds/ds-private/Downloads:/downloads"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = "${toString constants.BITTORRENT}";
        PGID = "100";
        WEBUI_PORT = "${toString constants.BITTORRENT}";
        # Use a distinct peer port rather than reusing the old 6881 mapping in
        # the shared namespace.
        TORRENTING_PORT = toString constants.BITTORRENT_TORRENT;
        UMASK = "002";
      };
    };
  };

  # Do not start qBittorrent before the shared VPN is reconciled. Restarting
  # Stremio also restarts qBittorrent so it rejoins the new namespace.
  systemd.services.podman-bittorrent = {
    after = [ "media-vpn.service" ];
    requires = [ "media-vpn.service" ];
    partOf = [ "podman-stremio.service" ];
    restartTriggers = [
      ../utils/backend-auth-reconcile.py
      config.sops.secrets.qbittorrent_webui_password.path
      config.sops.templates."qbittorrent-nginx.conf".path
    ];
    preStart = ''
      ${pkgs.python3}/bin/python3 ${../utils/backend-auth-reconcile.py} \
        qbittorrent \
        /srv/bittorrent/config/qBittorrent/qBittorrent.conf \
        ${config.sops.secrets.qbittorrent_webui_password.path} \
        ${toString constants.BITTORRENT} 100
    '';
  };

  services.nginx.virtualHosts."bittorrent.${constants.BASE_DOMAIN}" =
    (mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString constants.BITTORRENT}";
      # Do not let the generic proxy include append a client-supplied forwarding
      # chain. qBittorrent must see the exact nginx peer and the overwritten
      # X-Forwarded-For value, plus the backend Basic credential.
      recommendedProxySettings = false;
      extraLocationConfig = ''
        include ${config.sops.templates."qbittorrent-nginx.conf".path};
        proxy_set_header Host $proxy_host;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-Proto $scheme;
      '';
    })
    // {
      serverAliases = [ "bittorrent.www.${constants.BASE_DOMAIN}" ];
    };
}
