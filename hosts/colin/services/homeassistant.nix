{ config, pkgs, ... }:

let
  constants = import ../constants.nix;
  # hass-oidc-auth v1.4.0. Keep the source archive for Colin's narrow
  # local-provider enforcement patch, and the release ZIP for the built CSS
  # (the source tarball intentionally omits static/style.css).
  homeAssistantOidcSource = pkgs.fetchurl {
    url = "https://github.com/christiaangoossens/hass-oidc-auth/archive/refs/tags/v1.4.0.tar.gz";
    hash = "sha256-wOTWoRepUIhtY9HnI6AwxXzuBOvvlLvqxemKwRu+yco=";
  };
  homeAssistantOidcRelease = pkgs.fetchurl {
    url = "https://github.com/christiaangoossens/hass-oidc-auth/releases/download/v1.4.0/hass-oidc-auth.zip";
    hash = "sha256-sNJ7gSjMyb3Knwli/V+kTFx5DDT6bAGFG3OorEtDoPs=";
  };
in
{
  users.users.homeassistant = {
    uid = constants.HOME_ASSISTANT;
    group = "users";
    isNormalUser = true;
  };

  virtualisation.oci-containers.containers = {
    homeassistant = {
      hostname = "homeassistant";
      image = "linuxserver/homeassistant";
      autoStart = true;
      volumes = [
        "/srv/homeassistant/config:/config"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = "${toString constants.HOME_ASSISTANT}";
        PGID = "100";
      };
      extraOptions = [
        # Preserve existing HA integration behavior. Native auth_oidc handles
        # Kanidm login; networking.nix closes non-loopback access to :8123.
        "--network=host"
        "--dns=127.0.0.1"
        # The host's /etc/hosts entry is not inherited by this container.
        # Kanidm listens on loopback, so use the same address here.
        "--add-host=kanidm.${constants.BASE_DOMAIN}:127.0.0.1"
      ];
    };
  };

  # Reconcile immediately before every HA start. The helper reads the sops
  # runtime file as root, but never places the value in the Nix store, an
  # environment variable, or command-line arguments. A failure fails closed:
  # HA is not started without the intended OIDC configuration.
  systemd.services.podman-homeassistant = {
    restartTriggers = [
      homeAssistantOidcSource
      homeAssistantOidcRelease
      ../utils/homeassistant-oidc.py
      config.sops.secrets.home_assistant_oidc_client_secret.path
    ];
    preStart = ''
      ${pkgs.python3}/bin/python3 ${../utils/homeassistant-oidc.py} \
        ${homeAssistantOidcSource} \
        ${homeAssistantOidcRelease} \
        /srv/homeassistant/config \
        ${config.sops.secrets.home_assistant_oidc_client_secret.path} \
        ${toString constants.HOME_ASSISTANT} 100
    '';
  };

  # journalctl -u homeassistant-hacs-install -b
  systemd.services.homeassistant-hacs-install =
    let
      homeassistant-hacs = (
        pkgs.writeShellScriptBin "homeassistant-hacs" ''
          ${pkgs.coreutils-full}/bin/sleep 5

          ${pkgs.wget}/bin/wget -O /srv/homeassistant/hacs.zip https://github.com/hacs/integration/releases/latest/download/hacs.zip
          rm -rf /srv/homeassistant/config/custom_components/hacs
          mkdir -p /srv/homeassistant/config/custom_components/hacs
          ${pkgs.unzip}/bin/unzip /srv/homeassistant/hacs.zip -d /srv/homeassistant/config/custom_components/hacs
          rm /srv/homeassistant/hacs.zip
        ''
      );
    in
    {
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      before = [ "podman-homeassistant.service" ];
      wantedBy = [ "podman-homeassistant.service" ];
      requiredBy = [ "podman-homeassistant.service" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${homeassistant-hacs}/bin/homeassistant-hacs";

        User = "homeassistant";
        Group = "users";
      };
    };

  # HA's auth_oidc component is the authentication boundary. Do not wrap this
  # vhost in nginx-sso: that would add a second, non-native login boundary and
  # obscure the app-side enforcement of the local provider removal.
  services.nginx.virtualHosts."homeassistant.${constants.BASE_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;
    serverAliases = [ "homeassistant.www.${constants.BASE_DOMAIN}" ];
    extraConfig = ''
      client_max_body_size        100M;
      proxy_connect_timeout       300;
      proxy_send_timeout          300;
      proxy_read_timeout          300;
      send_timeout                300;
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString constants.HOME_ASSISTANT}";
      recommendedProxySettings = true;
      proxyWebsockets = true;
    };
  };
}
