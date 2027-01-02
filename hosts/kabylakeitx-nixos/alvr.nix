{ inputs, pkgs, ... }:

{
  # ALVR uses NVENC when SteamVR selects the RTX 2060. Keep the ThinkPad's
  # SteamVR/ADB integration fixes and the Precision's NVIDIA compositor fixes,
  # but not the ThinkPad's Intel-only VAAPI workarounds.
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

    # Keep the Steam client and SteamVR on the RTX 2060. The outer steam-run
    # provides the FHS paths expected by pressure-vessel on NixOS. Steam's
    # desktop client also needs regular mode and no Steam Input grab for usable
    # input in the Plasma Wayland session.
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

    ".local/share/Steam/config/steamvr.vrsettings" = {
      source = ./steamvr.vrsettings;
      force = true;
    };
  };

  # ALVR saves negotiated OpenVR settings back to session.json. Keep that file
  # writable instead of linking it into the immutable Nix store; otherwise every
  # SteamVR restart reloads the old settings and requests another restart.
  home-manager.users.cjdell.home.activation.alvrSessionWritable = ''
    if [ -L "$HOME/.config/alvr/session.json" ]; then
      rm "$HOME/.config/alvr/session.json"
    fi
    if [ ! -e "$HOME/.config/alvr/session.json" ]; then
      install -D -m 644 ${./alvr-session.json} "$HOME/.config/alvr/session.json"
    fi
  '';
}
