# Apple Time Machine destination: dedicated ZFS dataset + Samba + mDNS.
#
# Ported from dbthr33's services/timemachine.nix. macOS uses SMB Time Machine
# (AFP is not supported by current macOS), so this share uses vfs_fruit. The
# dataset is a top-level child of Colin's electronerds pool, not a directory on
# the ext4 root filesystem or inside ds-private.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  POOL = "electronerds";
  DATASET = "${POOL}/ds-timemachine";
  STATE_DIR = "/electronerds/ds-timemachine";
  # Colin's pool currently has limited free space. This is a logical cap, not a
  # reservation; the pool must have enough room for actual backups.
  QUOTA = "500G";

  TM_USER = "timemachine";
  TM_UID = 8973;
  SHARE = "TimeMachine";
in
{
  users.users.${TM_USER} = {
    uid = TM_UID;
    group = "users";
    isSystemUser = true;
    home = STATE_DIR;
    shell = "/run/current-system/sw/bin/nologin";
    description = "Time Machine backup service account";
  };

  services.samba.settings = {
    global = {
      # Avoid macOS changing directory modes through NFS ACEs on ZFS.
      "fruit:nfs_aces" = "no";
    };

    ${SHARE} = {
      comment = "Time Machine Backups";
      path = STATE_DIR;
      browseable = "yes";
      "read only" = "no";
      "guest ok" = "no";
      "valid users" = TM_USER;
      "create mask" = "0644";
      "directory mask" = "0755";

      # Module order is significant (catia -> fruit -> streams_xattr).
      "vfs objects" = "catia fruit streams_xattr";
      "fruit:time machine" = "yes";
      # Store resource forks and metadata in xattrs on ZFS.
      "fruit:resource" = "xattr";
      "fruit:metadata" = "stream";
      # Report allocated rather than logical free space so Time Machine prunes
      # old backups instead of failing mid-run.
      "strict allocate" = "yes";
    };
  };

  # nixpkgs' smbd has no mDNS/Avahi support compiled in. Publish the SMB and
  # Time Machine DNS-SD records explicitly; dk0 must match the share name.
  services.avahi.enable = true;
  # NixOS defaults both publishing switches to off; static service files are
  # ignored until user-service publishing is explicitly enabled.
  services.avahi.settings.publish = {
    disable-publishing = false;
    disable-user-service-publishing = false;
    publish-addresses = true;
  };
  environment.etc."avahi/services/time-machine.service".text = ''
    <?xml version="1.0" standalone='no'?><!--*-nxml-*-->
    <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
    <service-group>
      <name replace-wildcards="yes">%h</name>
      <service>
        <type>_smb._tcp</type>
        <port>445</port>
      </service>
      <service>
        <type>_device-info._tcp</type>
        <port>0</port>
        <txt-record>model=Macmini8,1</txt-record>
      </service>
      <service>
        <type>_adisk._tcp</type>
        <port>9</port>
        <txt-record>dk0=adVN=${SHARE},adVF=0x82</txt-record>
        <txt-record>sys=waMa=0,adVF=0x100</txt-record>
      </service>
    </service-group>
  '';
  systemd.services.avahi-daemon.restartTriggers = [
    config.environment.etc."avahi/services/time-machine.service".source
  ];

  # Create the dataset idempotently during activation. Only chown when it is
  # actually mounted, so a ZFS failure cannot leave a shadow directory on /.
  # Activation PATH does not include /run/current-system/sw/sbin.
  system.activationScripts.timemachine-init = lib.mkAfter ''
    if ! ${config.boot.zfs.package}/bin/zfs list -t filesystem ${DATASET} >/dev/null 2>&1; then
      ${config.boot.zfs.package}/bin/zfs create -o atime=off -o compression=zstd -o quota=${QUOTA} ${DATASET} || true
    fi
    if mountpoint -q ${STATE_DIR}; then
      chown ${TM_USER}:users ${STATE_DIR}
      chmod 0755 ${STATE_DIR}
    else
      echo "timemachine-init: ${STATE_DIR} not mounted - skipping (ZFS down?)" >&2
    fi
  '';

  # NixOS has no services.samba.passwords option. Push the encrypted secret into
  # the SMB passdb on every boot; smbpasswd -a rewrites an existing hash safely.
  systemd.services.timemachine-smb-password = {
    description = "Set the Samba password for the ${TM_USER} Time Machine account";
    wantedBy = [ "multi-user.target" ];
    after = [
      "samba.target"
      "sopsnix.service"
    ];
    requires = [ "samba.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "timemachine-smb-password" ''
        set -euo pipefail
        pw="$(cat ${config.sops.secrets.timemachine_smb_password.path})"
        printf '%s\n%s\n' "$pw" "$pw" | ${pkgs.samba}/bin/smbpasswd -a -s ${TM_USER}
      '';
    };
  };
}
