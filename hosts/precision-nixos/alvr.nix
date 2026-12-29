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

    # Keep the Steam client and SteamVR on the Quadro. This avoids the CEF /
    # compositor cross-GPU texture failure while leaving games on the normal
    # NVIDIA path. The outer steam-run provides the FHS paths expected by
    # pressure-vessel on NixOS. Steam's desktop client also needs regular mode
    # and no Steam Input grab for usable input in the Plasma Wayland session;
    # ALVR's Quest controller mappings remain configured separately below.
    ".local/share/applications/steam.desktop".source = pkgs.writeText "steam.desktop" ''
      [Desktop Entry]
      Name=Steam
      Comment=Application for managing and playing games on Steam
      Exec=env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only ${pkgs."steam-run"}/bin/steam-run ${pkgs.steam}/bin/steam -nojoy -nobigpicture %U
      Icon=steam
      Terminal=false
      Type=Application
      Categories=Network;Game;
      MimeType=x-scheme-handler/steam;x-scheme-handler/steamlink;
    '';

    ".config/alvr/session.json" = {
      source = ./alvr-session.json;
      force = true;
    };

    ".local/share/Steam/config/steamvr.vrsettings" = {
      source = ./steamvr.vrsettings;
      force = true;
    };
  };
}
