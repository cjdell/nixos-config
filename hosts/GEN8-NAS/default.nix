{ sops-nix, disko-zfs, ... }:

[
  sops-nix.nixosModules.sops
  disko-zfs.nixosModules.default

  ../../common/nosleep.nix
  ../../common/sops.nix

  ./backup-host.nix
  ./backup.nix
  ./containers.nix
  ./forgejo.nix
  ./hardware-configuration.nix
  ./monitoring.nix
  ./networking.nix
  ./nfs.nix
  ./samba.nix
  ./scrutiny.nix
  ./tailscale.nix
  ./win11-zvol.nix

  ({ pkgs, ... }: {
    environment.systemPackages = with pkgs; [
      lsiutil
      sasutils
    ];

    sops = {
      secrets = {
        tailscale_pre_auth_key = { };
      };
    };
  })
]
