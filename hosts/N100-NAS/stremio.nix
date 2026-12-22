{
  config,
  lib,
  pkgs,
  ...
}:

# Stremio-in-a-box — browser-only streaming stack (no client app installs).
#
#   stremio-web (nginx static, :8095)  ──►  stremio-server (:11470)
#          │                                      ▲
#          │ installs addon                       │ streams
#          ▼                                      │
#   comet (:8000) ──JACKETT_URL──► jackett (:9117)
#
# The web UI is the prebuilt stremio-web release zip served by nginx; on first
# visit it 302-redirects to inject ?streamingServerUrl=http://$host:11470/ so
# the SPA knows where the streaming server lives ($host keeps both the LAN IP
# and tailnet access working). stremio-web then talks to stremio-server
# cross-origin, which is why NO_CORS=1 is set on the server.
#
# comet is the torrent addon: it scrapes jackett (Torznab) and serves a
# manifest.json the user pastes into stremio-web's Addons settings. comet has
# CORSMiddleware allow_origins=["*"], so no CORS setup is needed for it.
#
# All state lives on samsung-4tb in its own dataset (declared below via
# disko-zfs, auto-created + mounted at /samsung-4tb/ds-stremio before
# zfs-mount). Containers run on the podman0 bridge with static IPs so comet can
# reach jackett deterministically; every service is also published on a host
# port for direct browser access (jackett config UI, comet config UI).
#
# comet's Jackett credentials (JACKETT_API_KEY + SCRAPE_JACKETT=true — the
# key alone is not enough, jackett scraping defaults off) are a sops dotenv
# file consumed as an env file; comet reads them from the environment at
# startup (AppSettings() has no UI for them — /configure is a per-user addon
# settings form).
#
# Jackett indexers are declarative too (jackettIndexers below — plain JSON
# files in the config dir, which Jackett reads at startup). The one step that
# stays manual: in stremio-web (http://<host>:8095) Addons → install
# http://<host>:8000/manifest.json — addon installs are client-side state
# (browser localStorage + Stremio account sync); stremio-server stores no
# addons of its own, so there is nothing server-side to declare. Log into the
# same account on every device and the install syncs.
#
# Gotchas:
#   - comet caches the Jackett indexer list at startup and refreshes it only
#     every INDEXER_MANAGER_UPDATE_INTERVAL (900 s). After adding/removing
#     indexers, `sudo systemctl restart podman-comet` to pick them up now —
#     NOT `podman restart comet`, which removes the container and leaves the
#     oci-containers unit inactive.
#   - Jackett only reads the Indexers/ dir at startup: after declaring a new
#     indexer in jackettIndexers, `sudo systemctl restart podman-jackett`.
let
  # Prebuilt SPA (build/ at the archive root). stripRoot=false keeps the
  # build/ prefix so the nginx root points at it explicitly.
  stremioWeb = pkgs.fetchzip {
    url = "https://github.com/Stremio/stremio-web/releases/download/v6.3.2/stremio-web.zip";
    # NAR hash of the UNPACKED tree (what fetchzip checks), not the zip's
    # sha256 — i.e. `nix-prefetch-zip <url>` / `nix hash path` output.
    hash = "sha256-hcj4qoFnpAlGdmV+KSa/2UX+PUv5SCKiK2XLE2W/azU=";
    stripRoot = false;
  };

  # Host user for the jackett container (UID == service-port convention used
  # by immich/jellyfin/qbittorrent on this host). The linuxserver image runs
  # as PUID/PGID below, so files it writes are owned by this user.
  JACKETT_UID = 9117;

  # Static bridge IPs for the containers that talk to each other.
  JACKETT_IP = "10.88.0.60";
  COMET_IP = "10.88.0.61";

  dataRoot = "/samsung-4tb/ds-stremio";

  # Declarative Jackett indexers: each entry becomes
  # ${dataRoot}/jackett-config/Jackett/Indexers/<name>.json — the exact
  # format the Jackett UI writes (captured from a working config), which
  # Jackett reads at startup.
  #
  # Semantics: declared indexers are (re)written on every switch, so edits
  # made in the Jackett UI to a declared indexer are reverted by the next
  # rebuild — the repo is the source of truth. Indexers added via the UI that
  # aren't declared here are left alone; that's also where indexers whose
  # config carries credentials (cookies, private tracker logins) belong,
  # since a declared one would put them in git.
  #
  # To add one: click Add indexer in the Jackett UI, copy the generated
  # Indexers/<id>.json into this attrset under its id, and restart the unit.
  jackettIndexers = {
    thepiratebay = ''
      [
        {
          "id": "sitelink",
          "type": "inputstring",
          "name": "Site Link",
          "value": "https://thepiratebay.org/"
        },
        {
          "id": "cookieheader",
          "type": "hiddendata",
          "name": "CookieHeader",
          "value": ""
        },
        {
          "id": "lasterror",
          "type": "hiddendata",
          "name": "LastError",
          "value": null
        },
        {
          "id": "apiurl",
          "type": "inputstring",
          "name": "API URL",
          "value": "apibay.org"
        },
        {
          "id": "top100",
          "type": "inputselect",
          "name": "Top100",
          "value": "recent",
          "options": {
            "recent": "All",
            "100": "Audio",
            "200": "Movies/TV",
            "300": "Apps",
            "400": "Games",
            "500": "XXX",
            "600": "Books"
          }
        },
        {
          "id": "filterbyuploader",
          "type": "inputstring",
          "name": "Filter by Uploader",
          "value": null
        },
        {
          "id": "tags",
          "type": "inputtags",
          "name": "Tags",
          "value": ""
        }
      ]
    '';
  };

  # name → store path with the indexer JSON, installed into the dataset by
  # the activation script below.
  jackettIndexerFiles = lib.mapAttrsToList (name: content: {
    inherit name;
    path = pkgs.writeText "jackett-indexer-${name}.json" content;
  }) jackettIndexers;
