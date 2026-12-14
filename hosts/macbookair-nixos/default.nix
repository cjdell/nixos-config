# MacBookAir-NixOS adopted into the fleet flake (2026-12-13, colin-style
# unification). Apple MacBook Air (M1, 2020) — `apple,t8103` / `apple,j313` —
# running Asahi Linux on aarch64-linux. It is the fleet's aarch64 build
# machine: zen3-nixos (hosts/zen3-nixos/default.nix `nix.buildMachines`) SSHes
# here as `cjdell` to dispatch aarch64-linux derivations (the Pi 5 netboot
# image), so `nix.settings.trusted-users = [ "cjdell" ]` below and the shared
# RSA key in users/cjdell/nix.nix are load-bearing for that trust.
#
# Unlike the x86_64 `hosts/*` directories, this host is NOT built by the
# auto-discovery loop in flake.nix (which pins `system = "x86_64-linux"`): the
# filter excludes `macbookair-nixos` and defines it manually via
# `mkHostFor "aarch64-linux" "macbookair-nixos"` — same contract as the
# hand-defined `grafton-router` entry. mkHostFor still supplies
# common/system.nix + users/cjdell + home-manager, so the Asahi- and
# llama-server-specific settings live in the inline module below.
#
# The `llamaServerPackage` specialArg (the PrismML llama.cpp fork's aarch64
# Vulkan build, for `Ternary-Bonsai-…-PQ2_0.gguf`) is provided by flake.nix's
# mkHostFor; `llama-server.nix` reads it and applies the POSIX ACL that lets
# the `llama-cpp` service user read `~/Models` — which is why the user below
# keeps `homeMode = "0710"` (execute-only group mask so the ACL's `--x` on
# `/home/cjdell` survives `update-users-groups.pl`).
{ nixos-apple-silicon, ... }:

