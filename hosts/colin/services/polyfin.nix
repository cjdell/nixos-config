# Polyfin: Stremio addons exposed through the Jellyfin API at
# https://polyfin.electronerds.com
{
  config,
  lib,
  pkgs,
  ...
}:

let
  constants = import ../constants.nix;

  POLYFIN_PORT = 8096;
  # This port is published by stremio.nix, not by polyfin. Podman discards
  # port mappings on a container using --network=container:stremio.
  HOST_PORT = 18088;
  # Polyfin 0.137.0, reviewed 2026-12-23. Pin the multi-architecture OCI
  # index so update-containers cannot silently change the application.
  IMAGE = "ghcr.io/moodiness/polyfin@sha256:308ff5d7b9432c1b7c594b1b146a5b8c948198d0bce7a9749588954495f05827";

  # The browser login shows only Polyfin's Kanidm button. Native TV clients
  # cannot use that browser button, so Quick Connect remains enabled in
  # Polyfin's server settings for them; this stylesheet hides it only in the
  # web player. Password login, the user list and the other stock choices are
  # hidden too. The provider button is inserted by Polyfin's own script in the
  # separate .readOnlyContent element. This is not a redirect: an existing
  # web-player session can still open /web/#/home normally.
  loginOnlyCss = ''
    #loginPage .manualLoginForm,
    #loginPage .visualLoginForm,
    #loginPage .btnManual,
    #loginPage .btnQuick,
    #loginPage .btnForgotPassword,
    #loginPage .btnSelectServer {
      display: none !important;
    }
  '';

  webLoginProxy = {
    proxyPass = "http://127.0.0.1:${toString HOST_PORT}";
    recommendedProxySettings = false;
    proxyWebsockets = true;
    extraConfig = ''
      proxy_set_header Host 127.0.0.1:${toString POLYFIN_PORT};
      proxy_set_header X-Forwarded-Host $host;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Real-IP $remote_addr;
      # The upstream index is HTML and is served without compression here so
      # nginx can add the login-only stylesheet before </head>.
      proxy_set_header Accept-Encoding "";
      sub_filter_types text/html;
      sub_filter '</head>' '<style>${loginOnlyCss}</style></head>';
      sub_filter_once on;
    '';
  };
  adminApiProxy = {
    proxyPass = "http://127.0.0.1:${toString HOST_PORT}";
    recommendedProxySettings = false;
    extraConfig = ''
      # Admin API browser requests carry the public Origin. Polyfin's
      # same-origin check compares it with the upstream Host, so the admin
      # API prefix passes the public host instead of the loopback Host used
      # for the admin page and first-run setup/restore.
      proxy_set_header Host $host;
      proxy_set_header X-Forwarded-Host $host;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Real-IP $remote_addr;
    '';
  };
  # First-run setup and restore must remain usable before Polyfin has any
  # public-name settings. Keep this prefix on the accepted loopback Host;
  # the /admin/api/ prefix below handles the remaining admin API routes.
  setupProxy = {
    proxyPass = "http://127.0.0.1:${toString HOST_PORT}";
    recommendedProxySettings = false;
    extraConfig = ''
      proxy_set_header Host 127.0.0.1:${toString POLYFIN_PORT};
      proxy_set_header X-Forwarded-Host $host;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header X-Real-IP $remote_addr;
    '';
  };
