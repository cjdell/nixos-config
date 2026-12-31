# Headless Stremio streaming backend for Polyfin and native clients.
# There is deliberately no public Stremio Web UI vhost or launcher card.
# The API is a separate vhost because native clients do not complete browser
# OIDC; API and Torrentio endpoints remain restricted to trusted ranges.
{
  lib,
  ...
}:

let
  constants = import ../constants.nix;
  API_PORT = 11470;
  TORRENTIO_PROXY_PORT = 8081;
  TORRENTIO_PROXY_HOST_PORT = 18087;
  TORRENTIO_ORDER_PROXY_PORT = 8082;
  # Torrentio quality filters are exclusion lists. Keep explicitly labelled
  # 1080p/720p/480p streams and hide bandwidth-heavy or ambiguous entries.
  TORRENTIO_QUALITY_FILTER = "4k,brremux,other,unknown,cam,scr";
  # Native config segments are separated by '|'. The ordering helper applies
  # readiness, codec and seed-count ranking after Torrentio returns the filtered streams.
  TORRENTIO_STREAM_CONFIG = "qualityfilter=${TORRENTIO_QUALITY_FILTER}|sort=seeders|minseeders=5";

  # Colin's private LAN/fleet/VPN ranges and tailnet; no public address is trusted.
  TRUSTED_RANGES = [
    "192.168.0.0/16"
    "10.0.0.0/8"
    "100.64.0.0/10"
  ];

  # Keep the manifest's asset URLs on the proxy as well. The manifest is
  # pinned to the currently reviewed Torrentio release; stream/configuration
  # requests still pass through to the live addon.
  torrentioManifest = {
    id = "com.stremio.torrentio.addon";
    version = "0.0.15";
    name = "Torrentio";
    description = "Provides torrent streams from scraped torrent providers.";
    catalogs = [ ];
    resources = [
      {
        name = "stream";
        types = [
          "movie"
          "series"
          "anime"
        ];
        idPrefixes = [
          "tt"
          "kitsu"
        ];
      }
    ];
    types = [
      "movie"
      "series"
      "anime"
      "other"
    ];
    background = "https://stremio-api.${constants.BASE_DOMAIN}/torrentio/images/background_v1.jpg";
    logo = "https://stremio-api.${constants.BASE_DOMAIN}/torrentio/images/logo_v1.png";
    behaviorHints = {
      configurable = true;
      configurationRequired = false;
    };
  };
  torrentioManifestJson = builtins.toJSON torrentioManifest;

  # The image only applies localStorage.json to browsers without an existing
  # profile. Keep Cinemeta for browsing and the non-stream addons, but omit
  # WatchHub, Public Domain Movies and Local Files, which also provide streams.
  # Torrentio is appended here so its manifest and proxy URL cannot drift.
  stremioDefaultLocalStorage = builtins.fromJSON (builtins.readFile ./stremio-localStorage.json);
  stremioLocalStorage = stremioDefaultLocalStorage // {
    profile = stremioDefaultLocalStorage.profile // {
      addons = stremioDefaultLocalStorage.profile.addons ++ [
        {
          manifest = torrentioManifest;
          transportUrl = "https://stremio-api.${constants.BASE_DOMAIN}/torrentio/manifest.json";
          flags = {
            official = false;
            protected = false;
          };
        }
      ];
    };
  };
  stremioLocalStorageFile = builtins.toFile "localStorage.json" (builtins.toJSON stremioLocalStorage);
  torrentioOrderProxy = builtins.toFile "torrentio-order-proxy.js" (
    builtins.readFile ./stremio-torrentio-order-proxy.js
  );
  torrentioEntrypoint = builtins.toFile "stremio-entrypoint.sh" (
    builtins.readFile ./stremio-entrypoint.sh
  );
  stremioLocalHistoryPatch = builtins.toFile "stremio-local-history-patch.js" (
    builtins.readFile ./stremio-local-history-patch.js
  );
  stremioLocalHistoryJs = builtins.toFile "kanidm-local-history.js" (
    builtins.readFile ./stremio-local-history.js
  );
  stremioKanidmUserJs = builtins.toFile "kanidm-user.js" (builtins.readFile ./stremio-kanidm-user.js);

  # nginx includes /etc/nginx/http.d/*.conf, so this additional server keeps
  # Torrentio API traffic in the Stremio namespace and therefore on wg1.
  torrentioProxyConfig = builtins.toFile "stremio-torrentio-proxy.conf" ''
    server {
      listen ${toString TORRENTIO_PROXY_PORT};
      server_name _;
      access_log /dev/stdout main;
      error_log /dev/stderr warn;

      location = /torrentio/manifest.json {
        default_type application/json;
        return 200 '${torrentioManifestJson}';
        add_header Access-Control-Allow-Origin "https://stremio.${constants.BASE_DOMAIN}" always;
      }

      # The in-namespace ordering helper fetches Torrentio and re-ranks the
      # filtered JSON by readiness, codec, cache progress and seeder count.
      # Manifest and image assets stay on the existing paths.
      location /torrentio/stream/ {
        proxy_pass http://127.0.0.1:${toString TORRENTIO_ORDER_PROXY_PORT};
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 70s;
        proxy_hide_header Access-Control-Allow-Origin;
        add_header Access-Control-Allow-Origin "https://stremio.${constants.BASE_DOMAIN}" always;
      }

      # Resolve Torrentio only inside the Node helper, at request time. A
      # hostname in proxy_pass would make nginx resolve it during startup,
      # before Proton DNS is reachable through wg1.
      location /torrentio/ {
        proxy_pass http://127.0.0.1:${toString TORRENTIO_ORDER_PROXY_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host $proxy_host;
        proxy_set_header Origin https://torrentio.strem.fun;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 60s;
        proxy_hide_header Access-Control-Allow-Origin;
        add_header Access-Control-Allow-Origin "https://stremio.${constants.BASE_DOMAIN}" always;
      }
    }
  '';

  # Pin the multi-architecture manifest so update-containers cannot silently
  # move the app to a different Stremio/Web UI release.
  IMAGE = "docker.io/tsaridas/stremio-docker@sha256:df8b51be80c26e21594682847819e493c8d89f5788a3c84897c14f34c9fbfbd8";

  # The all-in-one image rewrites its web build and starts nginx, so it runs
  # as root inside the container. Keep its writable state on the ZFS dataset.
  # Stremio Web can request several audio playlists for one movie. The server's
  # default of one track destroys earlier audio converters; keep enough tracks
  # alive for multi-audio releases while retaining one movie converter.
  serverSettings = builtins.toFile "stremio-server-settings.json" (
    builtins.toJSON {
      appPath = "/root/.stremio-server";
      cacheRoot = "/root/.stremio-server/cache";
      # Bound the cache to 100 GB; Colin's private pool is nearly full.
      cacheSize = 100000000000;
      btMaxConnections = 55;
      btHandshakeTimeout = 20000;
      btRequestTimeout = 4000;
      btDownloadSpeedSoftLimit = 2621440;
      btDownloadSpeedHardLimit = 3670016;
      btMinPeersForStable = 5;
      transcodeTrackConcurrency = 16;
    }
  );

  rangeGate = lib.concatMapStringsSep "\n" (range: "allow ${range};") TRUSTED_RANGES;
