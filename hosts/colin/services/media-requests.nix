# Request-driven media library at https://requests.electronerds.com
#
# Seerr submits requests to Radarr (movies) and Sonarr (series). Prowlarr holds
# indexer configuration, and qBittorrent performs the downloads. Completed files
# are moved into the existing ZFS-backed Videos library; Downloads is persistent
# storage rather than an expiring streaming cache.
#
# qBittorrent owns the single Proton network namespace. Stremio and Polyfin are
# disabled; their data is retained for recovery.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  constants = import ../constants.nix;
  seerrNginxConfig = config.sops.templates."seerr-nginx.conf".path;
  inherit (import ../utils/convert.nix { inherit lib; }) convertToEnvFile;
  mkSSOVirtualHost = import ../utils/nginx-sso-helper.nix;

  BITTORRENT_UID = 8005;
  RADARR_UID = 8010;
  SONARR_UID = 8011;
  PROWLARR_UID = 8012;
  SEERR_UID = 8013;
  GID = 100;

  # Podman DNS is disabled on this host. Use stable addresses on the existing
  # podman network for container-to-container API calls.
  JELLYFIN_IP = "10.88.0.1";
  SEERR_IP = "10.88.0.90";
  RADARR_IP = "10.88.0.91";
  SONARR_IP = "10.88.0.92";
  PROWLARR_IP = "10.88.0.93";

  SEERR_PORT = 5055;
  SEERR_HOST_PORT = 18089;
  RADARR_PORT = 7878;
  RADARR_HOST_PORT = 17878;
  SONARR_PORT = 8989;
  SONARR_HOST_PORT = 18989;
  PROWLARR_PORT = 9696;
  PROWLARR_HOST_PORT = 19696;
  # Keep the WebUI on its existing port; Stremio is no longer in this namespace.
  QBIT_WEBUI_PORT = 8005;
  QBIT_WEBUI_HOST_PORT = 8005;

  # Reviewed image manifests; pin them so update-containers cannot silently
  # change the request/download stack underneath an existing configuration.
  QBIT_IMAGE = "lscr.io/linuxserver/qbittorrent@sha256:5f60c84225b8798b5e5d80773b5f9788858062ae925984be76718bea912f32a7";
  RADARR_IMAGE = "lscr.io/linuxserver/radarr@sha256:19c62708aa10459ab1a71261e0b3d4827f619a08a6b0d9b10deea854b587f25a";
  SONARR_IMAGE = "lscr.io/linuxserver/sonarr@sha256:d6bac2bcea29983e4588289bfcea8264639a7f2fce5d2a71af2c4283c15e9293";
  PROWLARR_IMAGE = "lscr.io/linuxserver/prowlarr@sha256:1e7ebf860496bf38d1fd2886a8589ec13b833f56f41e5a02f2ced826292673ae";
  SEERR_IMAGE = "ghcr.io/seerr-team/seerr@sha256:aadee014b40e28cf9aa4928bc9d1183a6eb08f8c44d543cddc9efdcb16549be2";

  # Next.js renders title pages by calling Seerr's own API over loopback. Those
  # calls forward browser cookies, not nginx's X-API-Key header, so they fail
  # with 401 and the UI shows "Oops". Add the key only to loopback Seerr API
  # requests; do not add it to Jellyfin, TMDB, or other outbound requests.
  # The key remains in the sops-rendered environment file, never in this file.
  seerrSsrAuth = builtins.toFile "seerr-ssr-auth.js" ''
    const http = require('http');
    const https = require('https');
    const apiKey = process.env.API_KEY;

    function isLocalSeerrRequest(options) {
      if (!options || typeof options !== 'object') return false;
      const hostname = options.hostname || options.host;
      const port = Number(options.port) || 5055;
      return (hostname === 'localhost' || hostname === '127.0.0.1') && port === 5055;
    }

    function wrapRequest(request) {
      return function (...args) {
        const options = args[0];
        if (apiKey && isLocalSeerrRequest(options)) {
          args[0] = {
            ...options,
            headers: { ...options.headers, 'X-API-Key': apiKey },
          };
        }
        return request.apply(this, args);
      };
    }

    http.request = wrapRequest(http.request);
    https.request = wrapRequest(https.request);
  '';

  # Reconcile qBittorrent's WebUI settings both at activation and immediately
  # before the container starts. The latter matters because qBittorrent can
  # rewrite its config from in-memory preferences during a running-container
  # restart, discarding a live file edit.
  qbitWebuiConfigScript = pkgs.writeShellScriptBin "qbit-webui-config" ''
    set -euo pipefail

    qbit_conf="/electronerds/ds-private/bittorrent/config/qBittorrent/qBittorrent.conf"
    if [ -f "$qbit_conf" ]; then
      ${pkgs.gnused}/bin/sed -i -e '/^ServerDomains=/d' -e '/^ReverseProxySupportEnabled=/d' -e '/^SessionTimeout=/d' "$qbit_conf"
      if ${pkgs.gnugrep}/bin/grep -q '^\[WebUI\]$' "$qbit_conf"; then
        ${pkgs.gnused}/bin/sed -i '/^\[WebUI\]$/a ReverseProxySupportEnabled=true\nServerDomains=*\nSessionTimeout=86400' "$qbit_conf"
      else
        printf '\n[WebUI]\nReverseProxySupportEnabled=true\nServerDomains=*\nSessionTimeout=86400\n' >>"$qbit_conf"
      fi
    else
      ${pkgs.coreutils}/bin/mkdir -p /electronerds/ds-private/bittorrent/config/qBittorrent
      printf '[WebUI]\nReverseProxySupportEnabled=true\nServerDomains=*\nSessionTimeout=86400\n' >"$qbit_conf"
    fi
    ${pkgs.coreutils}/bin/chown ${toString BITTORRENT_UID}:${toString GID} "$qbit_conf"
  '';
