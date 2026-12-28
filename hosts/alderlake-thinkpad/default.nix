{ sops-nix, ... }:

[
  sops-nix.nixosModules.sops

  ../../common/gnome.nix
  ../../common/podman.nix
  ../../common/printer.nix
  ../../common/sops.nix
  ../../users/cjdell

  ./tailscale.nix

  ({ lib, pkgs, inputs, ... }: {
    imports = [
      ./ai.nix
      ./hardware-configuration.nix
      ./ocak.nix
    ];

    # Remote Nix builds: zen3-nixos via common/build-client.nix (imported
    # through common/system.nix); root key authorized in
    # hosts/zen3-nixos/default.nix. max-jobs = 1 there keeps local builds as
    # a fallback when zen3 is down.

    services.fprintd.enable = true;

    # ALVR's VAAPI encoder needs the Intel Media driver in addition to Mesa's
    # Vulkan drivers. The graphics module adds these to /run/opengl-driver.
    hardware.graphics.extraPackages = [ pkgs.intel-media-driver ];

    # 16 GiB swapfile: evaluating this flake (~20 hosts + the zed package graph)
    # can exceed RAM and OOM the machine (see systemd-oomd kills in dmesg).
    swapDevices = [
      {
        device = "/swapfile";
        size = 16384;
      }
    ];

    sops.secrets.tailscale_pre_auth_key = { };

    services.displayManager.autoLogin.enable = lib.mkForce false;

    services.udev.packages = [
      # pkgs.platformio-core
      pkgs.openocd
    ];

    # USB access stuff
    services.udev.extraRules = ''
      SUBSYSTEM=="usb", ATTR{idVendor}="1a86", ATTR{idProduct}=="8010", GROUP="plugdev"
      SUBSYSTEM=="usb", ATTR{idVendor}="4348", ATTR{idProduct}=="55e0", GROUP="plugdev"
      SUBSYSTEM=="usb", ATTR{idVendor}="1a86", ATTR{idProduct}=="8012", GROUP="plugdev"
    '';
    users.groups.plugdev.members = [ "cjdell" ];
    users.groups.plugdev = { };

    environment.systemPackages = with pkgs; [
      binutils
      gnumake
      clang

      rustup
      cargo-binutils
      gcc
      probe-rs-tools
      wlink

      nodejs

      # Epic/GOG/Amazon launcher; uses the Steam runtime + Proton enabled below.
      heroic

      # VR streaming to the Quest; SteamVR is provided by programs.steam below.
      # Crane splits dependency artifacts from the application build so an
      # interrupted ALVR build can reuse completed Cargo artifacts.
      (pkgs.callPackage ./alvr-crane.nix {
        craneLib = inputs.crane.mkLib pkgs;
      })
      android-tools
    ];

    programs.steam.enable = true;

    # programs.zed-editor = {
    #   enable = true;
    #   load_direnv = "shell_hook";
    # };
  })

  # This machine runs GNOME, but ~/.config still carries GTK settings written by
  # KDE Plasma's kde-gtk-config during the initial setup (Aug 2026), pointing at
  # the Breeze icon/cursor themes which are not installed here. That left GNOME
  # with a fallback (white square) cursor and missing window-decoration icons.
  # Point GTK/GNOME at the installed Adwaita theme instead and neutralise the
  # stale KDE GTK files.
  ({ pkgs, ... }: {
    home-manager.users.cjdell = {
      programs.gnome-shell = {
        enable = true;
        extensions = [
          { package = pkgs.gnomeExtensions.appindicator; }
        ];
      };

      gtk = {
        enable = true;
        theme.name = "Adwaita";
        iconTheme.name = "Adwaita";
        cursorTheme.name = "Adwaita";
        # The gtk module manages ~/.gtkrc-2.0, which still holds stale KDE
        # (Breeze) settings from the initial Plasma setup. Force-overwrite it
        # or home-manager activation fails with "would be clobbered".
        gtk2.force = true;
      };

      dconf.settings."org/gnome/desktop/interface" = {
        cursor-theme = "Adwaita";
        icon-theme = "Adwaita";
        gtk-theme = "Adwaita";
      };

      # Remove stale KDE-generated GTK files (settings.ini is managed by the gtk
      # module above; these are not).
      home.file = {
        ".config/gtkrc" = {
          text = "";
          force = true;
        };
        ".config/gtkrc-2.0" = {
          text = "";
          force = true;
        };
        ".config/gtk-3.0/gtk.css" = {
          text = "";
          force = true;
        };
        ".config/gtk-3.0/colors.css" = {
          text = "";
          force = true;
        };
        ".config/gtk-4.0/gtk.css" = {
          text = "";
          force = true;
        };
        ".config/gtk-4.0/colors.css" = {
          text = "";
          force = true;
        };
        ".local/bin/adb" = {
          source = pkgs.android-tools + "/bin/adb";
          force = true;
        };
      };
    };
  })
]
