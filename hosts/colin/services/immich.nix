{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

let
  constants = import ../constants.nix;

  # Stage 1 keeps password login as a fallback so the current admin can
  # link the built-in Kanidm account without being locked out. Stage 2 is only
  # for use after the link and a fresh OIDC login have been verified (see
  # ../utils/immich-oidc-runbook.md).
  oidcStage = "cutover";
  oidcCutover = oidcStage == "cutover";
  photosProxyLocation = {
    proxyPass = "http://127.0.0.1:2283";
    recommendedProxySettings = true;
    proxyWebsockets = true;
    extraConfig = ''
      client_max_body_size 50000M;
      proxy_read_timeout   600s;
      proxy_send_timeout   600s;
      send_timeout         600s;
    '';
  };
in
{
  services.immich = {
    enable = true;
    host = "127.0.0.1";
    port = 2283;
    accelerationDevices = null;
    database = {
      enable = false;
    };
    mediaLocation = "/electronerds/ds-photos/immich";
    openFirewall = true;

    # Immich 3.3.3 reads system config from this complete runtime file, rather
    # than from per-variable OAuth environment overrides. The _secret path is
    # rendered from the existing sops secret by the NixOS module at service
    # start; the value is never embedded in this file or the Nix store.
    # Kanidm 1.11 uses standard claims; do not add custom claimMaps here.
    settings = {
      # Preserve the live defaults when moving from database config to a file.
      # The NixOS submodule's own default for this field is false.
      newVersionCheck.enabled = true;
      # The only non-default value in the existing database-backed config. Keep
      # it explicitly when switching from the database to the config file.
      server.externalDomain = "https://photos.${constants.BASE_DOMAIN}";
      oauth = {
        autoLaunch = oidcCutover;
        autoRegister = true;
        buttonText = "Login with Kanidm";
        clientId = "immich";
        clientSecret._secret = config.sops.secrets.immich_oidc_client_secret.path;
        enabled = true;
        issuerUrl = "https://kanidm.${constants.BASE_DOMAIN}/oauth2/openid/immich";
        profileSigningAlgorithm = "none";
        # Kanidm's groups claim contains SPNs, not Immich's literal admin/user
        # roles. Leave role mapping unset so the linked existing admin is preserved.
        roleClaim = "immich_role";
        scope = "openid email profile groups";
        signingAlgorithm = "ES256";
        storageLabelClaim = "preferred_username";
        timeout = 30000;
        tokenEndpointAuthMethod = "client_secret_post";
      };
      # This remains true in the link stage. The runbook requires a linked
      # admin and a fresh OIDC login before oidcStage can become "cutover".
      passwordLogin.enabled = !oidcCutover;
    };
  };

  # The `immich` role owns the database but is not a superuser, and
  # services.immich.database is off (external PG). Immich 3 needs the vchord
  # extension created before it starts; do it as postgres, idempotently.
  # journalctl -u immich-vectorchord-init
  systemd.services.immich-vectorchord-init = {
    description = "Create the VectorChord extension in the Immich database";
    wantedBy = [ "multi-user.target" ];
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    before = [ "immich-server.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.postgresql_16}/bin/psql -d immich -v ON_ERROR_STOP=1 \
        -c 'CREATE EXTENSION IF NOT EXISTS vchord CASCADE;'
    '';
  };

  # Order the server behind it, and fail fast rather than let Immich spin on a
  # database without the extension.
  systemd.services.immich-server = {
    requires = [ "immich-vectorchord-init.service" ];
    after = [ "immich-vectorchord-init.service" ];
  };

  system.activationScripts.immich-dir = ''
    mkdir -p /electronerds/ds-photos/immich
    chown immich:immich /electronerds/ds-photos/immich
  '';

  users.users.immich.extraGroups = [
    "video"
    "render"
  ];

  # Native Immich OIDC replaces nginx-sso on this vhost in both stages. The
  # link stage's password login is only a fallback until the runbook's fresh
  # OIDC verification succeeds; autoRegister permits new regular users.
  services.nginx.virtualHosts."photos.${constants.BASE_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;
    locations."/" = photosProxyLocation;
  };
}
