# colin's secrets. Same age key as the rest of the fleet
# (/var/lib/sops-nix/key.txt); see .sops.yaml and hosts/colin/README.md.
{ config, ... }:

{
  sops = {
    age.keyFile = "/var/lib/sops-nix/key.txt";
    defaultSopsFile = ./secrets/secrets.yaml;

    secrets = {
      aws_access_key_secret = { };
      wireguard_key = { };
      tailscale_pre_auth_key = { };
      ap_passphrase = { };

      # Kanidm's built-in `admin` service account is the only application
      # identity. The separate idm_admin password keeps the provisioner/CLI
      # account stable across restarts. All values live only in this encrypted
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
    };

    templates = {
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