in
{
  # --- ZFS dataset ---------------------------------------------------------
  # disko-zfs creates this at boot (before zfs-mount) and mounts it at
  # /samsung-4tb/ds-stremio; same pattern as ds-mysql.
  disko.zfs = {
    enable = true;
    settings.datasets."samsung-4tb/ds-stremio" = { };
  };

  # --- host user for jackett -----------------------------------------------
  users.users.jackett = {
    uid = JACKETT_UID;
    group = "users";
    isNormalUser = true;
  };

  # --- data directories ----------------------------------------------------
  # Created on the dataset with the right ownership up front, so the
  # containers never write root-owned files into jackett's config.
  system.activationScripts.stremio = ''
    install -d -m 0755 -o root -g root ${dataRoot}/server-state
    install -d -m 0755 -o ${toString JACKETT_UID} -g 100 ${dataRoot}/jackett-config
    install -d -m 0755 -o root -g root ${dataRoot}/comet-data

    # Declarative Jackett indexers: each declared entry is (re)written into
    # the config dir on every switch, so the repo stays the source of truth.
    # Only the declared files are touched — indexers added via the UI that
    # aren't declared here survive untouched, and a declared entry removed
    # from this attrset stops being rewritten (delete its stale file in the
    # Jackett UI if you want it gone).
    install -d -m 0755 -o ${toString JACKETT_UID} -g 100 \
      "${dataRoot}/jackett-config/Jackett/Indexers"
    ${lib.concatStringsSep "\n    " (
      map (f: ''
        install -m 0644 -o ${toString JACKETT_UID} -g 100 \
          "${f.path}" "${dataRoot}/jackett-config/Jackett/Indexers/${f.name}.json"
      '') jackettIndexerFiles
    )}
  '';

  # --- nginx: stremio-web UI on :8095 --------------------------------------
  services.nginx = {
    enable = true;
    virtualHosts."stremio" = {
      serverName = "_";
      listen = [
        {
          addr = "0.0.0.0";
          port = 8095;
        }
      ];
      root = "${stremioWeb}/build";

      # First visit: inject the streaming-server URL so stremio-web knows
      # where to talk to stremio-server. Later visits use the profile setting
      # stremio-web saved, so this redirect is idempotent and harmless.
      locations."= /" = {
        extraConfig = ''
          if ($arg_streamingServerUrl = "") {
            return 302 /?streamingServerUrl=http%3A%2F%2F$host%3A11470%2F;
          }
          try_files /index.html =404;
        '';
      };

      # SPA client-side routing fallback.
      locations."/" = {
        tryFiles = "$uri $uri/ /index.html";
      };
    };
  };

  # --- containers ----------------------------------------------------------
  virtualisation.oci-containers.containers = {
    # journalctl -u podman-stremio-server -f
    stremio-server = {
      hostname = "stremio-server";
      # `latest` as of 2026-12-17, digest-pinned for reproducibility (the
      # versioned tags lag months behind; this is the current release line).
      # Fully qualified: this host's registries.conf has no unqualified-search
      # registries, so short names fail to resolve at pull time.
      image = "docker.io/stremio/server@sha256:76853b6c888c44553cebededad93a3c94cae844c61e87eb9d587e3b38fa15d6a";
      autoStart = true;
      ports = [ "11470:11470" ];
      volumes = [
        "${dataRoot}/server-state:/root/.stremio-server"
      ];
      environment = {
        # stremio-web (nginx :8095) talks to this server cross-origin, so
        # disable the CORS checks (official README: NO_CORS for a local/web
        # deployment).
        NO_CORS = "1";
        APP_PATH = "/root/.stremio-server";
      };
    };

    # journalctl -u podman-jackett -f
    jackett = {
      hostname = "jackett";
      image = "docker.io/linuxserver/jackett:version-v0.25.242";
      autoStart = true;
      ports = [ "9117:9117" ];
      volumes = [
        "${dataRoot}/jackett-config:/config"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = toString JACKETT_UID;
        PGID = "100"; # group `users`
      };
      extraOptions = [
        "--ip=${JACKETT_IP}"
      ];
    };

    # journalctl -u podman-comet -f
    comet = {
      hostname = "comet";
      # amd64 digest of `latest` as of 2026-11-18 — comet publishes only
      # mutable tags, so pin by digest.
      image = "docker.io/g0ldyy/comet@sha256:5153049445a0b85ea6ef877ff4c0d6b1e3f64c59cd6b493b0e6081caad89a209";
      autoStart = true;
      ports = [ "8000:8000" ];
      volumes = [
        "${dataRoot}/comet-data:/app/data"
      ];
      environment = {
        JACKETT_URL = "http://${JACKETT_IP}:9117";
        # sqlite keeps this a single container (no postgres sidecar); the db
        # lands in /app/data/comet.db on the dataset.
        DATABASE_TYPE = "sqlite";
        DATABASE_PATH = "data/comet.db";
      };
      # JACKETT_API_KEY + SCRAPE_JACKETT=true live in a sops dotenv file
      # (comet has no UI for them — /configure is a per-user addon settings
      # form, and AppSettings() reads env vars only at startup).
      environmentFiles = [ config.sops.secrets.comet_env.path ];
      extraOptions = [
        "--ip=${COMET_IP}"
      ];
      dependsOn = [ "jackett" ];
    };
  };

  # The containers must not start before the dataset is mounted (the
  # activation script above creates the directories, but a container that
  # starts against an unmounted path would write to the root filesystem).
  systemd.services."podman-stremio-server".unitConfig.RequiresMountsFor = dataRoot;
  systemd.services."podman-jackett".unitConfig.RequiresMountsFor = dataRoot;
  systemd.services."podman-comet".unitConfig.RequiresMountsFor = dataRoot;

  # comet's Jackett credentials, decrypted at activation into a dotenv env
  # file the container consumes (same pattern as silo_env).
  sops.secrets.comet_env = {
    sopsFile = ../../secrets/comet.env;
    format = "dotenv";
    key = ""; # whole file
  };

  # oci-containers units start at multi-user.target, so the ordering is right
  # in practice; stated anyway so a container can never start without its env
  # file (same reasoning as silo.nix).
  systemd.services.podman-comet = {
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
  };
}
