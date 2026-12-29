# zen3-nixos (192.168.49.50) is the fleet's Nix build server: every machine
# here uses it via common/build-client.nix (ssh-ng, 16 remote jobs), with one
# local build slot kept as a fallback (nix.settings.max-jobs = 1) so a host
# can still rebuild itself when zen3 is down — raise that with --max-jobs N.
# Do NOT pass --max-jobs to nixos-rebuild expecting the remote to be used:
# the flag overrides the fallback value, not the remote scheduling.
# sudo nixos-rebuild boot   --flake .
# sudo nixos-rebuild switch --flake .
# (--impure is no longer needed: N100-NAS uses pkgs.stdenv.hostPlatform.system.)
{
  inputs = {
    # nixos-unstable is the default nixpkgs for every host, including
    # grafton-router.
    nixpkgs.url = "github:NixOS/nixpkgs/cdaea047fcab9e534ffff5011e32872ec500665d";
    # Kanidm 1.12 is needed on grafton-router, but bumping the fleet-wide
    # nixpkgs pin would also change unrelated packages and options. Keep a
    # separate, reproducible pin for this one package set.
    kanidm_nixpkgs = {
      url = "github:NixOS/nixpkgs/cdaea047fcab9e534ffff5011e32872ec500665d";
    };
    # Colin remains on Kanidm 1.11.2. This pin predates that release being
    # marked insecure; do not add a permittedInsecurePackages exception.
    kanidm_1_11_nixpkgs = {
      url = "github:NixOS/nixpkgs/09063bd1f2b36fd9fd793c36dfade7bd40a93dfc";
    };
    nixos-hardware = {
      # url = "git+file:///home/cjdell/Projects/nixos-hardware";
      url = "github:cjdell/nixos-hardware/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Asahi Linux support for hosts/macbookair-nixos (M1, aarch64-linux): the
    # Asahi kernel, peripheral firmware and `hardware.asahi` options. Follows
    # this flake's nixpkgs so the whole fleet shares one pin.
    #
    # Pinned to a commit contemporary with this flake's nixpkgs (2026-10-17),
    # NOT floating HEAD and NOT the older standalone rev: nixos-apple-silicon
    # HEAD (Dec) passes a `codecs` arg to `avd-fw` that this pin's `avd-fw`
    # rejects, and the standalone's Sep-29 rev builds a U-Boot defconfig using a
    # Kconfig `check "node_name_not_empty"` that this pin's `kconfiglib` does not
    # recognize (the standalone only avoided it because its u-boot was a cached
    # substitute at its own older pin). This Oct-12 rev satisfies both against
    # 2026-10-17. Raise together with a coordinated nixpkgs bump.
    nixos-apple-silicon = {
      url = "github:nix-community/nixos-apple-silicon/12cd234285d3037cedfab979aa70b75284a59afc";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-utils = {
      url = "github:cjdell/nixos-utils";
      # url = "git+file:///home/cjdell/Projects/nixos-utils";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # microvm host module (grafton-router's virtual-machines/ use it).
    microvm = {
      url = "github:microvm-nix/microvm.nix/2439516f8a0021296b2ffc10d5cd67f984263ae8";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # frigate-whisper: VAD + whisper.cpp transcription of Frigate camera audio.
    # Local path input (the hosted copy is still referenced from grafton-router).
    frigate-whisper = {
      url = "path:/home/cjdell/Projects/frigate-whisper";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # frigate-monitor: static scene-change detection for Frigate cameras.
    frigate-monitor = {
      url = "path:/home/cjdell/Projects/frigate-monitor";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # crane: cargo build slicing used by the meter-relay-rs crate under
    # crates/ (see crates/meter-relay-rs/nix/package.nix). It has no nixpkgs
    # input of its own, so nothing to `follows`.
    crane = {
      url = "github:ipetkov/crane";
    };
    # hass-rs — the shadow Home Assistant hub (crates/home-assistant-rust).
    # The crate is a git submodule, and Nix's git fetcher deliberately omits
    # submodule contents from *this* flake's source, so the infra flake
    # consumes the submodule's own checkout as a git+file input instead.
    # `flake = false`: the crate's own flake is a development convenience;
    # hosts/grafton-router/services/hass-rs.nix callPackages nix/package.nix
    # directly (same contract as meter-relay-rs).
    #
    # git+file (not path:) on purpose: it includes only committed, tracked
    # files, so a local cargo `target/` never ends up in the lock. The input
    # is frozen at the locked commit, so after editing the submodule:
    #   git -C crates/home-assistant-rust add -A && git -C crates/home-assistant-rust commit
    #   nix flake update home-assistant-rust
    # and on a fresh checkout: git submodule update --init crates/home-assistant-rust
    home-assistant-rust = {
      url = "git+file:///home/cjdell/nixos-config/crates/home-assistant-rust";
      flake = false;
    };
    # The Raspberry Pi 5 netboot flake (Pi NixOS config + the gc-node worker it
    # runs). hosts/zen3-nixos/pi5-netboot.nix bind-mounts its pi5-netboot
    # package at /etc/tftp/e9cf02dc. The input freezes at the locked commit, so
    # after editing that repo: commit there first, then refresh with:
    #   nix flake update gc-rust-node
    #
    # git+file (not path:) on purpose — same reasoning as home-assistant-rust
    # above. The path fetcher copies the WHOLE directory, `target/` and `.git`
    # included, so every re-lock hashed and copied 4.8 GB of build tree: four
    # such copies were sitting in zen3's store (33 GB of them unreachable, the
    # largest 18.5 GB and all but 1 MB of it `target/`).
    # git+file takes only committed, tracked files, and follows the checkout's
    # HEAD branch (`cjdell`) — so an uncommitted edit there is invisible until
    # it is committed, which is the point.
    # NB: does NOT follow this flake's nixpkgs — the Pi keeps its own tested
    # pin (gc-rust-node/flake.lock), and zen3 just references the built drv.
    gc-rust-node = {
      url = "git+file:///home/cjdell/Projects/gc-business/gc-rust-node";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Freenet's supervised, self-updating peer and its NixOS module.
    freenet = {
      url = "github:freenet/freenet-core/v1.0.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager/b6cc56a63aff4bbf35f9b147820d3ff55a4acdce";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    stylix = {
      url = "github:nix-community/stylix/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Pinned to 6a72ead81b (2026-12-20), NOT floating HEAD: HEAD's webui
    # derivation fails to build here (@ggml-org/llama-brand brand-favicons
    # copyfile EACCES onto the read-only flake source), hence the
    # `useWebUi = false` override in llamaCppPkgs below.
    #
    # FLOORS for this pin:
    #  * b12611 / #32704 (2026-11-21) — inkling2_loop loop-slot layout. Older
    #    mainline silently garbles Inkling-2-Mini (ppl ~130, no load error);
    #    #32694 (initial inkling2_loop support) is inside it too.
    #  * #32735 (2026-11-22) — "vulkan : support non-contiguous src in SCALE".
    #    WITHOUT IT Inkling-2-Mini decodes at ~20 tok/s on the R9700: SiTU
    #    scales the non-contiguous gate/up halves of the fused gate_up, Vulkan
    #    rejected SCALE there (`ggml_is_contiguous(op->src[0])` in
    #    supports_op) and the scheduler ran both scales of every layer on the
    #    CPU — 194 graph splits/token. Same fix 19.1 -> 53.8 tok/s upstream.
    #    lfm3 only needs b11960; the rest is cream (#32725/#32727 non-UMA
    #    memset, #32799 ignore_merges tokenizer, #32833 inkling chat grammar).
    #  * #35028 / 80ca635e (2026-12-17) + #35052 MTP (2026-12-18) — Mistral 5
    #    Nano (NemoChonk) arch. Without them the mistral5-nano lane dies at
    #    load with "unknown model architecture: 'nemochonk'".
    # Once upstream fixes the webui derivation: restore the floating
    # `url = "github:ggml-org/llama.cpp"`, `nix flake update llama-cpp`, keep
    # the floor notes only, and test-build.
    llama-cpp = {
      # KI3P/llama.cpp 36f1f5f = master + PR #35314 (CUDA/HIP mul_mat path for
      # K<=8), still unmerged upstream (opened 2026-12-20). Without it NemoChonk
      # (Mistral 5 Nano) corrupts prefill on gfx1201 past ~1.3K tokens: its
      # hyper-connection GEMVs (K=1..3, N=3072*ubatch) fall to rocBLAS, which
      # silently miscomputes GEMMs with >65535 grid blocks (ROCm/rocm-libraries
      # #14983; llama.cpp issue #35129, reproduced on this exact R9700 — agent
      # prompts degenerated into token-loop garbage). The PR kernel fixes it
      # and makes ROCm prefill ~2.5x faster. Revert to
      # github:ggml-org/llama.cpp/<rev> once #35314 merges.
      url = "github:KI3P/llama.cpp/36f1f5f942ac9783894376c9396b6fae3818331c";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # PrismML's llama.cpp fork (`prism` branch): a superset of upstream that
    # keeps the GGML Vulkan backend + `qwen35` support while adding the
    # private `PQ2_0`/`PTQ1_0` tensor types (`GGML_TYPE_PQ2_0 = 142`) that
    # `Ternary-Bonsai-2-27B-PQ2_0.gguf` needs (upstream rejects it as "invalid
    # ggml type"). Only hosts/macbookair-nixos consumes it — as
    # `llamaServerPackage` (its aarch64 `vulkan` build drives Mesa's Honeykrisp
    # driver on Asahi). The x86_64 hosts never destructure that specialArg, so
    # this input's x86_64 attributes are never realised. Pinned to the commit
    # the standalone flake ran; bump deliberately.
    llama-cpp-prism = {
      url = "github:PrismML-Eng/llama.cpp/2459f68b5c0eb26261fd5a81682004b93cd645ba";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Avalon: the llama.cpp fork that serves Qwen3.8-Flash-Next with hosted
    # MoE experts + MTP (github.com/freriadoc/Avalon), the engine behind
    # hosts/zen3-nixos/ai/avalon.nix since 2026-11-04. Same input style as
    # llama-cpp above; its .devops/nix tree is unmodified upstream, so
    # ./hosts/zen3-nixos/ai/avalon-package.nix just instantiates it with
    # useRocm + rocmGpuTargets = gfx1201. `nix flake update avalon` to move.
    avalon = {
      url = "github:freriadoc/Avalon";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Upstream llama.cpp ONLY (2026-09-26). The three fork inputs that used to
    # live here are gone: `llama-cpp-mtp` (local /home/cjdell/Projects/llama-mtp,
    # upstream master + the open qwen4exp-MTP PRs #27836/#28097 + unsloth #144
    # tensor borrowing) was the R9700 router's build; `llama-cpp-rdna`
    # (stew675/llama.cpp rdna-boosts) was its HIP predecessor; `llama-cpp-uma`
    # was an unused local checkout of upstream. Upstream master carries
    # `--spec-type draft-mtp`, and the fork's only unique feature was the
    # qwen4exp draft head for Qwen3.8-Flash-Next (~79 GB - impossible on a
    # 32 GiB card), so the forks bought nothing and the router now runs the
    # upstream Vulkan build (see hosts/zen3-nixos/ai/llama-swap.nix).
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko-zfs = {
      url = "github:numtide/disko-zfs";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.disko.follows = "disko";
    };
    # Bleeding-edge Zed: source build tracking zed main (via zed.overlays.default),
    # replaces nixpkgs' zed-editor package which ships the prebuilt release channel.
    zed = {
      url = "github:zed-industries/zed";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      kanidm_nixpkgs,
      kanidm_1_11_nixpkgs,
      nixos-hardware,
      nixos-apple-silicon,
      nixos-utils,
      microvm,
      frigate-whisper,
      frigate-monitor,
      gc-rust-node,
      crane,
      home-assistant-rust,
      freenet,
      sops-nix,
      home-manager,
      plasma-manager,
      stylix,
      llama-cpp,
      llama-cpp-prism,
      avalon,
      disko,
      disko-zfs,
      zed,
    }@inputs:

    let
      system = "x86_64-linux";

      # zed-editor from the zed flake's own package output rather than its
      # overlay: the overlay builds against each host's nixpkgs, which fails on
      # stable nixos-26.05 (nixpkgs' cargo-about passes --features=cli, which
      # the 0.8.2 that zed pins lacks). The flake package builds against zed's
      # own pinned nixpkgs and is a single derivation shared by every host.
      zed-editor-overlay = _final: _prev: {
        # zed-editor = zed.packages.${system}.default;
      };

      # nixos-utils' health SPA pins wasm-bindgen 0.2.129; the current
      # nixpkgs default CLI is 0.2.130 and rejects that schema. Use the
      # versioned CLI while it exists, and retain the default on older pins.
      wasm-bindgen-cli-overlay = _final: prev: {
        wasm-bindgen-cli = prev.wasm-bindgen-cli_0_2_129 or prev.wasm-bindgen-cli;
      };

      # ddcci-driver (out-of-tree DDC/CI module) fails to compile against Linux
      # 7.2: the kernel removed the strncpy declaration from <linux/string.h>
      # (only strscpy remains), so ddcci.c's five strncpy() calls fail as
      # implicit-declaration errors under GCC 15. Migrate them to strscpy()
      # (identical output for these sysfs show() functions, return value
      # unused) and add the explicit <linux/string.h> include. Applies to every
      # linuxPackages* attrset (hosts use both the default and
      # linuxPackages_latest). Done via the postPatch hook (not patchPhase) so
      # nixpkgs' prePatch Makefile substitute still runs; inline sed instead of
      # a patch file keeps the flake source free of new files (flake paths must
      # be tracked by git, and the tree is often dirty).
      ddcci-driver-overlay =
        final: prev:
        let
          patchDdcci =
            pkg:
            pkg.overrideAttrs (old: {
              postPatch = (old.postPatch or "") + ''
                sed -i 's/strncpy(/strscpy(/g' ddcci/ddcci.c
                sed -i '\|#include <linux/slab.h>|a #include <linux/string.h>' ddcci/ddcci.c
              '';
              # ddcci installs its modules with a plain `install`, not kbuild's
              # `modules_install`, so the kernel's signing step (`cmd_sign`,
              # which nixpkgs overrides to kmodigest) never runs and no
              # single-module `$ko.cer` is produced. The kernel-module
              # aggregator now concatenates every external module's `.ko.cer`
              # into `modules.cer` and hard-fails when one is missing
              # ("cat: extra/ddcci.ko.cer: No such file or directory"), which
              # took down the whole linux-X-modules build. Reproduce the
              # Makefile.modinst signing rule by hand.
              postInstall = (old.postInstall or "") + ''
                for ko in $out/lib/modules/*/extra/*.ko; do
                  ${prev.buildPackages.kmodigest}/bin/kmodigest "$ko"
                done
              '';
            });
          patchSet = set: set // { ddcci-driver = patchDdcci set.ddcci-driver; };
        in
        builtins.mapAttrs (
          name: value:
          if builtins.isAttrs value && value ? ddcci-driver then
            # linuxPackages attrsets are extensible; `//` would orphan our
            # override from future extends, so prefer extend when available.
            if value ? extend then
              value.extend (_: super: { ddcci-driver = patchDdcci super.ddcci-driver; })
            else
              patchSet value
          else
            value
        ) prev;

      # broadcom-sta (out-of-tree Broadcom STA wireless module) fails to
      # compile against Linux 7.2: strncpy() calls in osl_strncpy() (and
      # osl_debug_malloc(), under BCMDBG_MEM) plus two more in wl_linux.c hit
      # GCC 15's implicit-function-declaration error, because modern kernels
      # dropped strncpy from <linux/string.h> — and the kernel no longer
      # exports the strncpy symbol either, so merely including <string.h>
      # would compile but fail at modpost. Migrate the calls to strscpy()
      # (sized_strscpy is exported; the original code NUL-terminates the
      # destination itself, so the output is identical). The third
      # strncpy() in wl_linux.c sits under #if __GNUC__ < 8 and is dead
      # code, so it is left alone. Same linuxPackages attrset handling as
      # ddcci-driver above; the sed patterns are no-ops (exit 0) on
      # attrsets whose broadcom_sta predates these lines.
      # NB (2026-10-09, nixpkgs broadcom-sta 6.30.223.271-63 / kernel 7.2.9): the
      # cfg80211 wdev migration below is now upstream in nixpkgs itself
      # (wl-kmod-036_kernel_7.1_adaptation_replace_net_device_struct_with_wireless_dev_struct.patch,
      # and the strncpy work is wl-kmod-038_kernel_7.2_adaptation_remove_strncpy_function.patch,
      # which makes the four seds no-ops). The perl script therefore no longer
      # matches: it dies with "no match for: (?^:\{\n(\tstruct wl_wsec_key key;))"
      # because nixpkgs' patch already inserted the `dev = wdev->netdev` local at
      # the top of that body. Its invocation is commented out below (the script
      # is kept for reference in case an older pin needs it again).
      #
      # On kernel >= 6.13 the cfg80211 key/station ops also changed shape:
      # get_station/add_key/del_key/get_key take struct wireless_dev *wdev
      # instead of struct net_device * (GCC 15 errors on the incompatible
      # pointer init). A perl script (delivered via writeText so the fix
      # stays inline — no new flake files; a bash heredoc would not work
      # because nixfmt re-indents `''` string content, which would break
      # the column-0 heredoc terminator) migrates the active #if-branch
      # prototypes/definitions and adds a `dev = wdev->netdev` local at the
      # top of each body; it dies loudly if any anchor stops matching.
      broadcom-sta-overlay =
        final: prev:
        let
          hybridFix = final.writeText "broadcom-sta-hybrid-fix.pl" ''
            #!/usr/bin/env perl
            # cfg80211 wdev migration for broadcom-sta (kernel >= 6.13):
            # get_station/add_key/del_key/get_key ops now take struct wireless_dev *wdev
            # instead of struct net_device *. Update the active #if branch signatures
            # (prototypes + definitions) and add a local `dev` alias at the top of each
            # body so the untouched bodies keep working.
            use strict;
            use warnings;

            my $file = $ARGV[0] or die "usage: $0 <file>\n";
            open my $fh, '<', $file or die "cannot read $file: $!\n";
            my $src = do { local $/; <$fh> };
            close $fh;

            my $local = "\tstruct net_device *dev = wdev->netdev;\n";
            my @subs = (
              # add_key, active (>= 6.1.0) branch: prototype + definition
              [qr/struct net_device \*dev,(\n\s*int link_id, u8 key_idx, bool pairwise, const u8 \*mac_addr, struct key_params \*params\))/,
               sub { 'struct wireless_dev *wdev,' . $1 }],
              # del_key, active branch: prototype + definition
              [qr/struct net_device \*dev,(\n\s*int link_id, u8 key_idx, bool pairwise, const u8 \*mac_addr\))/,
               sub { 'struct wireless_dev *wdev,' . $1 }],
              # get_key, active branch definition: `void *cookie,` on the 2nd line
              [qr/struct net_device \*dev,(\n\s*int link_id, u8 key_idx, bool pairwise, const u8 \*mac_addr, void \*cookie,)/,
               sub { 'struct wireless_dev *wdev,' . $1 }],
              # get_key, active branch prototype: `void *cookie,` on its own 3rd line
              [qr/(wl_cfg80211_get_key\(struct wiphy \*wiphy, )struct net_device \*dev,(\n\s*int link_id, u8 key_idx, bool pairwise, const u8 \*mac_addr,\n\s*void \*cookie,)/,
               sub { $1 . 'struct wireless_dev *wdev,' . $2 }],
              # get_station, active (>= 3.16.0) definition: `const u8 *mac`
              [qr/struct net_device \*dev,(\n\s*const u8 \*mac, struct station_info \*sinfo\))/,
               sub { 'struct wireless_dev *wdev,' . $1 }],
              # get_station, active prototype (single-line params, `const u8 *mac`)
              [qr/struct net_device \*dev, const u8 \*mac, struct station_info \*sinfo\);/,
               sub { 'struct wireless_dev *wdev, const u8 *mac, struct station_info *sinfo);' }],
              # body-local insertions, anchored on unique text
              [qr/(u8 key_idx, const u8 \*mac_addr, struct key_params \*params\)\n#endif\n)\{\n/,
               sub { $1 . "{\n$local" }],
              [qr/\{\n(\tstruct wl_wsec_key key;)/,
               sub { "{\n$local" . $1 }],
              [qr/\{\n(\tstruct key_params params;)/,
               sub { "{\n$local" . $1 }],
              [qr/(const u8 \*mac, struct station_info \*sinfo\)\n#endif\n)\{\n/,
               sub { $1 . "{\n$local" }],
            );

            for my $s (@subs) {
              my ($re, $fn) = @$s;
              my $count = ($src =~ s/$re/$fn->()/ge);
              die "no match for: $re\n" unless $count;
              print "applied ($count)\n";
            }

            open my $out, '>', $file or die "cannot write $file: $!\n";
            print $out $src;
            close $out;
            print "wrote $file\n";
          '';
          patchBroadcomSta =
            pkg:
            pkg.overrideAttrs (old: {
              postPatch = (old.postPatch or "") + ''
                sed -i 's/return (strncpy(d, s, n));/strscpy(d, s, n); return (d);/' src/shared/linux_osl.c
                sed -i 's/strncpy(p->file, basename, BCM_MEM_FILENAME_LEN);/strscpy(p->file, basename, BCM_MEM_FILENAME_LEN);/' src/shared/linux_osl.c
                sed -i 's/strncpy(dev->name, intf_name, IFNAMSIZ-1);/strscpy(dev->name, intf_name, IFNAMSIZ);/' src/wl/sys/wl_linux.c
                sed -i 's/strncpy(info->version, EPI_VERSION_STR, sizeof(info->version));/strscpy(info->version, EPI_VERSION_STR, sizeof(info->version));/' src/wl/sys/wl_linux.c
                # redundant (and now failing) since nixpkgs ships wl-kmod-036:
                # perl ${hybridFix} src/wl/sys/wl_cfg80211_hybrid.c
              '';
              # nixpkgs (since the kmodigest module-signing work, ~2026-10) gives
              # every module in the tree a single-module certificate: the kernel
              # build concatenates `<mod>.cer` for each line of modules.order
              # into modules.cer (pkgs/os-specific/linux/kernel/build.nix), and
              # the kmod aggregator that merges boot.extraModulePackages into the
              # booted module tree
              # (pkgs/os-specific/linux/kmod/aggregator.nix) then appends the
              # `.cer` of every *extra* module listed in modules.dep. wl.ko has
              # none, because broadcom-sta's installPhase is a bare
              # `cp wl.ko $binDir` instead of `make modules_install` - so no
              # sign rule ever ran on it, and it has never been signed. The
              # aggregator's `xargs cat` then dies with:
              #   cat: kernel/net/wireless/wl.ko.cer: No such file or directory
              #   error: Cannot build '…-linux-<ver>-modules.drv' (exit 123)
              # (that drv *is* the aggregator). It blocks *any* rebuild of
              # machines/macbook-pro-2009, the fleet's only extraModulePackages
              # user. An empty file is exactly the right answer here: `cat >> modules.cer` then contributes no
              # bytes, so the kernel's .system_extra_cert keyring is unchanged
              # and wl.ko loads unsigned and module-tainting the kernel - as it
              # already did on every kernel before this change (MODULE_SIG is on,
              # MODULE_SIG_FORCE is not). Upstream's real fix is to sign it; when
              # nixpkgs ships that it creates the file itself and the `[ -e ]`
              # guard below stops touching it.
              postInstall = (old.postInstall or "") + ''
                find "$out/lib/modules" -name 'wl.ko' | while read -r ko; do
                  [ -e "$ko.cer" ] || : > "$ko.cer"
                done
              '';
            });
        in
        builtins.mapAttrs (
          name: value:
          if builtins.isAttrs value && value ? broadcom_sta then
            if value ? extend then
              value.extend (_: super: { broadcom_sta = patchBroadcomSta super.broadcom_sta; })
            else
              value // { broadcom_sta = patchBroadcomSta value.broadcom_sta; }
          else
            value
        ) prev;

      # smartctl_exporter 0.15.0 (prometheus-community) added the SCSI "verify"
      # gauges (#306) but never registered their descriptors in Describe(), so
      # Go's Prometheus registry rejects every verify sample ("collected metric
      # smartctl_verify_* … with unregistered descriptor") and the collector's
      # error aborts the WHOLE scrape: a host with any SCSI/SAS disk serves zero
      # SMART metrics. Upstream #406/#305/#417, still unfixed at master as of
      # 2026-12-18 — this is why GEN8-NAS's failing SAS drive never showed up in
      # Grafana (docs/gen8-drive.md). The nixpkgs module has no `package` option
      # for this exporter (ExecStart hardcodes `pkgs.prometheus-smartctl-exporter`),
      # so the overlay is the hook. The grep guard makes it self-disabling once
      # upstream ships the fix.
      smartctl-exporter-overlay = final: prev: {
        prometheus-smartctl-exporter = prev.prometheus-smartctl-exporter.overrideAttrs (old: {
          nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ final.patch ];
          postPatch = (old.postPatch or "") + ''
            grep -q 'ch <- metricVerifyTotalUncorrectedErrors' main.go ||
              patch -p1 < ${./common/patches/smartctl_exporter-describe.patch}
          '';
        });
      };

      # Clang supports NSConstantString but not GNUstep's configure probe for
      # GCC's -fconstant-string-class option. Preseed that probe and select the
      # class explicitly so gnustep-base and its Objective-C consumers build.
      gnustep-base-overlay = final: prev: {
        gnustep-base = prev.gnustep-base.overrideAttrs (old: {
          configureFlags = (old.configureFlags or [ ]) ++ [
            "gs_cv_objc_compiler_supports_constant_string_class=yes"
          ];
          NIX_CFLAGS_COMPILE =
            (old.NIX_CFLAGS_COMPILE or "") + " -fno-blocks -fconstant-string-class=NSConstantString";
        });
      };

      # broadcom-sta's package name embeds BOTH its release (…-271-63) and the
      # kernel it builds against (-7.2.9), so a hardcoded
      # permittedInsecurePackages entry goes stale on every nixpkgs/kernel bump
      # (it read 59-6.17.7 / 59-7.2.3 here while the pinned nixpkgs shipped
      # 63-7.2.9, which made the macbook-pro-2009 rebuild refuse to evaluate).
      # Derive it from the pinned nixpkgs instead: `.name` is computed before
      # the insecure-package guard (that only throws once the derivation itself
      # is demanded), so this stays cheap and always matches the pin. Only
      # machines/macbook-pro-2009 installs it (boot.extraModulePackages on
      # linuxPackages_latest).
      broadcomStaName =
        (import nixpkgs {
          inherit system;
        }).linuxPackages_latest.broadcom_sta.name;

      # kanidm 1.10 was marked insecure (EOL) and blocked the grafton-router
      # rebuild on 2026-10-09. The router now runs kanidm_1_12 (1.12.4), so no
      # kanidm entry belongs here. If a future nixpkgs bump EOLs it again,
      # upgrade the domain one minor version at a time
      # (https://kanidm.github.io/kanidm/master/server_updates.html) rather than
      # re-adding a permit.

      # Build a pkgs set from a given nixpkgs input on a given system (shared
      # package config). `mkPkgsFor` is the general form; `mkPkgs` keeps the
      # fleet's default `system` (x86_64-linux) so every existing
      # `mkPkgs nixpkgs` call site is unchanged. The aarch64 host (mkHostFor)
      # builds its own aarch64 set via mkPkgsFor directly.
      mkPkgsFor =
        system': nixpkgs':
        import nixpkgs' {
          system = system';
          config = {
            allowUnfree = true;
            packageOverrides = pkgs: {
              fahclient = pkgs.callPackage ./common/overrides/fahclient.nix { };
            };
            # `broadcomStaName` is derived from the x86_64 linuxPackages set
            # (see above); on aarch64 it is simply a permitted string that
            # matches no package there — harmless.
            permittedInsecurePackages = [ broadcomStaName ];
          };
          # Bleeding-edge zed-editor (source build tracking main) instead of the
          # prebuilt release binary that nixpkgs' zed-editor packages.
          overlays = [
            zed-editor-overlay
            wasm-bindgen-cli-overlay
            ddcci-driver-overlay
            broadcom-sta-overlay
            smartctl-exporter-overlay
            gnustep-base-overlay
          ];
        };

      mkPkgs = nixpkgs: mkPkgsFor system nixpkgs;

      # pkgs used by the legacy machines below.
      pkgs = mkPkgs nixpkgs;

      # Separate package sets used only by hosts that need a specific Kanidm
      # release. Keep colin's 1.11.2 package on its last safe pin.
      kanidmPkgs = mkPkgsFor system inputs.kanidm_nixpkgs;
      kanidmOldPkgs = mkPkgsFor system inputs.kanidm_1_11_nixpkgs;

      # Upstream llama.cpp's flake packages build the FULL test suite by
      # default: .devops/nix/package.nix never sets LLAMA_BUILD_TESTS, so cmake's
      # default (ON) compiles ~850 test targets — and parallel test compilation
      # ICEs GCC on test-jinja.cpp (GGC crash; same failure documented for the
      # rdna-boosts fork in AGENTS.md). The tests are useless for a server
      # deployment anyway, so wrap every package with -DLLAMA_BUILD_TESTS=OFF.
      #
      # And since ~2026-11-20 they default `useWebUi = true`, which builds the
      # new Svelte "Llama Chat" app in .devops/nix/package.nix — whose
      # brand-favicons step fails in the sandbox (copyfile EACCES: it
      # overwrites files inside the read-only flake source, upstream bug
      # present at b12611 AND at 2026-11-23 HEAD). Off = exactly what every
      # llamaCppPkgs build here has always shipped: llama-server's classic UI,
      # embedded in the binary itself (the pre-2026-11 package had no webui
      # reference at all). Flip this back if upstream fixes the derivation —
      # `useWebUi` is a callPackage argument, so it must go through
      # `.override`, not `overrideAttrs`.
      llamaCppPkgs = builtins.mapAttrs (
        name: pkg:
        let
          pkg' =
            if
              builtins.elem name [
                "default"
                "vulkan"
              ]
            then
              pkg.override { useWebUi = false; }
            else if name == "rocm" then
              # EXACT target, not nixpkgs' default list: the R9700 is gfx1201 and
              # ROCm will not run kernels built for other targets (the Inkling
              # lane runs this package — see hosts/zen3-nixos/ai/inkling.nix).
              pkg.override {
                useWebUi = false;
                rocmGpuTargets = "gfx1201";
              }
            else
              pkg;
        in
        pkg'.overrideAttrs (old: {
          # useWebUi=false makes the phases/cmake-flag conditional, but
          # package.nix still carries `webui = stdenvNoCC.mkDerivation ...`
          # as a plain derivation ARGUMENT — which keeps the broken webui
          # drv as a dependency of the .drv even when unused. Nulling the
          # argument drops the dependency; no phase references $webui when
          # the flag is off (verified: BUILD_WEBUI=FALSE + this line, and
          # the toplevel builds).
          webui = null;
          cmakeFlags = old.cmakeFlags ++ [ "-DLLAMA_BUILD_TESTS=OFF" ];
        })
      ) llama-cpp.packages.${system};

      homeManagerPrefs = {
        home-manager.useGlobalPkgs = true;
        home-manager.useUserPackages = true;
        home-manager.sharedModules = [ plasma-manager.homeModules.plasma-manager ];
      };
      commonModules = {
        imports = [
          nixos-utils.nixosModules.rollback
          nixos-utils.nixosModules.containers
        ];
        # Make `nix-shell` use packages from this flake
        nix.registry.nixpkgs.flake = nixpkgs;
      };

      # Build one host on the unified nixos-unstable nixpkgs.
      #
      # `mkHostFor system host` is the general form: it sets the nixosSystem
      # `system` (and a matching `pkgs` set) to `system`, so a single checkout
      # evaluates both x86_64 and aarch64 hosts. `mkHost = mkHostFor system`
      # keeps the fleet's x86_64 default used by the auto-discovery loop; the
      # aarch64 `macbookair-nixos` entry below calls `mkHostFor "aarch64-linux"`
      # directly.
      #
      # `llamaServerPackage` (the PrismML llama.cpp fork's Vulkan build for this
      # system) is supplied so hosts/macbookair-nixos/llama-server.nix can read
      # it from specialArgs. Only that host destructures it, so on the other
      # systems the attribute is never realised.
      mkHostFor =
        system': host:
        nixpkgs.lib.nixosSystem {
          system = system';
          pkgs = mkPkgsFor system' nixpkgs;
          modules = [
            # This fixes nixpkgs (for e.g. "nix shell") to match the system nixpkgs
            { networking.hostName = host; }
            # Point the registry at the host's nixpkgs
            ({ lib, ... }: {
              nix.registry.nixpkgs.flake = lib.mkForce nixpkgs;
            })
            ./common/system.nix
            ./users/cjdell
            home-manager.nixosModules.home-manager
            homeManagerPrefs
            commonModules
          ]
          ++ (import (./hosts + "/${host}") inputs);
          specialArgs = {
            inherit inputs;
            inherit llamaCppPkgs kanidmPkgs kanidmOldPkgs;
            llamaServerPackage = llama-cpp-prism.packages.${system'}.vulkan;
          };
        };

      mkHost = mkHostFor system;

      alvrVendor = pkgs.rustPlatform.fetchCargoVendor {
        name = "alvr-20.14.1";
        src = pkgs.alvr.src;
        hash = "sha256-p3dQ+W4udIRfzkiK7r/0N6n1GRAsmVh+7ez08ttiynQ=";
        patches = [ ./hosts/precision-nixos/alvr-bindgen-0.72.1.patch ];
      };

      # ALVR's Vulkan layer is a Cargo cdylib with a C++ cc build script. Keep
      # the same native inputs as the package, but do not realize the full
      # NixOS configuration when iterating on the layer in a scratch checkout.
      alvrDevShell = (mkPkgs nixpkgs).mkShell {
        name = "alvr-dev";
        packages = with pkgs; [
          cargo
          rustc
          clippy
          rustfmt
          pkg-config
          clang
        ];
        buildInputs = pkgs.alvr.buildInputs;
        nativeBuildInputs = [
          pkgs.rust-cbindgen
          pkgs.pkg-config
          pkgs.rustPlatform.bindgenHook
          pkgs.autoAddDriverRunpath
        ];
        shellHook = ''
          export ALVR_SRC=${pkgs.alvr.src}
          export ALVR_VENDOR_DIR=${alvrVendor}
          export ALVR_PATCH_DIR="$PWD/hosts/precision-nixos"
          echo "ALVR dev shell — Rust, C++, pkg-config, bindgen, and ALVR native inputs."
          echo "  scratch layer build: ./scripts/build-alvr-layer.sh"
        '';
      };
    in
    {
      # Build the Strata engine + serve wrapper on its own:
      #   nix build .#strata
      # (the NixOS module in hosts/zen3-nixos/ai/strata.nix callPackages the
      # same file for the service).
      packages.x86_64-linux.strata =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/strata-package.nix
          { };

      # Build the Looped Qwen3.8-Flash-Next engine (the alesha-pro/Strata fork
      # of our 0.2.23-era tree: same engine 0.1.70 + the --loop-adapter path,
      # HIP/gfx1201) on its own:
      #   nix build .#strata-looped
      # (the NixOS module in hosts/zen3-nixos/ai/strata.nix callPackages the
      # same file for the strata-qwen38-looped lane; the ADAPTER files are NOT
      # built - scripts/fetch-looped-flash-next.sh).
      packages.x86_64-linux.strata-looped =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/strata-looped-package.nix
          { };

      # Build the Inkling-2-Mini shape engine (Strata 0.2.21, strata-inkling
      # + serve) on its own: nix build .#strata-inkling
      # (hosts/zen3-nixos/ai/inkling.nix callPackages the same file; the
      # model/companion files are NOT built - scripts/fetch-inkling-strata.sh).
      packages.x86_64-linux.strata-inkling =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/strata-inkling-package.nix
          { };

      # The DeepSeek-V4.1-Flash engine: the RETIRED `dsv41` feed component
      # (strata-dsv41 0.1.59, HIP/gfx1201) plus the 0.2.13 serve layer that
      # speaks its protocol — prebuilt release tarballs, nothing to compile:
      # nix build .#strata-dsv41
      # (hosts/zen3-nixos/ai/deepseek.nix callPackages the same file; the 248.5
      # GiB of weights and the Maya-format pack are NOT built — see
      # scripts/fetch-deepseek-v41.sh and scripts/pack-deepseek-v41.sh).
      packages.x86_64-linux.strata-dsv41 =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/strata-dsv41-package.nix
          { };

      # Project Maya's maya-ds4 v1.2.17 (HIP/gfx1201) — the active upstream
      # engine the retired strata-dsv41 0.1.59 was ported from.  Builds from
      # source: nix build .#maya-ds4
      # (hosts/zen3-nixos/ai/deepseek.nix uses this as the engine binary while
      # keeping strata-server-dsv41 as the serve layer; the same pack, same
      # --pack interface, 128K context, 1214-ready).
      packages.x86_64-linux.maya-ds4 =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/maya-ds4-package.nix
          { };

      # Build the Qwen4-35B-A3B engine (PR Niko1221/Strata#7774 on the
      # v0.2.25 tree, -DSTRATA_GEOMETRY=q4_lite, HIP/gfx1201, engine 0.1.73)
      # + serve + the qwen4_split_gguf/make_profile --n-layer/mtp_qwen4_rt
      # tools on its own: nix build .#strata-q4
      # (hosts/zen3-nixos/ai/strata.nix callPackages the same file for the
      # strata-qwen4-35b-a3b swap lane; the weights are NOT built —
      # scripts/fetch-strata-qwen4-35b-a3b.sh + its repack sibling).
      packages.x86_64-linux.strata-q4 =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/strata-q4-package.nix
          { };

      # qwen4-vk — the max-speed Qwen4-35B-A3B engine for the R9700
      # (harsha-gouru/qwen4-vk, MIT: pure Vulkan 1.3, NVFP4 MoE + FP8 dense +
      # DFlash2 K=4, 147.4 tok/s measured on gfx1201): nix build .#qwen4-vk
      # (hosts/zen3-nixos/ai/qwen4-vk.nix callPackages the same file for the
      # :8102 lane; the weights are NOT built — scripts/fetch-qwen4-vk.sh +
      # scripts/pack-qwen4-vk.sh). #qwen4-vk-python is the torch/safetensors
      # env the pack scripts run in.
      packages.x86_64-linux.qwen4-vk =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/qwen4-vk-package.nix
          { };
      packages.x86_64-linux.qwen4-vk-python =
        let
          p = mkPkgs nixpkgs;
        in
        p.python3.withPackages (
          ps: with ps; [
            torch
            safetensors
            numpy
            huggingface-hub
            tokenizers
          ]
        );

      # Build the Qwen3.6-35B-A3B own-path engine at 0.2.21 (strata-q36 +
      # serve) on its own: nix build .#strata-q36
      # (hosts/zen3-nixos/ai/strata.nix callPackages the same file for the
      # 256K q36 swap lane; the GGUF is NOT built here — it lives on disk,
      # scripts/fetch-strata-qwen36-35b-a3b.sh).  Same source tree as
      # .#strata-inkling, different cmake target.
      packages.x86_64-linux.strata-q36 =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/strata-q36-package.nix
          { };

      # Build Avalon's llama-server (the Qwen3.8-Flash-Next fork) on its own:
      #   nix build .#avalon
      # (the NixOS module in hosts/zen3-nixos/ai/avalon.nix callPackages the
      # same file for the service; the model files are NOT built here - see
      # scripts/fetch-avalon-model.sh).
      packages.x86_64-linux.avalon =
        (mkPkgs nixpkgs).callPackage ./hosts/zen3-nixos/ai/avalon-package.nix
          { avalonSrc = avalon; };

      # Video cleanup toolkit (footage-clean / footage-probe); see footage/README.md.
      packages.x86_64-linux.footage-kit = (mkPkgs nixpkgs).callPackage ./footage/kit.nix { };

      # Selective GPU stress ladder for flaky-GPU / PCIe-link hunts on any host in
      # the fleet (no CUDA toolkit needed - the kernels are PTX the driver JIT'es):
      #   nix build .#gpu-probe
      #   ./result/bin/gpu-probe ocl_fma --seconds 30
      #   ./result/bin/gpu-probe-arm arm --steps xid79 --link gen3 --power-limit 120
      # See scripts/gpu-probe/README.md.
      packages.x86_64-linux.gpu-probe = (mkPkgs nixpkgs).callPackage ./scripts/gpu-probe/package.nix { };

      # Same ladder, plus the industry-standard stress tools (glmark2, clpeak,
      # memtest_vulkan, stressapptest, memtester, sysbench, y-cruncher, vulkan-tools)
      # on ITS OWN PATH so they are still reachable after the ladder reboots the box
      # it is running steps/traditional.tsv on:
      #   nix build .#gpu-probe-traditional
      #   ./result/bin/gpu-probe-arm arm --steps traditional --power-limit 120
      packages.x86_64-linux.gpu-probe-traditional =
        (mkPkgs nixpkgs).callPackage ./scripts/gpu-probe/package.nix
          { withTraditional = true; };

      # ALVR's layer-only development shell is available as `nix develop .#alvr`.
      # Keep the default shell unchanged for the other hosts in this flake.
      devShells.x86_64-linux.alvr = alvrDevShell;

      # A reusable dev shell for the meter-relay crate, so iterating does NOT
      # pay for a fresh `nix shell nixpkgs#cargo …` (with clippy, a big
      # realization) on every single command. Same toolchain the crate builds
      # with — cargo/rustc/clippy/pkg-config/libudev/stdenv.cc — plus rustfmt
      # and sccache. `mkShell` (not mkShellNoCC): cargo links test binaries, so
      # it needs a C compiler. libudev mirrors package.nix's `buildInputs = [ udev ]`.
      #
      #   nix develop .#meter-relay
      #   cd crates/meter-relay-rs
      #   cargo check --all-targets                     # fast inner loop
      #   cargo test -- the_ac_cap                       # one test, warm target dir
      #   cargo clippy --all-targets -- -D warnings      # once, before commit
      #   cd ../.. && ./scripts/deploy-meter-relay.sh    # batched switch + confirm + verify
      devShells.x86_64-linux.meter-relay = (mkPkgs nixpkgs).mkShell {
        name = "meter-relay-dev";
        packages = with pkgs; [
          cargo
          rustc
          clippy
          rustfmt
          pkg-config
          sccache
        ];
        buildInputs = with pkgs; [ udev ];
        # Cache compilations so a clean rebuild or a second profile reuses them.
        RUSTC_WRAPPER = "sccache";
        shellHook = ''
          echo "meter-relay dev shell — cargo/rustc/clippy/rustfmt + sccache, libudev present."
          echo "  inner loop:   cargo check --all-targets"
          echo "  one test:     cargo test -- the_ac_cap"
          echo "  before commit: cargo clippy --all-targets -- -D warnings"
          echo "  deploy:       ../../scripts/deploy-meter-relay.sh"
        '';
      };

      nixosConfigurations =
        # Find configs in `hosts` folder and use the folder name as the host name
        (
          let
            # `grafton-router` carries its own module set and `macbookair-nixos`
            # is aarch64 — both are hand-defined in the `// { ... }` below, so
            # the x86_64 discovery loop skips them (mkHost pins x86_64-linux).
            hosts = builtins.filter (x: x != null && x != "grafton-router" && x != "macbookair-nixos") (
              nixpkgs.lib.mapAttrsToList (name: value: if (value == "directory") then name else null) (
                builtins.readDir ./hosts
              )
            );
          in
          builtins.listToAttrs (
            map (host: {
              name = host;
              value = mkHost host;
            }) hosts
          )
        )
        #  Legacy configs for old machines (to be converted)
        // {
          # grafton-router is ported verbatim from ~/nixos-config: it runs its
          # own module set (no common/system.nix, users/cjdell, or home-manager)
          # and takes its flake inputs via `import ./hosts/grafton-router inputs`.
          # It now runs on the unified nixos-unstable nixpkgs.
          grafton-router = nixpkgs.lib.nixosSystem {
            inherit system;
            pkgs = mkPkgs nixpkgs;
            modules = [
              {
                networking.hostName = "grafton-router";
                nix.registry.nixpkgs.flake = nixpkgs;
              }
              microvm.nixosModules.host
            ]
            ++ (import ./hosts/grafton-router inputs);
            specialArgs = { inherit inputs kanidmPkgs; };
          };

          # macbookair-nixos — the Apple M1 (Asahi) aarch64 build box
          # (192.168.49.69, MAC 00:0e:c6:8e:b3:ff). Excluded from the x86_64
          # discovery loop above because it needs `system = "aarch64-linux"`;
          # this is the only mkHostFor call that isn't x86_64. It still runs the
          # full unified stack (common/system.nix + users/cjdell + home-manager)
          # plus its Asahi/llama-server modules under hosts/macbookair-nixos.
          # zen3 dispatches aarch64-linux derivations here (hosts/zen3-nixos/
          # default.nix nix.buildMachines → cjdell@192.168.49.69), which is why
          # the host keeps `nix.settings.trusted-users = [ "cjdell" ]`.
          macbookair-nixos = mkHostFor "aarch64-linux" "macbookair-nixos";

          # colin is the ElectroNerds home server (192.168.178.10). UNIFIED
          # 2026-11-26: it is now a plain `hosts/colin` directory built by
          # mkHost like every other host (fleet nixpkgs pin, common/system.nix,
          # users/cjdell + home-manager, nixos-utils modules), with its own
          # module list under hosts/colin/. It disables the fleet build client
          # (`fleetBuildClient.enable = false`) — it is a satellite behind
          # TalkTalk and cannot reach zen3.
          #
          # AFTER EVERY `nixos-rebuild switch` ON THIS HOST: verify it is still
          # reachable, then `sudo nixos-confirm` within 5 minutes or
          # system.autoRollback reverts and reboots it.
          #
          # The 25.11 configuration colin ran until 2026-11-26 has been retired:
          # its store path stays bootable (generation 172 / the systemd-boot
          # menu) but there is no longer a rebuildable output for it, because a
          # 25.11 rebuild would run Immich 2.6.1 against a VectorChord database.
          # Rolling back a live mistake is by generation:
          # `sudo nixos-rebuild switch --rollback` / system-good.

          haswellmatx-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/desktop.nix
              ((import ./common/folding-at-home.nix) "none")
              # ./common/boinc.nix
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/system.nix
              ./common/wine.nix
              ./machines/haswellmatx
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          # Dell Vostro SFF (i3-8100)
          coffeelakedell-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/desktop.nix
              ((import ./common/folding-at-home.nix) "nvidia")
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/sunshine-nvidia.nix
              ./common/system.nix
              ./machines/coffeelakedell
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          # Dell Vostro SFF (i5-7400)
          dell-vostro-kabylake-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/desktop.nix
              ((import ./common/folding-at-home.nix) "nvidia")
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/sunshine-nvidia.nix
              ./common/system.nix
              ./machines/dell-vostro-kabylake
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          lenovo-thinkcentre-core-8400-a-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/desktop.nix
              ((import ./common/folding-at-home.nix) "nvidia")
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/sunshine-nvidia.nix
              ./common/system.nix
              ./machines/lenovo-thinkcentre-core-8400-a
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          lenovo-thinkcentre-core-8400-c-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/desktop.nix
              ((import ./common/folding-at-home.nix) "nvidia")
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/sunshine-nvidia.nix
              ./common/system.nix
              ./machines/lenovo-thinkcentre-core-8400-c
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          hp-elitedesk-ryzen-2400-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/amdgpu.nix
              ./common/desktop.nix
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/system.nix
              ./machines/hp-elitedesk-ryzen-2400
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          lenovo-thinkcentre-core-11400-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              ./common/desktop.nix
              ((import ./common/folding-at-home.nix) "nvidia")
              ./common/nfs.nix
              ./common/nosleep.nix
              ./common/sunshine.nix
              ./common/system.nix
              ./machines/lenovo-thinkcentre-core-11400
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          macbook-pro-2009-nixos = nixpkgs.lib.nixosSystem {
            inherit system pkgs;
            modules = [
              # Lean desktop (Plasma + VLC + the capture toolchain, no browsers
              # / OBS / editors / VM host) - see common/desktop-light.nix for
              # what it drops versus common/desktop.nix and why. The container
              # host module is off here too: nothing on this box runs one.
              ./common/desktop-light.nix
              ./common/nfs.nix
              ./common/system.nix
              ./machines/macbook-pro-2009
              ./users/cjdell
              home-manager.nixosModules.home-manager
              homeManagerPrefs
              commonModules
            ];
          };

          # N40L-NAS = nixpkgs.lib.nixosSystem {
          #   inherit system pkgs;
          #   modules = [
          #     sops-nix.nixosModules.sops
          #     ./common/nosleep.nix
          #     ./common/sops.nix
          #     ./common/system.nix
          #     ./machines/N40L-NAS
          #     ./users/cjdell
          #     home-manager.nixosModules.home-manager
          #     homeManagerPrefs
          #     commonModules
          #   ];
          # };

          arcadebox-101 = nixpkgs.lib.nixosSystem {
            inherit system;
            pkgs = import nixpkgs {
              inherit system;
              config = {
                allowUnfree = true;
                permittedInsecurePackages = [ "freeimage-2021-11-01" ];
              };
              # Same zed-editor overlay as mkPkgs (arcadebox installs desktop.nix).
              overlays = [ zed-editor-overlay ];
            };
            modules = [
              ./common/arcade.nix
              ./common/desktop.nix
              ./common/sunshine.nix
              ./common/nosleep.nix
              ./common/system.nix
              ./users/user.nix
              ./machines/arcadebox-101
            ];
          };
        };
    };
}
