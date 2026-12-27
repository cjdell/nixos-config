{ sops-nix, ... }:

[
  sops-nix.nixosModules.sops

  ../../common/gnome.nix
  ../../common/podman.nix
  ../../common/printer.nix
  ../../common/sops.nix
  ../../users/cjdell

  ./tailscale.nix

  ({ lib, pkgs, ... }: {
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
      # Steam's sandbox has a minimal PATH, so use the user-profile ADB explicitly.
      (pkgs.alvr.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./alvr-adb-path.patch
          ./alvr-bindgen-0.72.1.patch
          ./alvr-cargo-target-dir.patch
          ./alvr-drm-shim-path.patch
        ];
        cargoHash = "sha256-p3dQ+W4udIRfzkiK7r/0N6n1GRAsmVh+7ez08ttiynQ=";
        cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
          name = "alvr-20.14.1";
          src = pkgs.alvr.src;
          hash = "sha256-p3dQ+W4udIRfzkiK7r/0N6n1GRAsmVh+7ez08ttiynQ=";
          patches = [ ./alvr-bindgen-0.72.1.patch ];
        };
        preBuild = (old.preBuild or "") + ''
          # Keep postBuild's nested cargo invocations in the same target
          # directory as the main cargoBuildHook invocation.
          export CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu

          # libspa-sys 0.8.0 needs bindgen 0.72's clang_macro_fallback()
          # workaround for the installed Clang/PipeWire headers. Disable the
          # unused experimental feature so no additional crates are needed.
          sed -i 's/self\.0\.call("SetSelection"/self.0.call::<()>("SetSelection"/' \
            ../alvr-20.14.1-vendor/source-registry-0/ashpd-0.8.1/src/desktop/clipboard.rs
          sed -i '/\[build-dependencies.bindgen\]/,/^\[/s/version = "0.69"/version = "0.72.1"/' \
            ../alvr-20.14.1-vendor/source-registry-0/libspa-sys-0.8.0/Cargo.toml
          sed -i '/^    "experimental",$/d' \
            ../alvr-20.14.1-vendor/source-registry-0/libspa-sys-0.8.0/Cargo.toml
          sed -i '/\.header("wrapper\.h")/a\        .clang_macro_fallback()' \
            ../alvr-20.14.1-vendor/source-registry-0/libspa-sys-0.8.0/build.rs
        '';
      }))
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
