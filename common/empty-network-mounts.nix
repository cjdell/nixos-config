{ config, lib, ... }:

let
  networkFsTypes = [
    "9p"
    "afs"
    "cifs"
    "cifs3"
    "ceph"
    "glusterfs"
    "nfs"
    "nfs4"
    "orangefs"
    "pvfs2"
    "smbfs"
  ];

  networkFilesystems = lib.filterAttrs (
    _: fs: fs.enable && builtins.elem fs.fsType networkFsTypes
  ) config.fileSystems;

  mountOptions =
    fs:
    lib.concatStringsSep "," (
      lib.filter (option: !lib.hasPrefix "x-systemd." option && option != "noauto") fs.options
    );
in
{
  # fileSystems entries are also emitted to fstab. Define the complete mount
  # unit as well: /etc/systemd/system units take precedence over the
  # fstab-generator unit, so this condition is evaluated before every managed
  # network mount is activated.
  systemd.mounts = lib.mapAttrsToList (_: fs: {
    what = fs.device;
    where = fs.mountPoint;
    type = fs.fsType;
    options = mountOptions fs;
    wantedBy = [ "remote-fs.target" ];
    after = [ "network-online.target" ];
    unitConfig.ConditionPathIsEmpty = fs.mountPoint;
  }) networkFilesystems;
}