in
{
  users.users = {
    bittorrent = {
      uid = BITTORRENT_UID;
      group = "users";
      isNormalUser = true;
    };
    radarr = {
      uid = RADARR_UID;
      group = "users";
      isNormalUser = true;
    };
    sonarr = {
      uid = SONARR_UID;
      group = "users";
      isNormalUser = true;
    };
    prowlarr = {
      uid = PROWLARR_UID;
      group = "users";
      isNormalUser = true;
    };
    seerr = {
      uid = SEERR_UID;
      group = "users";
      isNormalUser = true;
    };
  };

  # The qBittorrent password and Seerr API key are runtime secrets. They are
  # rendered into env files by sops; no password or key is written to the Nix
  # store or printed in container logs by this module.
  sops.secrets.seerr_api_key = {
    sopsFile = ../secrets/app-auth.yaml;
    owner = "root";
    mode = "0600";
  };
  sops.templates."bittorrent.env".content = convertToEnvFile {
    PASSWORD = "${config.sops.placeholder.qbittorrent_webui_password}";
  };
  sops.templates."seerr.env".content = convertToEnvFile {
    API_KEY = "${config.sops.placeholder.seerr_api_key}";
  };
  # nginx-sso authenticates the browser; Seerr's own session middleware also
  # accepts its API key. Render the header into a root-only runtime include so
  # the key never enters the Nix store or the repository. This is the single-user
  # Seerr vhost, not a general API-key proxy for other apps.
  sops.templates."seerr-nginx.conf".content = ''
    proxy_set_header X-API-Key "${config.sops.placeholder.seerr_api_key}";
  '';
  sops.templates."seerr-nginx.conf".group = config.services.nginx.group;
  sops.templates."seerr-nginx.conf".mode = "0640";

  virtualisation.oci-containers.containers = {
    bittorrent = {
      hostname = "bittorrent";
      image = QBIT_IMAGE;
      autoStart = true;
      # qBittorrent owns the single Proton namespace after Stremio removal.
      ports = [
        "127.0.0.1:${toString QBIT_WEBUI_HOST_PORT}:${toString QBIT_WEBUI_PORT}"
        "127.0.0.1:6882:6882/tcp"
        "127.0.0.1:6882:6882/udp"
      ];
      volumes = [
        "/electronerds/ds-private/bittorrent/config:/config"
        "/electronerds/ds-private/Downloads:/downloads"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = toString BITTORRENT_UID;
        PGID = toString GID;
        WEBUI_PORT = toString QBIT_WEBUI_PORT;
        TORRENTING_PORT = "6882";
        UMASK = "002";
      };
      environmentFiles = [ config.sops.templates."bittorrent.env".path ];
      extraOptions = [
        "--ip=10.88.0.94"
        "--dns=${constants.PROTON_DNS_IPV4}"
      ];
    };

    radarr = {
      hostname = "radarr";
      image = RADARR_IMAGE;
      autoStart = true;
      ports = [ "127.0.0.1:${toString RADARR_HOST_PORT}:${toString RADARR_PORT}" ];
      volumes = [
        "/electronerds/ds-private/radarr/config:/config"
        "/electronerds/ds-private/Downloads:/downloads"
        "/electronerds/ds-private/Videos:/media"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = toString RADARR_UID;
        PGID = toString GID;
      };
      extraOptions = [ "--ip=${RADARR_IP}" ];
    };

    sonarr = {
      hostname = "sonarr";
      image = SONARR_IMAGE;
      autoStart = true;
      ports = [ "127.0.0.1:${toString SONARR_HOST_PORT}:${toString SONARR_PORT}" ];
      volumes = [
        "/electronerds/ds-private/sonarr/config:/config"
        "/electronerds/ds-private/Downloads:/downloads"
        "/electronerds/ds-private/Videos:/media"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = toString SONARR_UID;
        PGID = toString GID;
      };
      extraOptions = [ "--ip=${SONARR_IP}" ];
    };

    prowlarr = {
      hostname = "prowlarr";
      image = PROWLARR_IMAGE;
      autoStart = true;
      ports = [ "127.0.0.1:${toString PROWLARR_HOST_PORT}:${toString PROWLARR_PORT}" ];
      volumes = [ "/electronerds/ds-private/prowlarr/config:/config" ];
      environment = {
        TZ = "Europe/London";
        PUID = toString PROWLARR_UID;
        PGID = toString GID;
      };
      extraOptions = [ "--ip=${PROWLARR_IP}" ];
    };

    seerr = {
      hostname = "seerr";
      image = SEERR_IMAGE;
      autoStart = true;
      ports = [ "127.0.0.1:${toString SEERR_HOST_PORT}:${toString SEERR_PORT}" ];
      volumes = [
        "/electronerds/ds-private/seerr/config:/app/config"
        "${seerrSsrAuth}:/usr/local/bin/seerr-ssr-auth.js:ro"
      ];
      environment = {
        TZ = "Europe/London";
        CONFIG_DIRECTORY = "/app/config";
        NODE_OPTIONS = "--require=/usr/local/bin/seerr-ssr-auth.js";
      };
      environmentFiles = [ config.sops.templates."seerr.env".path ];
      # The official image defaults to node:node. Run it as the dedicated
      # unprivileged account instead, and give it a stable podman-network IP.
      extraOptions = [
        "--user=${toString SEERR_UID}:${toString GID}"
        "--ip=${SEERR_IP}"
      ];
    };
  };

  # *Arr's browser boundary is nginx-sso. Keep API-key access for Seerr and the
  # local recovery job, but disable each application's own password login.
  systemd.services.podman-radarr.preStart = ''
    if [ -f /electronerds/ds-private/radarr/config/config.xml ]; then
      ${pkgs.python3}/bin/python3 ${./arr-config.py} /electronerds/ds-private/radarr/config/config.xml
    fi
  '';
  systemd.services.podman-sonarr.preStart = ''
    if [ -f /electronerds/ds-private/sonarr/config/config.xml ]; then
      ${pkgs.python3}/bin/python3 ${./arr-config.py} /electronerds/ds-private/sonarr/config/config.xml
    fi
  '';
  systemd.services.podman-prowlarr.preStart = ''
    if [ -f /electronerds/ds-private/prowlarr/config/config.xml ]; then
      ${pkgs.python3}/bin/python3 ${./arr-config.py} /electronerds/ds-private/prowlarr/config/config.xml
    fi
  '';

  # Apply the WebUI settings before qBittorrent reads its config, including
  # after a restart where a running container may otherwise rewrite the file.
  systemd.services.podman-bittorrent.preStart = ''
    ${qbitWebuiConfigScript}/bin/qbit-webui-config
  '';

  # Reconcile Seerr's non-secret Jellyfin availability settings before every
  # start. This keeps the pinned address, enabled libraries, and 5-minute
  # availability sync deterministic across boots and restarts.
  systemd.services.podman-seerr = {
    preStart = ''
      if [ -f /electronerds/ds-private/seerr/config/settings.json ]; then
        ${pkgs.python3}/bin/python3 ${./seerr-settings.py} /electronerds/ds-private/seerr/config/settings.json ${config.sops.secrets.seerr_api_key.path}
      fi
    '';
  };

  # Retry stalled torrents linked to a *Arr queue entry, plus orphaned Sonarr
  # torrents with an unambiguous series match. Files are always preserved. The
  # password is passed as a systemd credential; it is not written to the Nix
  # store or printed in logs. This is a lightweight network API job, so
  # it can run during quiet hours without spinning up disks or using CPU heavily.
  systemd.services.media-download-recovery = {
    description = "Retry stalled Sonarr/Radarr metadata downloads";
    after = [
      "network-online.target"
      "podman-bittorrent.service"
      "podman-radarr.service"
      "podman-sonarr.service"
    ];
    wants = [
      "network-online.target"
      "podman-bittorrent.service"
      "podman-radarr.service"
      "podman-sonarr.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "admin";
      Group = "users";
      ExecStart = "${pkgs.python3}/bin/python3 ${./media-download-recovery.py} --password-file %d/qbittorrent_webui_password";
      LoadCredential = "qbittorrent_webui_password:${config.sops.secrets.qbittorrent_webui_password.path}";
      TimeoutStartSec = "300";
      Restart = "on-failure";
      RestartSec = "5min";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };

  systemd.timers.media-download-recovery = {
    description = "Periodic stalled metadata download recovery";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "media-download-recovery.service";
      OnCalendar = "*:0/5";
      Persistent = true;
      RandomizedDelaySec = "2min";
    };
  };

  # Request missing monitored episodes directly instead of relying on the
  # series-wide search, which can reject valid releases as "wrong season".
  # Episodes already queued or searched within the last 15 minutes are skipped.
  systemd.services.media-auto-search = {
    description = "Periodically request missing Sonarr episodes";
    after = [
      "network-online.target"
      "podman-sonarr.service"
    ];
    wants = [
      "network-online.target"
      "podman-sonarr.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "admin";
      Group = "users";
      ExecStart = "${pkgs.python3}/bin/python3 ${./media-auto-search.py}";
      TimeoutStartSec = "300";
      Restart = "on-failure";
      RestartSec = "5min";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };

  systemd.timers.media-auto-search = {
    description = "Periodic missing-episode searches";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "media-auto-search.service";
      OnCalendar = "*:0/15";
      Persistent = true;
      RandomizedDelaySec = "2min";
    };
  };

  # First boot and every subsequent activation reconcile accounts, API keys and
  # application settings without a browser-driven setup flow. All secrets remain
  # in sops runtime files; the service prints status only.
  systemd.services.media-provision = {
    description = "Provision Jellyfin, Seerr, *Arr and qBittorrent accounts and APIs";
    wantedBy = [ "multi-user.target" ];
    after = [
      "kanidm.service"
      "podman-jellyfin.service"
      "podman-bittorrent.service"
      "podman-radarr.service"
      "podman-sonarr.service"
      "podman-prowlarr.service"
      "podman-seerr.service"
      "media-vpn.service"
    ];
    wants = [
      "podman-jellyfin.service"
      "podman-bittorrent.service"
      "podman-radarr.service"
      "podman-sonarr.service"
      "podman-prowlarr.service"
      "podman-seerr.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "300";
      ExecStart = ''
        ${pkgs.python3}/bin/python3 ${./media-provision.py} \
          --kanidm-cli ${config.services.kanidm.package}/bin/kanidm \
          --kanidm-password-file ${config.sops.secrets.kanidm_idm_admin_password.path} \
          --seerr-api-key-file ${config.sops.secrets.seerr_api_key.path} \
          --qbit-password-file ${config.sops.secrets.qbittorrent_webui_password.path}
      '';
    };
  };

  services.nginx.virtualHosts = {
    "requests.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString SEERR_HOST_PORT}";
      extraLocationConfig = "include ${seerrNginxConfig};";
    };
    "radarr.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString RADARR_HOST_PORT}";
    };
    "sonarr.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString SONARR_HOST_PORT}";
    };
    "prowlarr.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString PROWLARR_HOST_PORT}";
    };
    "torrents.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString QBIT_WEBUI_HOST_PORT}";
      recommendedProxySettings = false;
      extraLocationConfig = ''
        include ${config.sops.templates."qbittorrent-nginx.conf".path};
        proxy_set_header Host $proxy_host;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-Proto $scheme;
      '';
    };
  };

  system.activationScripts.media-requests-init = ''
    if mountpoint -q /electronerds/ds-private; then
      # Migrate the existing qBittorrent configuration once. The old /srv tree
      # remains untouched for recovery; subsequent activations never overwrite
      # the new tree from the old one.
      if [ -d /srv/bittorrent/config ] && [ ! -f /electronerds/ds-private/bittorrent/config/qBittorrent/qBittorrent.conf ]; then
        mkdir -p /electronerds/ds-private/bittorrent/config
        cp -a /srv/bittorrent/config/. /electronerds/ds-private/bittorrent/config/
      fi
      mkdir -p /electronerds/ds-private/Videos/Movies /electronerds/ds-private/Videos/TV /electronerds/ds-private/Downloads
      for spec in \
        "bittorrent:${toString BITTORRENT_UID}" \
        "radarr:${toString RADARR_UID}" \
        "sonarr:${toString SONARR_UID}" \
        "prowlarr:${toString PROWLARR_UID}" \
        "seerr:${toString SEERR_UID}"; do
        name="''${spec%%:*}"
        uid="''${spec##*:}"
        base="/electronerds/ds-private/$name"
        mkdir -p "$base/config"
        if [ "$(stat -c %u "$base")" != "$uid" ]; then
          chown -R "$uid:${toString GID}" "$base"
        else
          chown "$uid:${toString GID}" "$base/config"
        fi
      done
    else
      echo "media-requests-init: /electronerds/ds-private not mounted - skipping (ZFS down?)" >&2
    fi

    # The existing library is group-readable by Jellyfin. These two root
    # directories need group-write so Radarr/Sonarr can create completed media;
    # do not recursively chown the user's existing library.
    for dir in /electronerds/ds-private/Videos/Movies /electronerds/ds-private/Videos/TV /electronerds/ds-private/Downloads; do
      if [ -d "$dir" ]; then
        chgrp users "$dir"
        chmod 0775 "$dir"
      fi
    done

    # qBittorrent 5.3 uses ServerDomains for HTTP Host validation. nginx and
    # the Radarr/Sonarr containers use different names/ports, so permit those
    # proxy requests without weakening its password authentication. LSIO also
    # enables ReverseProxySupportEnabled; keep both settings idempotent here.
    # Its WebUI session otherwise expires after the default one hour; keep it
    # at the same 24-hour minimum as the other browser sessions.
    ${qbitWebuiConfigScript}/bin/qbit-webui-config

    # Public UDP trackers improve peer discovery for magnets that arrive without
    # a useful tracker list. Announce to every tracker/tier rather than relying
    # on DHT alone. qBittorrent 5.3 reads these under [BitTorrent] and stores
    # AdditionalTrackers with escaped newline separators; the update is
    # idempotent and removes stale legacy values. No credentials are read or printed.
    ${pkgs.python3}/bin/python3 ${./bittorrent-trackers.py} /electronerds/ds-private/bittorrent/config/qBittorrent/qBittorrent.conf
  '';

}
