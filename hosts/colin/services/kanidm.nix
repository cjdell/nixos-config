{
  config,
  pkgs,
  kanidmOldPkgs,
  ...
}:

let
  constants = import ../constants.nix;
  KANIDM_DOMAIN = "kanidm.${constants.BASE_DOMAIN}";
  KANIDM_PORT = 8999;
  kanidm_pkg = kanidmOldPkgs.kanidm_1_11.withSecretProvisioning.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      ../utils/kanidm-session-expiry.patch
      ../utils/kanidm-weak-passwords.patch
    ];
  });
  kanidmCli = "${kanidm_pkg}/bin/kanidm";
  appScopes = [
    "email"
    "openid"
    "profile"
    "groups"
  ];
  kanidmOauth2SessionPolicy = pkgs.writeShellScript "kanidm-oauth2-session-policy" ''
    set -euo pipefail

    mkdir -p /tmp/opencode
    workdir="$(mktemp -d /tmp/opencode/kanidm-oauth2-session-policy.XXXXXX)"
    trap 'rm -rf "$workdir"' EXIT
    export HOME="$workdir"
    export KANIDM_URL="https://kanidm.${constants.BASE_DOMAIN}"
    export KANIDM_NAME="idm_admin"
    export KANIDM_ACCEPT_INVALID_CERTS="true"
    export KANIDM_PASSWORD="$(< ${config.sops.secrets.kanidm_idm_admin_password.path})"

    ${kanidmCli} login >/dev/null

    # Only the built-in admin may generate password resets for other people.
    # Named persons remain ordinary users and cannot use this privilege group.
    ${kanidmCli} group add-members idm_service_desk admin --name idm_admin >/dev/null

    # Colin deliberately permits password-only accounts, including weak
    # passwords. The package patch honours KANIDM_ALLOW_WEAK_PASSWORDS in the
    # server process; these group policies also remove Kanidm's MFA default.
    for group in idm_all_persons idm_all_accounts; do
      ${kanidmCli} group account-policy auth-expiry "$group" 86400 --name idm_admin >/dev/null
      ${kanidmCli} group account-policy credential-type-minimum "$group" any --name idm_admin >/dev/null
      ${kanidmCli} group account-policy password-minimum-length "$group" 1 --name idm_admin >/dev/null
    done

    for client in immich home-assistant polyfin jellyfin nginx-sso; do
      ${kanidmCli} system oauth2 set-refresh-token-expiry "$client" 86400 >/dev/null
    done
  '';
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
        # The media provisioner uses a dedicated service account for unattended
        # Jellyfin API access. Do not remove that account on every Kanidm restart;
        # the provisioner reconciles its membership explicitly.
        overwriteMembers = false;
      };
      # Polyfin creates accounts for members of this group. Keep the built-in
      # admin and grant regular user access to Jack; administrator role claims
      # remain separate in the admins group.
      groups.polyfin_users = {
        present = true;
        members = [ "admin" "jack" ];
        overwriteMembers = true;
      };
      extraJsonFile = pkgs.writeText "kanidm-extra.json" "{}";

      # Native application clients. Every Kanidm person receives the standard
      # app scopes through idm_all_persons; the admins map keeps the immutable
      # built-in service account working. Do not create provision.persons.admin.
      # New persons need no app-specific group membership. Kanidm 1.11 does not
      # support the reference's custom claimMaps, so applications use the
      # standard groups claim instead.
      systems.oauth2.immich = {
        present = true;
        public = false;
        displayName = "Immich";
        originUrl = [
          "https://photos.${constants.BASE_DOMAIN}/auth/login"
          "https://photos.${constants.BASE_DOMAIN}/user-settings"
          "app.immich:///oauth-callback"
        ];
        originLanding = "https://photos.${constants.BASE_DOMAIN}/auth/login?autoLaunch=1";
        basicSecretFile = config.sops.secrets.immich_oidc_client_secret.path;
        preferShortUsername = true;
        scopeMaps = {
          admins = appScopes;
          idm_all_persons = appScopes;
        };
      };

      systems.oauth2."home-assistant" = {
        present = true;
        public = false;
        displayName = "Home Assistant";
        originUrl = "https://homeassistant.${constants.BASE_DOMAIN}/auth/oidc/callback";
        originLanding = "https://homeassistant.${constants.BASE_DOMAIN}";
        basicSecretFile = config.sops.secrets.home_assistant_oidc_client_secret.path;
        preferShortUsername = true;
        scopeMaps = {
          admins = appScopes;
          idm_all_persons = appScopes;
        };
      };

      systems.oauth2.polyfin = {
        present = true;
        public = false;
        displayName = "Polyfin";
        originUrl = "https://polyfin.${constants.BASE_DOMAIN}/admin/api/provider/callback";
        originLanding = "https://polyfin.${constants.BASE_DOMAIN}/";
        basicSecretFile = config.sops.secrets.polyfin_oidc_client_secret.path;
        preferShortUsername = true;
        scopeMaps = {
          # Every person can use Polyfin; the admins map keeps the built-in
          # service account working as well. Role claims remain separate.
          admins = appScopes;
          idm_all_persons = appScopes;
        };
      };

      systems.oauth2.jellyfin = {
        present = true;
        public = false;
        displayName = "Jellyfin";
        originUrl = [
          "https://tv.${constants.BASE_DOMAIN}/sso/OID/redirect/jellyfin"
          "https://tv.${constants.BASE_DOMAIN}/sso/OID/r/jellyfin"
        ];
        originLanding = "https://tv.${constants.BASE_DOMAIN}/web/index.html#/login";
        basicSecretFile = config.sops.secrets.jellyfin_oidc_client_secret.path;
        preferShortUsername = true;
        scopeMaps = {
          admins = appScopes;
          idm_all_persons = appScopes;
        };
      };

      systems.oauth2."nginx-sso" = {
        present = true;
        public = false;
        displayName = "ElectroNerds";
        originUrl = "https://nginx-sso.${constants.BASE_DOMAIN}/login";
        originLanding = "https://nginx-sso.${constants.BASE_DOMAIN}";
        basicSecretFile = config.sops.secrets.nginx_sso_client_secret.path;
        preferShortUsername = true;
        # nginx-sso does not send a PKCE code challenge.
        allowInsecureClientDisablePkce = true;
        scopeMaps = {
          admins = appScopes;
          idm_all_persons = appScopes;
        };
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

  # kanidm-provision does not manage OAuth2 refresh-token lifetimes. Kanidm's
  # default is 16 hours, shorter than the 24-hour web-app session policy.
  systemd.services.kanidm-oauth2-session-policy = {
    description = "Set 24-hour OAuth2 refresh-token lifetimes for Colin web apps";
    wantedBy = [ "multi-user.target" ];
    after = [ "kanidm.service" ];
    requires = [ "kanidm.service" ];
    partOf = [ "kanidm.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = kanidmOauth2SessionPolicy;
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
  # The package patch uses this explicit opt-in to permit password-only
  # accounts with weak passwords and to skip badlist rejection at login.
  systemd.services.kanidm.serviceConfig.Environment = [
    "KANIDM_ALLOW_WEAK_PASSWORDS=1"
  ];

  system.activationScripts.kanidm = ''
    mkdir -p /srv/kanidm
    # Repair a restored tree only when its owner is wrong; normal activations
    # must not recursively rewrite the database.
    if [ "$(stat -c %U /srv/kanidm)" != "kanidm" ]; then
      chown -R kanidm:kanidm /srv/kanidm
      chmod -R g+rwX /srv/kanidm
    else
      chown kanidm:kanidm /srv/kanidm
      chmod g+rwX /srv/kanidm
    fi
  '';

  services.nginx.virtualHosts."${KANIDM_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;

    # Focused browser UI for listing people and creating one-time password
    # reset links. It reuses Kanidm's bearer cookie and v1 API; Kanidm's
    # access controls still decide who may generate another person's reset.
    locations."= /ui/user-admin" = {
      root = "${../kanidm-user-admin}";
      extraConfig = ''
        rewrite ^ /index.html break;
        add_header Cache-Control "no-store";
      '';
    };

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