[
  # Asahi kernel, firmware and peripheral support (nixos-apple-silicon).
  nixos-apple-silicon.nixosModules.apple-silicon-support

  # Rootless podman + dockerCompat + podman-compose (the standalone
  # container.nix; dive / podman-tui come from packages.nix below).
  ../../common/podman.nix

  ./hardware-configuration.nix
  ./llama-server.nix
  ./tailscale.nix

  ({ lib, pkgs, ... }: {
    # Skip the fleet's sharedPackages: its GPU-inspector list carries
    # `intel-gpu-tools`, which nixpkgs marks x86_64-only, so the whole list
    # refuses to evaluate on this aarch64 host. This box declares its own
    # aarch64-clean list in ./packages.nix (the option's documented escape
    # hatch — same pattern as machines/macbook-pro-2009). Everything else in
    # common/system.nix (nix settings, openssh, timezone, locale, build-client,
    # sudo, nix-ld, stateVersion) still applies.
    sharedPackages.enable = false;

    # ---- Asahi / M1 boot -------------------------------------------------
    # m1n1 + U-Boot chain a systemd-boot on the ESP; EFI variables are managed
    # by the Asahi installer, so never touch them.
    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = false;

    # The Asahi kernel build otherwise needs >70G of scratch space because
    # nixpkgs enables CONFIG_DEBUG_INFO / CONFIG_DEBUG_INFO_BTF, which this
    # machine doesn't have room for. Disabling debug info roughly halves the
    # build footprint. Remove this block if the disk is ever enlarged.
    #
    # DEBUG_INFO and friends are hidden choice-selected symbols; use
    # `option no` so the nixpkgs option checker only warns when Kconfig drops
    # them from the final .config instead of failing the build.
    boot.kernelPatches = [
      {
        name = "disable-debug-info";
        patch = null;
        structuredExtraConfig = with lib.kernel; {
          DEBUG_INFO = lib.mkForce (option no);
          DEBUG_INFO_NONE = yes;
          DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT = lib.mkForce no;
          DEBUG_INFO_DWARF4 = lib.mkForce no;
          DEBUG_INFO_DWARF5 = lib.mkForce no;
          DEBUG_INFO_REDUCED = lib.mkForce (option no);
          DEBUG_INFO_BTF = lib.mkForce (option no);
          DEBUG_INFO_BTF_MODULES = lib.mkForce (option no);
          MODULE_ALLOW_BTF_MISMATCH = lib.mkForce (option no);
          GDB_SCRIPTS = lib.mkForce (option no);
          # These BPF options depend on DEBUG_INFO_BTF and are dropped with it.
          NET_SCH_BPF = lib.mkForce (option no);
          SCHED_CLASS_EXT = lib.mkForce (option no);
        };
      }
    ];

    # ---- Networking ------------------------------------------------------
    networking.networkmanager.enable = true;

    # Accept remote build jobs from zen3-nixos (aarch64 dispatch): zen3's nix
    # daemon SSHes here as cjdell via nix.buildMachines and must be able to
    # realise paths into this store.
    nix.settings.trusted-users = [ "cjdell" ];

    # ---- Asahi graphics / audio / keyboard -------------------------------
    hardware = {
      graphics = {
        enable = true;
        enable32Bit = lib.mkForce false;
      };

      asahi = {
        setupAsahiSound = true;

        # Peripheral firmware (Wi-Fi / Bluetooth / webcam / sound codec) is the
        # non-free, non-redistributable `firmware.cpio` the Asahi installer puts
        # on the ESP at `/boot/vendorfw`. `nixos-apple-silicon`'s default
        # `peripheralFirmwareDirectory` probes `builtins.pathExists
        # /boot/vendorfw/firmware.cpio` — a genuinely IMPURE read of the real
        # `/boot`, so this host is rebuilt ON ITSELF **with `--impure`** (the
        # Asahi firmware is exactly the "impure read comes back" case the
        # --impure policy carves out; a hard `/boot/vendorfw` path value would
        # itself fail to copy into the store under pure eval). The 31 MB blob is
        # deliberately NOT vendored into the shared flake source.
        #
        #   sudo nixos-rebuild switch --impure --flake .#macbookair-nixos   # on the M1
        #
        # Without `/boot/vendorfw` (any other machine) the default resolves to
        # null and the "firmware location appears incorrect" assertion fires —
        # pass `hardware.asahi.peripheralFirmwareDirectory` to build remotely.
        # peripheralFirmwareDirectory = ./firmware;
      };
    };

    # Apple keyboard map for any X11 session.
    services.xserver.xkb.layout = "gb";
    services.xserver.xkb.options = "apple:badmap";

    # Ozone Wayland support in Chromium / Electron apps.
    environment.sessionVariables.NIXOS_OZONE_WL = "1";

    # ---- Never sleep (it is a build box) ---------------------------------
    # systemd-logind's `HandleLidSwitch` defaults to `suspend`, which put this
    # machine to sleep seconds after boot whenever the lid was closed. Ignore
    # lid/power/suspend keys and idle, and refuse every sleep verb at the
    # systemd level so nothing (logind, a desktop, `systemctl suspend`, ...)
    # can put the machine to sleep.
    services.logind.settings.Login = {
      HandleLidSwitch = "ignore";
      HandleLidSwitchExternalPower = "ignore";
      HandleLidSwitchDocked = "ignore";
      HandleSuspendKey = "ignore";
      HandleHibernateKey = "ignore";
      IdleAction = "ignore";
    };

    systemd.sleep.settings.Sleep = {
      AllowSuspend = false;
      AllowHibernation = false;
      AllowHybridSleep = false;
      AllowSuspendThenHibernate = false;
    };

    # ---- User (users/cjdell supplies uid 1000, groups, keys, home-manager)
    # The aarch64 host's own profile overrides that don't belong in the
    # fleet-wide users/cjdell: the nushell login shell, and `homeMode =
    # "0710"` — `update-users-groups.pl` chmods the home to `homeMode` on every
    # activation, resetting any POSIX ACL mask. `0710` grants the owning group
    # execute-only (traverse, not list) access, so the ACL that lets the
    # `llama-cpp` service user reach `~/Models` keeps an effective `--x` mask
    # instead of being masked to `---` by the fleet default `0700`.
    users.users.cjdell = {
      homeMode = "0710";
      shell = pkgs.nushell;
      extraGroups = [
        "podman"
        "libvirtd"
      ];
    };
    users.groups.podman = { };

    # Brave Search key: this host has no sops, so the default
    # /run/secrets/brave_api_key (users/cjdell/opencode.nix) can never exist.
    # The key is a one-time locally-installed file (chmod 600, cjdell-owned,
    # never in the repo or the Nix store); point the brave MCP server at it.
    home-manager.users.cjdell.programs.opencode.braveApiKeyFile = "/home/cjdell/.config/brave/api_key";

    programs.nushell.enable = true;
    programs.zsh.enable = true;

    # Keep the standalone's nushell direnv prompt hook (was cjdell.nix).
    home-manager.users.cjdell.programs.nushell = {
      enable = true;
      extraConfig = ''
        $env.config = {
          hooks: {
            pre_prompt: [{ ||
              if (which direnv | is-empty) {
                return
              }

              direnv export json | from json | default {} | load-env
              if 'ENV_CONVERSIONS' in $env and 'PATH' in $env.ENV_CONVERSIONS {
                $env.PATH = do $env.ENV_CONVERSIONS.PATH.from_string $env.PATH
              }
            }]
          }
        }
      '';
    };

    # ---- Desktop / VM / apps ---------------------------------------------
    programs.firefox.enable = true;
    programs.virt-manager.enable = true;

    virtualisation.libvirtd = {
      enable = true;
      qemu = {
        package = pkgs.qemu_kvm;
        runAsRoot = true;
        swtpm.enable = true;
      };
    };

    environment.systemPackages = (import ./packages.nix) pkgs;

    # ---- llama.cpp router server (see llama-server.nix) ------------------
    services.llama-server = {
      enable = true;
      modelsDir = "/home/cjdell/Models";
      # Keep only one model resident at a time. Both GGUFs are ~7 GiB, so
      # letting the router cache more than one (the llama.cpp default is 4)
      # would page heavily on this 16 GiB machine.
      modelsMax = 1;
      # Expose the API on the LAN/tailnet (firewall is off fleet-wide, so
      # openFirewall is a no-op; set `apiKey` before doing this on an
      # untrusted network: router mode lets clients load arbitrary models).
      host = "0.0.0.0";
      openFirewall = true;
      # Honeykrisp advertises only half of the 16 GiB of unified memory as the
      # GPU heap by default (~7723 MiB), capping the context window. HK_SYSMEM
      # overrides that advertised size in bytes; 12 GiB leaves ~3 GiB for the
      # OS while allowing larger contexts to load.
      environment.HK_SYSMEM = toString (12 * 1024 * 1024 * 1024);
      contextSize = 131072;
      # Per-model options (`--models-preset`). Only the Qwen GGUF carries the
      # MTP head, so speculative decoding is enabled just for it; both models
      # get the global q8_0 KV cache and flash attention from `extraFlags`.
      modelsPreset = toString (
        pkgs.writeText "llama-models.ini" ''
          version = 1

          [Qwen3.5-9B-UD-Q5_K_XL]
          spec-type = draft-mtp
          spec-draft-n-max = 2
          cache-type-k-draft = q8_0
          cache-type-v-draft = q8_0
        ''
      );
      extraFlags = [
        "--cache-type-k"
        "q8_0"
        "--cache-type-v"
        "q8_0"
        "--flash-attn"
        "on"
        "--parallel"
        "1"
      ];
    };

    system.stateVersion = "24.11";
  })
]
