# colin's secrets. Same age key as the rest of the fleet
# (/var/lib/sops-nix/key.txt); see .sops.yaml and hosts/colin/README.md.
{ config, ... }:

{
  sops = {
    age.keyFile = "/var/lib/sops-nix/key.txt";
    defaultSopsFile = ./secrets/secrets.yaml;

    secrets = {
      aws_access_key_secret = { };
      tailscale_pre_auth_key = { };
      ap_passphrase = { };
      # The complete Proton wg-quick config is encrypted here. Both the host
      # wg-quick interface and the media namespace read this runtime file;
      # ./wireguard.txt is never referenced by Nix and never enters the store.
      wireguard_config = {
        sopsFile = ./secrets/wireguard.yaml;
        owner = "root";
        mode = "0600";
      };
      polyfin_secret_key = {
        sopsFile = ./secrets/polyfin.yaml;
        owner = "root";
        mode = "0600";
      };

      # Kanidm's built-in `admin` service account and the separate idm_admin
      # password keep the provisioner/CLI account stable across restarts. Named
      # persons are managed separately. All values live only in this encrypted
      # file; the Nix configuration contains paths/placeholders, not secrets.
      kanidm_admin_password = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };
      kanidm_idm_admin_password = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };
      nginx_sso_client_secret = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };
      immich_oidc_client_secret = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };
      home_assistant_oidc_client_secret = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };
      polyfin_oidc_client_secret = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };
      jellyfin_oidc_client_secret = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "kanidm";
      };

      # Backend credentials for applications without native OIDC. The plaintext
      # passwords and Basic values exist only in this encrypted sops file and
      # its runtime-rendered files; no value is interpolated into the store.
      qbittorrent_webui_password = {
        sopsFile = ./secrets/app-auth.yaml;
        owner = "root";
        mode = "0600";
      };
      qbittorrent_basic_auth = {
        sopsFile = ./secrets/app-auth.yaml;
        owner = "root";
        mode = "0600";
      };
      adguard_webui_password = {
        sopsFile = ./secrets/app-auth.yaml;
        owner = "root";
        mode = "0600";
      };
      adguard_basic_auth = {
        sopsFile = ./secrets/app-auth.yaml;
        owner = "root";
        mode = "0600";
      };
      nginx_sso_cookie_key = {
        sopsFile = ./secrets/kanidm.yaml;
        owner = "root";
        mode = "0600";
      };

      yggdrasil_private_key = {
        sopsFile = ./secrets/yggdrasil.yaml;
        owner = "root";
        mode = "0600";
      };

      # Brave Search API key for the brave-search MCP server that
      # users/cjdell/opencode.nix spawns (BRAVE_API_KEY_FILE). colin is the one
      # host with its own sops file instead of common/sops.nix, so name the
      # fleet file explicitly — same key, same value, and this host's age key
      # decrypts it. 0440 root:wheel matches common/sops.nix: cjdell is in
      # wheel, so the MCP server can read it and nobody else can.
      brave_api_key = {
        sopsFile = ../../secrets/secrets.yaml;
        group = "wheel";
        mode = "0440";
      };
      # leighhack LLM endpoint bearer key for the unified opencode dynamic-
      # provider plugin (users/cjdell/opencode/plugins/auto-context.ts). Same
      # shared fleet file and 0440 root:wheel as brave_api_key.
      leighhack_api_key = {
        sopsFile = ../../secrets/secrets.yaml;
        group = "wheel";
        mode = "0440";
      };

      # Dedicated SMB credential for Apple Time Machine. The value is generated
      # and stored only in the encrypted sops file; never put it in the Nix store.
      timemachine_smb_password = {
        owner = "root";
        mode = "0600";
      };
    };

    templates = {
      # Polyfin encrypts stored addon/profile tokens with this runtime-only
      # value. Keep it out of the Nix store and do not add quotes to the env file.
      "polyfin.env".content = "POLYFIN_SECRET_KEY=${config.sops.placeholder.polyfin_secret_key}";

      # These files are included inside the corresponding nginx location. They
      # overwrite client-supplied forwarding headers and inject only the
      # server-controlled backend Basic credential after nginx-sso succeeds.
      # nginx's worker reads these includes; keep them readable only by the
      # nginx group, never world-readable.
      "qbittorrent-nginx.conf" = {
        mode = "0440";
        group = "nginx";
        content = ''
          proxy_set_header Authorization "Basic ${config.sops.placeholder.qbittorrent_basic_auth}";
          proxy_set_header X-Forwarded-For $remote_addr;
          proxy_set_header X-Real-IP $remote_addr;
        '';
      };
      "adguard-nginx.conf" = {
        mode = "0440";
        group = "nginx";
        content = ''
          proxy_set_header Authorization "Basic ${config.sops.placeholder.adguard_basic_auth}";
          proxy_set_header X-Forwarded-For $remote_addr;
          proxy_set_header X-Real-IP $remote_addr;
        '';
      };

      # Route53 credentials for ACME DNS-01 and r53-ddns. The access key ID is
      # the same IAM user the rest of the fleet uses; the secret comes from
      # sops. AWS_REGION/AWS_ACCESS_KEY_ID are not secrets (the ID is already
      # in hosts/grafton-router/http.nix).
      "route-53-creds.env".content = ''
        AWS_REGION=us-east-1
        AWS_ACCESS_KEY_ID=AKIAW5QXYEAMOAWTXW4P
        AWS_SECRET_ACCESS_KEY=${config.sops.placeholder.aws_access_key_secret}
      '';

    };
  };
}
