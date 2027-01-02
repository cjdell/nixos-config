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
    # input in the Plasma Wayland session. NODEVICE_SELECT keeps CEF on the same
    # NVIDIA Vulkan device as SteamVR; otherwise dashboard overlay textures fail
    # with VROverlayError_InvalidTexture.
    ".local/share/applications/steam.desktop".source = pkgs.writeText "steam.desktop" ''
      [Desktop Entry]
      Name=Steam
      Comment=Application for managing and playing games on Steam
      Exec=env NODEVICE_SELECT=1 __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only ${pkgs."steam-run"}/bin/steam-run ${pkgs.steam}/bin/steam -nojoy -nobigpicture %U
      Icon=steam
      Terminal=false
      Type=Application
      Categories=Network;Game;
      MimeType=x-scheme-handler/steam;x-scheme-handler/steamlink;
    '';

    # ALVR can launch Steam itself, so give its dashboard the same environment.
    ".local/share/applications/alvr.desktop".source = pkgs.writeText "alvr.desktop" ''
      [Desktop Entry]
      Version=1.0
      Type=Application
      Name=ALVR
      GenericName=Game
      Comment=ALVR is an open source remote VR display which allows playing SteamVR games on a standalone headset such as Gear VR or Oculus Go/Quest.
      Exec=env NODEVICE_SELECT=1 __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only alvr_dashboard
      Icon=alvr
      Categories=Game;
      StartupNotify=true
      StartupWMClass=alvr.dashboard
    '';

  };

  # ALVR rewrites session.json after negotiating a stream, and SteamVR rewrites
  # steamvr.vrsettings when it saves its settings. Both files must be writable;
  # Home Manager's Nix-store symlinks would make ALVR reload stale settings and
  # request another SteamVR restart after every connection.
  home-manager.users.cjdell.home.activation.alvrWritableFiles = {
    after = [ "linkGeneration" ];
    before = [ ];
    data = ''
      if [ -L "$HOME/.config/alvr/session.json" ]; then
        rm "$HOME/.config/alvr/session.json"
      fi
      if [ ! -e "$HOME/.config/alvr/session.json" ]; then
        install -D -m 644 ${./alvr-session.json} "$HOME/.config/alvr/session.json"
      fi

      if [ -L "$HOME/.local/share/Steam/config/steamvr.vrsettings" ]; then
        rm "$HOME/.local/share/Steam/config/steamvr.vrsettings"
      fi
      if [ ! -e "$HOME/.local/share/Steam/config/steamvr.vrsettings" ]; then
        install -D -m 644 ${./steamvr.vrsettings} "$HOME/.local/share/Steam/config/steamvr.vrsettings"
      fi
    '';
  };
}
