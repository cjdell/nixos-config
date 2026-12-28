{ inputs, pkgs, ... }:

{
  # ALVR uses NVENC when SteamVR selects the Quadro. Keep the ThinkPad's
  # SteamVR/ADB integration fixes, but not its Intel-only VAAPI workarounds.
  environment.systemPackages = with pkgs; [
    (pkgs.callPackage ./alvr-crane.nix {
      craneLib = inputs.crane.mkLib pkgs;
    })
    android-tools
  ];

  programs.steam.enable = true;

  # SteamVR's launch scripts use #!/bin/bash. NixOS does not provide that
  # path by default, so SteamVR cannot start even when launched by Steam.
  systemd.tmpfiles.rules = [
    "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash"
  ];

  home-manager.users.cjdell.home.file.".local/bin/adb" = {
    source = pkgs.android-tools + "/bin/adb";
    force = true;
  };
}
