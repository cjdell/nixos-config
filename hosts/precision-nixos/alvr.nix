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
    # Steam Linux Runtime's bubblewrap self-test executes `true` from /bin.
    "L+ /bin/true - - - - ${pkgs.coreutils}/bin/true"
  ];

  home-manager.users.cjdell.home.file = {
    ".local/bin/adb".source = pkgs.android-tools + "/bin/adb";
    ".local/bin/adb".force = true;

    # The Quadro has only 4 GiB of VRAM. Steam's CEF client otherwise takes
    # most of it and SteamVR cannot allocate its dashboard textures. Disable
    # GPU acceleration only in the Steam client; SteamVR/games still use the
    # NVIDIA driver. The outer steam-run also provides the FHS paths expected
    # by pressure-vessel on NixOS.
    ".local/share/applications/steam.desktop".source = pkgs.writeText "steam.desktop" ''
      [Desktop Entry]
      Name=Steam
      Comment=Application for managing and playing games on Steam
      Exec=${pkgs."steam-run"}/bin/steam-run ${pkgs.steam}/bin/steam -cef-disable-gpu %U
      Icon=steam
      Terminal=false
      Type=Application
      Categories=Network;Game;
      MimeType=x-scheme-handler/steam;x-scheme-handler/steamlink;
    '';
  };
}
