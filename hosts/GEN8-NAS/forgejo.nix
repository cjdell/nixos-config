{
  config,
  lib,
  pkgs,
  ...
}:

let
  FORGEJO_DOMAIN = "git.home.chrisdell.info";
  FORGEJO_ROOT_URL = "https://${FORGEJO_DOMAIN}/";
  FORGEJO_DATA = "/sas-24tb/ds-forgejo";
  FORGEJO_STATE = "${FORGEJO_DATA}/forgejo";
  FORGEJO_PG_DATA = "${FORGEJO_DATA}/postgres";
  KANIDM_DISCOVERY_URL = "https://kanidm.home.chrisdell.info/oauth2/openid/forgejo/.well-known/openid-configuration";

  # Authentication sources live in Forgejo's database, not app.ini. Register or
  # update the Kanidm source after Forgejo's preStart migration has run.
  kanidmAuthScript = pkgs.writeShellScript "forgejo-kanidm-auth" ''
    set -euo pipefail

    forgejo() {
      ${lib.getExe config.services.forgejo.package} \
        --config ${config.services.forgejo.customDir}/conf/app.ini "$@"
    }

    secret=$(cat ${config.sops.secrets.forgejo_oidc_client_secret.path})
    id=$(forgejo admin auth list | ${pkgs.gawk}/bin/awk -F '\t+' -v name=kanidm '$2 == name { print $1 }')
    args=(
      --name kanidm
      --provider openidConnect
      --key forgejo
      --secret "$secret"
      --auto-discover-url ${KANIDM_DISCOVERY_URL}
      --scopes openid --scopes email --scopes profile --scopes groups
      --group-claim-name forgejo_role
      --admin-group admin
    )

    if [ -n "$id" ]; then
      forgejo admin auth update-oauth --id "$id" "''${args[@]}"
    else
      forgejo admin auth add-oauth "''${args[@]}"
    fi
  '';
in
{
  # One dataset holds Forgejo's repositories, LFS data, state, and PostgreSQL.
  disko.zfs.settings.datasets."sas-24tb/ds-forgejo" = { };

  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_17;
    dataDir = FORGEJO_PG_DATA;
    # Forgejo connects over the Unix socket. Its OS user and database role are
    # both named forgejo, so the default peer authentication is sufficient.
  };

  services.forgejo = {
    enable = true;
    stateDir = FORGEJO_STATE;
    database.type = "postgres";
    lfs.enable = true;

    settings = {
      server = {
        DOMAIN = FORGEJO_DOMAIN;
        ROOT_URL = FORGEJO_ROOT_URL;
        HTTP_ADDR = "0.0.0.0";
        HTTP_PORT = 3000;
        # Forgejo's built-in server provides Git-only SSH (no login shell).
        # The router forwards public TCP/2222 to this listener; SSH_PORT is the
        # port advertised in clone URLs, while SSH_LISTEN_PORT is local.
        START_SSH_SERVER = true;
        BUILTIN_SSH_SERVER_USER = "git";
        SSH_DOMAIN = FORGEJO_DOMAIN;
        SSH_PORT = 2222;
        SSH_LISTEN_PORT = 2222;
        SSH_SERVER_HOST_KEYS = "ssh/forgejo.rsa";
        # Show the SSH clone control on public repository pages too.
        SSH_EXPOSE_ANONYMOUS = true;
      };
      session.COOKIE_SECURE = true;
      service = {
        ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
        SHOW_REGISTRATION_BUTTON = false;
      };
      oauth2_client = {
        OPENID_CONNECT_SCOPES = "email profile groups";
        ENABLE_AUTO_REGISTRATION = true;
        # Forgejo 15 supports nickname/email/userid. Goth maps Kanidm's
        # preferred_username claim to nickname when nickname is absent.
        USERNAME = "nickname";
        UPDATE_AVATAR = true;
        ACCOUNT_LINKING = "disabled";
      };
    };

    # The module loads this as a credential and environment-to-ini substitutes
    # it into app.ini; the plaintext is never written into the Nix config.
    secrets.oauth2_client.CLIENT_SECRET = config.sops.secrets.forgejo_oidc_client_secret.path;
  };

  sops.secrets.forgejo_oidc_client_secret = {
    sopsFile = ../../secrets/forgejo_oidc_client_secret.yaml;
    owner = "forgejo";
  };

  # Keep the dataset root world-traversable and give each service its own
  # subdirectory. The NixOS modules manage the service directories themselves;
  # a custom PostgreSQL dataDir is not auto-created by the module.
  systemd.services.forgejo-dirs = {
    description = "Create Forgejo and PostgreSQL directories on the ZFS dataset";
    requiredBy = [
      "forgejo-secrets.service"
      "postgresql.service"
      "forgejo.service"
    ];
    before = [
      "forgejo-secrets.service"
      "postgresql.service"
      "forgejo.service"
    ];
    after = [
      "disko-zfs.service"
      "zfs-mount.service"
    ];
    script = ''
      ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root ${FORGEJO_DATA}
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}/custom/conf
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}/data
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}/data/lfs
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}/log
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}/repositories
      ${pkgs.coreutils}/bin/install -d -m 0750 -o forgejo -g forgejo ${FORGEJO_STATE}/dump
      ${pkgs.coreutils}/bin/install -d -m 0750 -o postgres -g postgres ${FORGEJO_PG_DATA}
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  systemd.services.forgejo.unitConfig.RequiresMountsFor = FORGEJO_DATA;

  # Run on every Forgejo start/restart. The CLI updates an existing source so
  # subsequent switches are idempotent rather than failing on a duplicate name.
  systemd.services.forgejo.postStart = lib.mkAfter ''
    ${kanidmAuthScript}
  '';
}
