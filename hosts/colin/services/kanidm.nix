{
  config,
  pkgs,
  ...
}:

let
  constants = import ../constants.nix;
  KANIDM_DOMAIN = "kanidm.${constants.BASE_DOMAIN}";
  KANIDM_PORT = 8999;
  kanidm_pkg = pkgs.kanidm_1_11.withSecretProvisioning;
in
{
  # The Kanidm service needs to read the ACME private key through nginx's
  # group. The database lives on the root filesystem; no ZFS dataset is
  # required for this new instance.
  users.users.kanidm.extraGroups = [ config.services.nginx.group ];

  services.kanidm = {
    server.enable = true;
    package = kanidm_pkg;

    provision = {
      enable = true;
      adminPasswordFile = config.sops.secrets.kanidm_admin_password.path;
      idmAdminPasswordFile = config.sops.secrets.kanidm_idm_admin_password.path;

      # Do not add a person named admin: on Kanidm 1.11 the built-in admin is
      # an immutable service account. The module's entity assertion does not
      # know that built-in account, so an empty extraJsonFile bypasses only
      # that assertion; the actual membership remains in the normal state.
      groups.admins = {
        present = true;
        members = [ "admin" ];
        overwriteMembers = true;
      };
      extraJsonFile = pkgs.writeText "kanidm-extra.json" "{}";

      systems.oauth2."nginx-sso" = {
        present = true;
        public = false;
        displayName = "NGINX SSO";
        originUrl = "https://nginx-sso.${constants.BASE_DOMAIN}/login";
        originLanding = "https://nginx-sso.${constants.BASE_DOMAIN}";
        basicSecretFile = config.sops.secrets.nginx_sso_client_secret.path;
        preferShortUsername = true;
        # nginx-sso does not send a PKCE code challenge.
        allowInsecureClientDisablePkce = true;
        scopeMaps.admins = [
          "email"
          "openid"
          "profile"
          "groups"
        ];
      };
    };

    server.settings = {
      domain = KANIDM_DOMAIN;
      origin = "https://${KANIDM_DOMAIN}";
      bindaddress = "127.0.0.1:${toString KANIDM_PORT}";
      tls_chain = "/var/lib/acme/${constants.BASE_DOMAIN}/fullchain.pem";
      tls_key = "/var/lib/acme/${constants.BASE_DOMAIN}/key.pem";
      online_backup = {
        schedule = "00 00 * * 1";
        versions = 7;
      };
    };
  };

  environment.systemPackages = [ kanidm_pkg ];
  environment.variables = {
    KANIDM_URL = "https://${KANIDM_DOMAIN}";
    KANIDM_NAME = "idm_admin";
  };

  # The NixOS Kanidm module does not expose db_path directly.
  systemd.services.kanidm.serviceConfig.BindPaths = [
    "/srv/kanidm:/var/lib/kanidm"
  ];

  system.activationScripts.kanidm = ''
    mkdir -p /srv/kanidm
    chown -R kanidm:kanidm /srv/kanidm
    chmod -R g+rwX /srv/kanidm
  '';

  services.nginx.virtualHosts."${KANIDM_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;
    locations."/" = {
      proxyPass = "https://127.0.0.1:${toString KANIDM_PORT}";
      extraConfig = ''
        proxy_ssl_verify off;
        proxy_ssl_server_name on;
        proxy_ssl_name ${constants.BASE_DOMAIN};
      '';
    };
  };
}
