{ home-manager, ... }:

[
  ../../common/amdgpu.nix
  ../../common/desktop.nix
  ../../common/nfs.nix
  ../../common/nosleep.nix
  ../../common/podman.nix
  ../../common/sunshine.nix
  ../../common/wine.nix

  # The linuxserver/foldingathome container (common/folding-at-home.nix) is
  # retired here: it folded nothing on this box (v7 image, no FahCore ever
  # spawned, and its Web Control answered on 0.0.0.0:7396 without ever
  # sending state), while the v8 image cannot see an AMD GPU at all — that is
  # what common/folding-at-home-native.nix is for, on the heaters. Folding is
  # not this host's job (it is the fleet's build + AI box), so there is no
  # replacement: the imports, the `fah` user (uid 7396), the /srv/fah
  # activation script and the sops `fah-env` template are all gone with them.
  # The module itself stays for N100-NAS and the legacy machines/* configs.

  ./ai
  # Dev PostgreSQL (loopback-only, trust) for hass-rs's persistence layer.
  ./postgres.nix
  # Base nginx (services.nginx.enable + temp/spill dirs). Lives here, NOT in
  # ./netboot.nix: nginx fronts every AI/TLS vhost on this host, so disabling
  # the Pi 5 netboot module must not take the whole HTTP surface down.
  ./nginx.nix
  # ACME (Route 53 DNS-01) + nginx TLS vhost for *.ai.chrisdell.info
  ./tls.nix
  # ./litellm.nix
  # ./open-webui.nix
  ./hardware-configuration.nix
  # ./netboot.nix
  # The RPi 5 netboot bundle (bind-mounts the gc-rust-node pi5-netboot output
  # at /etc/tftp/e9cf02dc — the eeprom boot files are part of this system now;
  # deployment values live in ./pi5-deploy.nix).
  # ./pi5-netboot.nix
  # ./pi5-deploy.nix
  # The forked DeepSeek Harness Web GUI served on this host (no proxy; settings
  # per machine, keyed by this host's IP) — see common/dsh-web-service.nix.
  # ./dsh-harness.nix

  # One-time root partition resize (completed 2026-08-14: / 181G->250G,
  # /home 750G->681G).
  #
  # The 2026-12-06 run was ABORTED after it had already deleted p5's GPT
  # entry: the filesystem was intact, and /home has been restored as
  # nvme0n1p4.  Do NOT re-arm this without re-reading docs/resize-once.md
  # and re-checking every hardcoded offset against `sfdisk -d`; the module
  # deletes the partition named by HOME_UUID before it moves /.
  # ./resize-once.nix

  ({ lib, pkgs, ... }: {

    # 74:56:3c:6f:aa:16

    environment.systemPackages = with pkgs; [
      xxd
      # opencode
      # nodejs moved to the user profile: users/cjdell/home.nix (home.packages)

      # Build-machine tooling. This host is the fleet's Nix builder
      # (alderlake-thinkpad / macbook-pro-2009 offload here) and also drives
      # the `nest` firmware build (self-hosted Nest thermostat server + the
      # GTVHacker 2.6.37 kernel uImage). These are what that workflow reaches
      # for outside a Nix derivation. The 2008 ARM cross-toolchain is i686 and
      # now runs NATIVELY here (the kernel has IA32 emulation, so no qemu-i386):
      # the nest flake rewrites its ELF interpreter with `patchelf` — see
      # nest/firmware/default.nix.
      bc
      cpio
      file
      gnumake
      patchelf
      ubootTools # mkimage, for the uImage
    ];

    # zram swap: the llama-swap r9700 RAM prompt cache (`-cram 65536` in
    # ./ai/llama-swap.nix) grows to ~64 GB of anonymous memory under sustained
    # pi-ai use. With no swap the kernel has nothing to reclaim, and a second
    # model load global-OOM'd llama-server 4x in 5 days (Aug 2026). zram lets
    # the cache keep using all FREE RAM but makes its cold pages reclaimable
    # under pressure (swapped compressed) instead of killing the process. ~25%
    # of RAM as a lazily-allocated zstd device; bump if big second loads still
    # churn, or drop to 12% if you'd rather it eat less when full.
    zramSwap = {
      enable = true;
      memoryPercent = 25;
    };

    # system.autoRollback.enable = true;

    # Build aarch64-linux (Raspberry Pi 5 netboot — flake now lives in
    # ~/Projects/gc-business/gc-rust-node) on the MacBookAir instead of
    # cross-building: `nix build path:/home/cjdell/Projects/gc-business/gc-rust-node#...`
    # on this host evaluates here and dispatches aarch64-linux drv to the MacBook,
    # copying results back into this store (build inputs for the pi5-netboot
    # bundle; the Pi itself boots the bundle's snapshot served over NFS at
    # /exports/nix-store — see ./pi5-netboot.nix). The daemon (root) SSHes to
    # the MacBook as cjdell; the key below is authorized there, and cjdell is in
    # trusted-users in the MacBook's /home/cjdell/nixos-config/configuration.nix.
    # Address = the router's static DHCP lease for its wired `enu1` MAC
    # 00:0e:c6:8e:b3:ff (hosts/grafton-router/networking/dns.nix); it used to
    # reach this box at a dynamic .191 because the lease named the wrong MAC.
    nix = {
      # Local build tuning. This box is the fleet's builder: keep the store
      # deduplicated, and let the operator (not just root) drive extra
      # substituters/builders via --option.
      settings = {
        auto-optimise-store = true;
        trusted-users = [
          "root"
          "cjdell"
        ];
        # NixOS defaults to max-jobs = "auto" (all 32 logical CPUs) with
        # cores = 0, so a wide dependency graph can spawn 32 jobs each running
        # `make -j32`. Cap concurrency at the physical core count, but leave
        # cores = 0 so a lone heavy build (the nest kernel uses
        # -j$NIX_BUILD_CORES) still uses every thread.
        max-jobs = 16;
        cores = 0;
      };

      distributedBuilds = true;
      buildMachines = [
        {
          hostName = "cjdell@192.168.49.69";
          systems = [ "aarch64-linux" ];
          maxJobs = 4;
          sshKey = "/root/.ssh/id_ed25519";
          # The linux-rpi kernel drv requires the big-parallel system feature;
          # without advertising it nix keeps that drv local and fails with a
          # platform mismatch. The MacBook's nix.conf has big-parallel.
          supportedFeatures = [ "big-parallel" ];
        }
      ];
    };

    # The fleet's build server role: every other machine in this flake
    # declares zen3 as its remote builder via common/build-client.nix
    # (ssh-ng as root, key /root/.ssh/id_ed25519 on each client). Authorize
    # each client's root PUBLIC key here; to onboard a new/reinstalled host:
    #   sudo ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519 -N ''   # on the client
    #   # add the printed .pub here, then nixos-rebuild switch on zen3
    # Hosts whose key is missing simply fall back to local builds (max-jobs 1).
    # Still outstanding: rocketlakelatitude, 3d-printer-server (offline when
    # this was written) and the remaining legacy machines/* boxes.
    users.users.root.openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICx2X9y6tglYE8dnTPW1j28iSmv8wftzaVhpUulB5fez root@alderlake-thinkpad (nix builder)"
      # The 2-core/7 GiB MacBook Pro 2009 offloads everything here (its pctv320cx
      # kernel module needs a full nixpkgs kernel + Rust bindings built; see
      # machines/macbook-pro-2009/default.nix).
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPNeoqpYHVpKyITDcHn9ncm7XBNv9zLwg9+yPhDMGcMu root@macbook-pro-2009-nixos (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMgcSOWkLYRHDyS5TslrqjrZ8vf0wcVwgqv7ak68Ku8K root@grafton-router (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDCaae9Avcy78n81Xep1/JabO8SnfNHzQXSj6FJYOqUk root@N100-NAS (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeugl6bwVy9n/4FX3xuUDs6bMrQifWZROJwv3TK/zSw root@GEN8-NAS (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEm2NQfhWPdGkDsDQQDx/yJTeNceNWgqQMStW4ESixib root@N40L-NAS (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEqKYLh/zb6s1MWILerRlIQ2AiqJHJHNbTt7CTze/5zX root@gatling-services (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKRvbzK5uAlww+wmGRk8Y6Tfe0As7Z3FUDo9/16tPT11 root@haswellatx-nixos (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICz9IKHBT5WoeiTooTqU0YdTjTo9toRZp44aoIQfvUE4 root@asus-i7-6700-nixos (nix builder)"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEYNL22AWqq7A7e7Nue/vt2LvV1mr7edMHH5NK0uKKP4 root@kabylakeitx-nixos (nix builder)"
      # hp-z240-xeon-1240v6-nixos — adopted 2026-11-14 (fresh install of the
      # blank Micron NVMe, .59). Key also appended live to /root/.ssh/
      # authorized_keys so its nixos-install could use zen3 as a builder;
      # this line makes it survive zen3's next switch.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ1dymjPguf/uFGmpITUMcf/riXQ78onZyvY2j/FuJZl root@hp-z240-xeon-1240v6-nixos (nix builder)"
      # asus-x555la-nixos — the e-waste X555LA laptop (i3-4030U, 2c/4t),
      # adopted 2026-11-18. Key generated on the box during adoption; without
      # it its switches silently build on 2 cores (the build-client fallback).
      # Its first switch could not use this anyway: the closure was streamed
      # with `nix-store --export | zstd | ssh 'sudo nix-store --import'`
      # because the laptop had no root key and no trusted-user path.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOgO0jk1JCGbVuaN4F3oOEnNsmfxpMBlemmRSp3AuN4W root@asus-x555la-nixos (nix builder)"
    ];

    boot.kernel.sysctl = {
      # Disable the kernel's memory-allocation profiling. It defaults on
      # (CONFIG_MEM_ALLOC_PROFILING_ENABLED_BY_DEFAULT=y) and Oopsed repeatedly
      # in __pgalloc_tag_sub on 7.2.0, crashing the box (unclean reboots, journal
      # corruption). Also a suspect in the Sep 2026 userspace segfaults.
      "vm.mem_profiling" = 0;

      # enable IPv4 and IPv6 forwarding on all interfaces
      "net.ipv4.conf.all.forwarding" = true;
      "net.ipv6.conf.all.forwarding" = true;

      "net.ipv4.conf.all.arp_filter" = 1;
      "net.ipv4.conf.default.arp_filter" = 1;
    };

    networking = {
      useDHCP = false;
      firewall.enable = false;
      networkmanager.enable = lib.mkForce false;
      nftables.enable = true;
    };

    systemd.network = {
      enable = true;
      wait-online.enable = false;

      links = {
        "10-lan" = {
          matchConfig = {
            MACAddress = "74:56:3c:6f:aa:16";
          };
          linkConfig = {
            Name = "lan";
          };
        };
      };

      netdevs = {
        # Brigde needed for QEMU quests
        "10-brlan" = {
          netdevConfig = {
            Kind = "bridge";
            Name = "brlan";
            MACAddress = "74:56:3c:6f:aa:17";
          };
        };
      };

      networks = {
        "10-lan" = {
          matchConfig.Name = "lan";
          linkConfig.RequiredForOnline = "yes";
          networkConfig = {
            DHCP = false;
          };
          bridge = [ "brlan" ];
        };

        "11-brlan" = {
          matchConfig.Name = "brlan";
          networkConfig = {
            DHCP = true;
            IPv6AcceptRA = true;
          };
        };
      };
    };
  })
]
