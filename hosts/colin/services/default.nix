{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

{
  imports = [
    ./adguard.nix
    # ./bittorrent.nix # replaced by media-requests.nix
    ./thirtyfile.nix
    ./frigate.nix
    ./homeassistant.nix
    ./immich.nix
    ./jellyfin.nix
    ./kanidm.nix
    ./librespeed.nix
    ./mosquitto.nix
    ./postgres.nix
    ./samba.nix
    # ./stremio.nix # retired; data retained for recovery
    # ./polyfin.nix # retired; data retained for recovery
    ./media-requests.nix
    ./status-dashboard.nix
    ./terminal.nix
    ./timemachine.nix
    ./unifi.nix
    ./whoogle.nix
    ./yggdrasil.nix
  ];
}
