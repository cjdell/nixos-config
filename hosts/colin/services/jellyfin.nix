{
  config,
  pkgs,
  ...
}:

let
  constants = import ../constants.nix;
  JELLYFIN_UID = constants.JELLYFIN;
  # The container's existing users-group GID; RENDER_GID is the GPU group.
  JELLYFIN_GID = 100;
  RENDER_GID = constants.RENDER_GID;
  JELLYFIN_DOMAIN = "tv.${constants.BASE_DOMAIN}";
  KANIDM_DOMAIN = "kanidm.${constants.BASE_DOMAIN}";
  SSO_ADMIN_GROUP_SPN = "admins@${KANIDM_DOMAIN}";
  SSO_USER_GROUP_SPN = "idm_all_persons@${KANIDM_DOMAIN}";

  # MaxRink SSO-Auth 6.4.0.0 targets Jellyfin 12.4 and is the release whose
  # artifact was validated in the isolated lab. Keep the downloaded artifact
  # pinned; update-containers must not be able to change the plugin implicitly.
  SSO_PLUGIN_VERSION = "6.4.0.0";
  ssoPluginZip = pkgs.fetchurl {
    url = "https://github.com/MaxRink/jellyfin-plugin-sso/releases/download/v6.4.0.0/sso-auth_6.4.0.0.zip";
    hash = "sha256:f5dca54f6d5a4962c8de0aedf416d8e31a4204371955afa1349abbc5c7e65428";
  };

  # The release's automatic-adoption path creates a canonical link but does
  # not invoke its SSO-only account policy. Rebuild the same pinned source with
  # that one enforcement call added; keep the release archive for its other
  # validated dependency DLLs and metadata.
  ssoPluginSource = pkgs.fetchFromGitHub {
    owner = "MaxRink";
    repo = "jellyfin-plugin-sso";
    rev = "v${SSO_PLUGIN_VERSION}";
    hash = "sha256-e+OSaEdiiw/EJ9pkdiw7+tADIjT000zHqB2TFmITAss=";
  };
  ssoPluginDll = pkgs.buildDotnetModule {
    pname = "jellyfin-sso-auth";
    version = SSO_PLUGIN_VERSION;
    src = ssoPluginSource;
    patches = [ ../utils/jellyfin-sso-adoption.patch ];
    projectFile = "SSO-Auth/SSO-Auth.csproj";
    nugetDeps = ../utils/jellyfin-sso-deps.json;
    dotnet-sdk = pkgs.dotnetCorePackages.sdk_10_0;
    executables = [ ];
    doCheck = false;
  };

  # Only fields managed by Nix appear here. CanonicalLinks, NewPath, Migration,
  # UsernameMappings and the other runtime/user-managed values are deliberately
  # absent: utils/jellyfin-sso-reconcile.py retains them when reconciling an
  # existing file. The secret is supplied by a mounted file, never XML content.
  # Kanidm 1.11 uses the standard groups claim here; do not add custom
  # claimMaps. Every person can use Jellyfin through idm_all_persons; only the
  # admins group receives administrator permissions.
  ssoXml = pkgs.writeText "jellyfin-sso.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <PluginConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <SamlConfigs />
      <OidConfigs>
        <item>
          <key><string>jellyfin</string></key>
          <value>
            <PluginConfiguration>
              <OidEndpoint>https://${KANIDM_DOMAIN}/oauth2/openid/jellyfin</OidEndpoint>
              <!-- nginx terminates TLS; Jellyfin otherwise builds http callback URLs. -->
              <SchemeOverride>https</SchemeOverride>
              <OidClientId>jellyfin</OidClientId>
              <OidSecret />
              <OidSecretFile>/run/jellyfin/oidc-client-secret</OidSecretFile>
              <OidSecretEnvironmentVariable />
              <Enabled>true</Enabled>
              <EnableAuthorization>true</EnableAuthorization>
              <PreserveUnmanagedFolders>false</PreserveUnmanagedFolders>
              <EnableContentDownloading xsi:nil="true" />
              <ApplyContentDownloadPermissionOnEveryLogin>false</ApplyContentDownloadPermissionOnEveryLogin>
              <EnableAllFolders>true</EnableAllFolders>
              <EnabledFolders />
              <AdminRoles><string>${SSO_ADMIN_GROUP_SPN}</string></AdminRoles>
              <PreserveAdminPermissions>false</PreserveAdminPermissions>
              <DisableUsernameAccountAdoption>false</DisableUsernameAccountAdoption>
              <Roles>
                <string>${SSO_USER_GROUP_SPN}</string>
                <string>${SSO_ADMIN_GROUP_SPN}</string>
              </Roles>
              <EnableFolderRoles>false</EnableFolderRoles>
              <EnableLiveTvRoles>false</EnableLiveTvRoles>
              <EnableLiveTv>false</EnableLiveTv>
              <EnableLiveTvManagement>false</EnableLiveTvManagement>
              <FolderRoleMappings />
              <RoleClaim>groups</RoleClaim>
              <OidScopes>
                <string>email</string>
                <string>profile</string>
                <string>groups</string>
              </OidScopes>
              <OverrideDefaultScopes>false</OverrideDefaultScopes>
              <DefaultProvider />
              <DefaultUsernameClaim>preferred_username</DefaultUsernameClaim>
              <DisableHttps>false</DisableHttps>
              <!-- Kanidm uses client_secret_post and advertises no PAR endpoint. -->
              <DisablePushedAuthorization>true</DisablePushedAuthorization>
              <UseClientSecretBasic>false</UseClientSecretBasic>
              <DoNotValidateEndpoints>false</DoNotValidateEndpoints>
              <DoNotValidateIssuerName>false</DoNotValidateIssuerName>
              <DoNotLoadProfile>false</DoNotLoadProfile>
            </PluginConfiguration>
          </value>
        </item>
      </OidConfigs>
      <EnforceSsoOnly>true</EnforceSsoOnly>
      <SsoOnlyExemptUsernames />
    </PluginConfiguration>
  '';

  # Browser branding is presentation only. The server-side EnforceSsoOnly
  # setting above is the authentication boundary, with no local-admin exemption.
  brandingXml = pkgs.writeText "jellyfin-branding.xml" ''
    <?xml version="1.0" encoding="utf-8"?>
    <BrandingOptions xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <LoginDisclaimer>&lt;form action="https://${JELLYFIN_DOMAIN}/sso/OID/start/jellyfin"&gt;&lt;button class="raised block emby-button button-submit"&gt;Sign in with Kanidm&lt;/button&gt;&lt;/form&gt;</LoginDisclaimer>
      <CustomCss>#loginPage .manualLoginForm,#loginPage .visualLoginForm,#loginPage .btnManual,#loginPage .btnQuick,#loginPage .btnForgotPassword,#loginPage .btnSelectServer{display:none!important}a.raised.emby-button{padding:0.9em 1em;color:inherit!important}.disclaimerContainer{display:block}</CustomCss>
    </BrandingOptions>
  '';
