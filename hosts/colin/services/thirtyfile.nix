# ThirtyFile replaces Filebrowser at https://files.electronerds.com.
#
# Single-user mode is intentional: it provides the Explorer/Finder-style UI,
# drag-and-drop, previews, editors and archive tools without requiring a
# second Kanidm identity. Native ThirtyFile OIDC requires a verified email
# claim, while the built-in Kanidm admin account has no mail attribute.
# nginx-sso supplies the login instead. Single-user mode disables accounts,
# sharing, WebDAV and the Control panel.
{ lib, ... }:

let
  constants = import ../constants.nix;
  mkSSOVirtualHost = import ../utils/nginx-sso-helper.nix;
  THIRTYFILE_PORT = 8083;
  THIRTYFILE_UID = constants.ADMIN_UID;
  THIRTYFILE_GID = 100;
  DATA_BASE = "/srv/thirtyfile";
  PRIVATE_SPACE = "/private";

  # Colin has no shared PRIVILEGED_RANGES constant. Keep the private
  # LAN/fleet/VPN ranges and the tailnet here; no public address is trusted.
  TRUSTED_RANGES = [
    "192.168.0.0/16"
    "10.0.0.0/8"
    "100.64.0.0/10"
  ];
  rangeGate = lib.concatMapStringsSep "\n" (range: "allow ${range};") TRUSTED_RANGES;
in
{
  virtualisation.oci-containers.containers.thirtyfile = {
    hostname = "thirtyfile";
    # Pin the release. Review release notes before changing the tag;
    # latest could introduce a major-version database migration.
    image = "ghcr.io/thirtyfile/thirtyfile:1.5.3";
    autoStart = true;
    ports = [
      # Loopback only: the public vhost is protected by nginx-sso and the
      # trusted-network gate below. Do not expose this port directly.
      "127.0.0.1:${toString THIRTYFILE_PORT}:8080"
    ];
    volumes = [
      # ThirtyFile's own state is separate from the files it manages.
      "${DATA_BASE}/data:/data"
      # The image checks its default storage folder at startup even in
      # single-user mode. Mount a writable directory rather than letting it
      # use the read-only image filesystem.
      "${DATA_BASE}/storage:/storage"
      # Keep the existing Filebrowser data root as the one writable space.
      # Its ThirtyFile trash/version state stays inside this folder on the
      # same ZFS mount; /data and /storage remain separate under /srv.
      "/electronerds/ds-private:${PRIVATE_SPACE}"
    ];
    environment = {
      TZ = "Europe/London";
      THIRTYFILE_SINGLE_USER = "true";
      # Name the existing data root as its single-user space.
      THIRTYFILE_FILES = "Private=${PRIVATE_SPACE}";
      THIRTYFILE_STORAGE = "/storage";
      THIRTYFILE_ALLOWED_HOSTS = "files.${constants.BASE_DOMAIN},files.www.${constants.BASE_DOMAIN}";
      THIRTYFILE_RUN_AS = "${toString THIRTYFILE_UID}:${toString THIRTYFILE_GID}";
      THIRTYFILE_SECURE_COOKIE = "true";
      # The only published port is loopback, so trusting the local proxy is
      # sufficient for forwarded Host/Proto and Origin checks.
      THIRTYFILE_TRUST_PROXY = "true";
      # Matches the 100M request limit in mkSSOVirtualHost.
      THIRTYFILE_MAX_UPLOAD_MB = "100";
    };
    extraOptions = [
      # Run directly as the admin UID, as supported by ThirtyFile. The
      # activation script owns the volumes, so no root handover is needed.
      "--user=${toString THIRTYFILE_UID}:${toString THIRTYFILE_GID}"
      "--read-only"
      "--cap-drop=all"
      "--security-opt=no-new-privileges:true"
      "--ulimit=nofile=65536:65536"
      # ThirtyFile sizes its SQLite per-connection page cache and thumbnail
      # concurrency from the cgroup limit. Give SQLite room to breathe.
      "--memory=2g"
    ];
  };

  services.nginx.virtualHosts."files.${constants.BASE_DOMAIN}" =
    (mkSSOVirtualHost {
      proxyPass = "http://127.0.0.1:${toString THIRTYFILE_PORT}";
      # Single-user mode has no application accounts. In addition to SSO, restrict
      # it to the same trusted home/LAN/Tailnet ranges used by the web terminal.
      # catch403=false prevents a range-deny response from looping through login.
      catch403 = false;
      # The shared helper's 300s proxy timeout also applies to /sso-auth. Raise
      # both directions to 1 hour for ThirtyFile's auth checks only.
      extraAuthLocationConfig = ''
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
      '';
      extraServerConfig = ''
        ${rangeGate}
        deny all;
      '';
      extraLocationConfig = ''
        # See the map in http.nix: sibling *.electronerds.com navigations are
        # same-site, but ThirtyFile single-user mode only understands
        # same-origin/none. Genuine cross-site values are preserved.
        proxy_set_header Sec-Fetch-Site $thirtyfile_sec_fetch_site;
      '';
    })
    // {
      serverAliases = [ "files.www.${constants.BASE_DOMAIN}" ];
    };

  system.activationScripts.thirtyfile-init = ''
    uid=${toString THIRTYFILE_UID}
    gid=${toString THIRTYFILE_GID}
    # Do not scaffold a shadow tree on the root filesystem if the private
    # ZFS dataset is down.
    if mountpoint -q /electronerds/ds-private; then
      base=${DATA_BASE}
      mkdir -p "$base/data" "$base/storage"
      if [ "$(stat -c %u "$base")" != "$uid" ]; then
        chown -R "$uid:$gid" "$base"
      else
        chown "$uid:$gid" "$base/data" "$base/storage"
      fi
    else
      echo "thirtyfile-init: /electronerds/ds-private not mounted - skipping (ZFS down?)" >&2
    fi
  '';
}