in
{
  virtualisation.oci-containers.containers.polyfin = {
    hostname = "polyfin";
    image = IMAGE;
    autoStart = true;
    # Joining Stremio's network namespace is what makes the single shared
    # Proton wg1 tunnel available to Polyfin. No second tunnel is created.
    # dependsOn also orders and requires podman-stremio.service.
    dependsOn = [ "stremio" ];
    volumes = [
      # Embedded PostgreSQL, addon state, cache and backups stay on ZFS.
      "/electronerds/ds-private/polyfin/data:/data"
      # Optional local sources; addons remain the primary library source.
      "/electronerds/ds-private/Videos:/media/videos:ro"
      "/electronerds/ds-private/Downloads:/media/downloads:ro"
    ];
    environment = {
      TZ = "Europe/London";
      POLYFIN_DATABASE = "embedded";
      POLYFIN_LISTEN = ":${toString POLYFIN_PORT}";
    };
    environmentFiles = [
      config.sops.templates."polyfin.env".path
    ];
    extraOptions = [
      "--network=container:stremio"
      # Match Polyfin's documented single-container hardening.
      "--read-only"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges:true"
      "--stop-timeout=60"
      # Use the same render device/group as the existing Jellyfin container
      # for optional hardware transcoding.
      "--device=/dev/dri/renderD128"
      "--group-add=${toString constants.RENDER_GID}"
    ];
  };

  # A Stremio restart replaces its network namespace. Restart Polyfin with it
  # so it rejoins the new namespace rather than retaining the old tunnel.
  systemd.services.podman-polyfin = {
    after = [ "media-vpn.service" ];
    requires = [ "media-vpn.service" ];
    partOf = [ "podman-stremio.service" ];
  };

  # Polyfin has its own Jellyfin-compatible accounts and API. Do not use
  # nginx-sso here: native Jellyfin clients cannot complete a browser OIDC
  # redirect. Polyfin's own login is the boundary; the published port remains
  # loopback-only so it cannot bypass the public vhost.
  services.nginx.virtualHosts."polyfin.${constants.BASE_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;
    extraConfig = ''
      client_max_body_size 100M;
      proxy_connect_timeout 300;
      proxy_send_timeout 360;
      proxy_read_timeout 360;
      send_timeout 360;
    '';
    locations."/admin/api/setup" = setupProxy;
    locations."/admin/api/" = adminApiProxy;
    locations."= /web/" = webLoginProxy;
    locations."= /web/index.html" = webLoginProxy;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString HOST_PORT}";
      # Keep the explicit Host/X-Forwarded-* headers below; the recommended
      # include would restore Host $host after them and defeat the loopback
      # Host needed during Polyfin's first-run setup.
      recommendedProxySettings = false;
      proxyWebsockets = true;
      extraConfig = ''
        # Polyfin validates Host against its configured public names. Before
        # the first administrator exists there are none yet, so present its
        # own loopback address (which Polyfin accepts) and preserve the public
        # name in X-Forwarded-Host for generated Jellyfin URLs.
        proxy_set_header Host 127.0.0.1:${toString POLYFIN_PORT};
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Real-IP $remote_addr;
      '';
    };
  };

  # Apply native Kanidm OIDC after the one-time first-admin bootstrap. The
  # client secret remains in the sops runtime file.
  systemd.services.polyfin-oidc-configure = {
    description = "Apply Polyfin native Kanidm OIDC settings after first-admin setup";
    after = [ "podman-polyfin.service" ];
    requires = [ "podman-polyfin.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = ''
        ${pkgs.python3}/bin/python3 ${../utils/polyfin-oidc.py} \
          --base-url http://127.0.0.1:${toString HOST_PORT} \
          --credentials-file /root/polyfin-admin-credentials.json \
          --oidc-secret-file ${config.sops.secrets.polyfin_oidc_client_secret.path}
      '';
    };
  };

  system.activationScripts.polyfin-init = ''
    # Only act when the ZFS dataset is mounted; otherwise mkdir would create
    # a shadow tree on the root filesystem that is hidden when ZFS returns.
    if mountpoint -q /electronerds/ds-private; then
      base=/electronerds/ds-private/polyfin
      mkdir -p "$base/data"
      # The image runs as UID/GID 65532. Heal only a newly created/restored
      # tree; normal activations do not recursively rewrite the database.
      if [ "$(stat -c %u "$base/data")" != "65532" ]; then
        chown -R 65532:65532 "$base/data"
      else
        chown 65532:65532 "$base/data"
      fi
    else
      echo "polyfin-init: /electronerds/ds-private not mounted - skipping (ZFS down?)" >&2
    fi
  '';
}