in
{
  users.users.jellyfin = {
    uid = JELLYFIN_UID;
    group = "users";
    isNormalUser = true;
  };

  virtualisation.oci-containers.containers = {
    jellyfin = {
      hostname = "jellyfin";
      image = "linuxserver/jellyfin";
      autoStart = true;
      volumes = [
        "/srv/jellyfin/config:/config"
        "/electronerds/ds-private/Videos:/videos"
        # Stage the sops value as a file for the unprivileged container. Never
        # use an environment variable: Jellyfin logs environment values.
        "/run/jellyfin/oidc-client-secret:/run/jellyfin/oidc-client-secret:ro"
      ];
      environment = {
        TZ = "Europe/London";
        PUID = "${toString JELLYFIN_UID}";
        PGID = "${toString JELLYFIN_GID}";
        # UDP discovery otherwise advertises the Podman bridge address
        # (10.88.0.3:8096), which native TV clients cannot reach. Publish the
        # existing public nginx endpoint instead; HTTP remains loopback-only.
        JELLYFIN_PublishedServerUrl = "https://${JELLYFIN_DOMAIN}";
      };
      extraOptions = [
        # Host networking lets the TV's UDP broadcast reach Jellyfin directly;
        # Podman's bridge port forwarding only handles unicast discovery.
        # networking.nix drops non-loopback HTTP/HTTPS access to these ports.
        "--network=host"
        "--device=/dev/dri/renderD128"
        "--group-add=${toString RENDER_GID}"
      ];
    };
  };

  # Jellyfin's own OIDC plugin handles authentication. Do not use the
  # nginx-sso helper here: the tv vhost must proxy directly to Jellyfin while
  # retaining the existing loopback publication and proxy/network settings.
  services.nginx.virtualHosts."tv.${constants.BASE_DOMAIN}" = {
    useACMEHost = constants.BASE_DOMAIN;
    forceSSL = true;
    serverAliases = [ "tv.www.${constants.BASE_DOMAIN}" ];
    extraConfig = ''
      client_max_body_size 100M;
      proxy_connect_timeout 300;
      proxy_send_timeout 300;
      proxy_read_timeout 300;
      send_timeout 300;
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString constants.JELLYFIN}";
      recommendedProxySettings = true;
      proxyWebsockets = true;
    };
  };

  # Reconcile immediately before every Jellyfin start. This covers boots and
  # switch-triggered restarts without a separate imperative provisioning step.
  # The restart triggers make changes to the managed XML/plugin artifacts
  # restart the container even when its image and volumes are unchanged.
  systemd.services.podman-jellyfin = {
    restartTriggers = [
      ssoPluginZip
      ssoPluginDll
      ssoXml
      brandingXml
    ];
    preStart = ''
      uid=${toString JELLYFIN_UID}
      gid=${toString JELLYFIN_GID}
      # The provisioner reads the original secret as kanidm. Stage a separate
      # root-created copy for the unprivileged container; never log or store
      # the secret in XML, the Nix store, or an environment variable.
      ${pkgs.coreutils}/bin/install -d -m 0755 /run/jellyfin
      ${pkgs.coreutils}/bin/install -o "$uid" -g "$gid" -m 0400 \
        ${config.sops.secrets.jellyfin_oidc_client_secret.path} \
        /run/jellyfin/oidc-client-secret
      base=/srv/jellyfin
      plugin_dir="$base/config/data/plugins/SSO-Auth"
      if [ ! -f "$plugin_dir/meta.json" ] || ! grep -F -q '"version": "${SSO_PLUGIN_VERSION}"' "$plugin_dir/meta.json"; then
        tmp="$base/config/data/plugins/.SSO-Auth.new"
        rm -rf "$tmp"
        mkdir -p "$tmp"
        ${pkgs.unzip}/bin/unzip -q "${ssoPluginZip}" -d "$tmp"
        rm -rf "$plugin_dir"
        mv "$tmp" "$plugin_dir"
        chown -R "$uid:$gid" "$plugin_dir"
      fi
      # Also replace the DLL when the version is unchanged: the adoption
      # enforcement patch must reach an already-installed 6.4.0.0 plugin.
      ${pkgs.coreutils}/bin/install -m 0644 \
        "${ssoPluginDll}/lib/jellyfin-sso-auth/SSO-Auth.dll" \
        "$plugin_dir/SSO-Auth.dll"
      chown "$uid:$gid" "$plugin_dir/SSO-Auth.dll"
      ${pkgs.python3}/bin/python3 ${../utils/jellyfin-sso-reconcile.py} \
        "${ssoXml}" "${brandingXml}" \
        "$base/config/data/plugins/configurations/SSO-Auth.xml" \
        "$base/config/branding.xml" "$uid" "$gid"
      # Seerr's Jellyfin client uses X-Emby-Token API keys. Jellyfin 12 disables
      # legacy authorization by default; this enables API-token authorization
      # without enabling local password login or changing Kanidm SSO.
      ${pkgs.python3}/bin/python3 ${../utils/jellyfin-legacy-auth.py} \
        "$base/config/system.xml" "$uid" "$gid"
    '';
  };

  # /srv/jellyfin is on colin's root filesystem, so unlike the reference ZFS
  # tree this init must not skip when a ZFS dataset is absent.
  system.activationScripts.jellyfin-init = ''
    uid=${toString JELLYFIN_UID}
    gid=${toString JELLYFIN_GID}
    base=/srv/jellyfin
    mkdir -p "$base/config"
    # Heal only a fresh/restored tree or an incorrect base owner; normal
    # activations do not recursively rewrite the existing Jellyfin database.
    if [ "$(stat -c %u "$base")" != "$uid" ]; then
      chown -R "$uid:$gid" "$base"
    else
      chown "$uid:$gid" "$base" "$base/config"
    fi
  '';
}