in
{
  services.nginx.commonHttpConfig = ''
    map $http_origin $stremio_origin_allowed {
      default 0;
      ""      1;
      "https://stremio.${constants.BASE_DOMAIN}" 1;
    }
  '';

  virtualisation.oci-containers.containers.stremio = {
    hostname = "stremio";
    image = IMAGE;
    # /bin/sh avoids a Nix-store shebang inside the Alpine-based image. The
    # wrapper starts the ordering helper, then runs the image's normal startup.
    entrypoint = "/bin/sh";
    cmd = [
      "/usr/local/bin/stremio-entrypoint.sh"
      "./stremio-web-service-run.sh"
    ];
    autoStart = true;
    ports = [
      "127.0.0.1:${toString API_PORT}:${toString API_PORT}"
      "127.0.0.1:${toString TORRENTIO_PROXY_HOST_PORT}:${toString TORRENTIO_PROXY_PORT}"
      # Polyfin and qBittorrent join this container's network namespace and use
      # its single tunnel. Publish their ports here because Podman discards -p
      # mappings on a container using --network=container:stremio.
      "127.0.0.1:18088:8096"
      "127.0.0.1:8005:8005"
      "6882:6882/tcp"
      "6882:6882/udp"
    ];
    volumes = [
      "/electronerds/ds-private/stremio/config:/root/.stremio-server"
      "/electronerds/ds-private/Downloads:/downloads"
      "${torrentioProxyConfig}:/etc/nginx/http.d/torrentio.conf:ro"
      "${stremioLocalStorageFile}:/srv/stremio-server/localStorage.json:ro"
      "${torrentioOrderProxy}:/usr/local/bin/torrentio-order-proxy.js:ro"
      "${torrentioEntrypoint}:/usr/local/bin/stremio-entrypoint.sh:ro"
      "${stremioLocalHistoryPatch}:/usr/local/bin/stremio-local-history-patch.js:ro"
      "${stremioLocalHistoryJs}:/srv/stremio-server/build/kanidm-local-history.js:ro"
      "${stremioKanidmUserJs}:/srv/stremio-server/build/kanidm-user.js:ro"
    ];
    environment = {
      TZ = "Europe/London";
      CASTING_DISABLED = "1";
      TORRENTIO_ORDER_PROXY_PORT = toString TORRENTIO_ORDER_PROXY_PORT;
      TORRENTIO_STREAM_CONFIG = TORRENTIO_STREAM_CONFIG;
      STREMIO_UI_ORIGIN = "https://stremio.${constants.BASE_DOMAIN}";
      # Stremio Web reads this URL from its persisted localStorage.json.
      SERVER_URL = "https://stremio-api.${constants.BASE_DOMAIN}";
    };
    # Proton DNS is reachable only through wg1; there is no direct-DNS
    # exception. The public API name is mapped to the Podman gateway for
    # Stremio's internal ffprobe/HLS requests.
    extraOptions = [
      "--ip=10.88.0.79"
      "--dns=${constants.PROTON_DNS_IPV4}"
      "--add-host=stremio-api.${constants.BASE_DOMAIN}:host-gateway"
      # Polyfin joins this container's network namespace and inherits its
      # hosts file and Proton DNS. Kanidm is local nginx on the Podman
      # gateway, not the public DNS address; without this mapping Polyfin's
      # OIDC token exchange cannot reach Colin's Kanidm.
      "--add-host=kanidm.${constants.BASE_DOMAIN}:host-gateway"
    ];
  };

  # Native Stremio API endpoint used by Polyfin and Stremio clients.
  # It is range-gated, not OIDC-front-authed: media/API requests must not be
  # redirected to an interactive Kanidm login.
  services.nginx.virtualHosts."stremio-api.${constants.BASE_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;
    extraConfig = ''
      ${rangeGate}
      deny all;
      if ($stremio_origin_allowed = 0) {
        return 403;
      }
      proxy_hide_header Access-Control-Allow-Origin;
      add_header Access-Control-Allow-Origin "https://stremio.${constants.BASE_DOMAIN}" always;
    '';
    # Stremio Web can advertise HEVC through canPlayType even when the
    # browser cannot decode it. Force the server's built-in transcoding path
    # for HLS requests so those sources become H.264/AAC instead of being
    # passed through. Other API requests and direct-play sources are untouched.
    locations."/hlsv2/" = {
      proxyPass = "http://127.0.0.1:${toString API_PORT}";
      recommendedProxySettings = true;
      # nginx appends the original arguments after the replacement arguments.
      # Keep proxy_pass static: the NixOS gixy check rejects variables there.
      extraConfig = ''
        rewrite ^/hlsv2/(.*)$ /hlsv2/$1?forceTranscoding=1 break;
      '';
    };
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString API_PORT}";
      recommendedProxySettings = true;
      proxyWebsockets = true;
    };
    # Preserve the /torrentio/ prefix here; the container-side proxy strips it
    # before forwarding to Torrentio.
    locations."/torrentio/" = {
      proxyPass = "http://127.0.0.1:${toString TORRENTIO_PROXY_HOST_PORT}";
      recommendedProxySettings = true;
    };
  };

  system.activationScripts.stremio-init = ''
    # Only act when the ZFS dataset is mounted; otherwise mkdir would create
    # a shadow tree on the root filesystem that is hidden when ZFS returns.
    if mountpoint -q /electronerds/ds-private; then
      base=/electronerds/ds-private/stremio
      mkdir -p "$base/config/cache"
      if [ ! -f "$base/config/server-settings.json" ]; then
        cp ${serverSettings} "$base/config/server-settings.json"
      fi
      chmod 644 "$base/config/server-settings.json"
      # The image runs as root; heal only a newly created/restored directory.
      if [ "$(stat -c %u "$base")" != "0" ]; then
        chown -R 0 "$base"
      else
        chown 0 "$base/config" "$base/config/cache"
      fi
    else
      echo "stremio-init: /electronerds/ds-private not mounted - skipping (ZFS down?)" >&2
    fi
  '';
}
