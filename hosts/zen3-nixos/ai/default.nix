{ lib, pkgs, ... }:

# AI services on zen3-nixos, one module per service in this directory.
# Each service file also owns its nginx reverse-proxy config (IP-vhost
# locations + its public *.ai.chrisdell.info subdomain vhost), so the proxy
# for a service lives with that service:
#   llama-swap.nix      - llama.cpp router matrix + llama./llm. subdomains
#                         (DISABLED while ./avalon.nix runs - see the import list)
#   avalon.nix          - Avalon llama-server fork (HIP/gfx1201) on :8080 - the
#                         Qwen3.8-Flash-Next server since 2026-11-04
#   strata.nix          - Strata engine (HIP/gfx1201) + serve + strata. subdomain
#                         (the live engine since 2026-11-04; ./avalon.nix is the
#                         disabled alternative)
#   inkling.nix         - Inkling-2-Mini on stock llama.cpp Vulkan (the arch
#                         Strata cannot run) — a swap-table engine like the
#                         Strata partners: no subdomain of its own, it joins
#                         llm-router on :8080 via ai.swapEngines
#   qwen27b.nix         - Qwen3.8-27B dense on llama.cpp HIP (256K ctx, UD-Q5_K_XL,
#                         --kv-offload for parking ctx in system RAM) — DISABLED
#                         2026-12-25, GGUFs deleted (see the import list)
#   deepseek.nix        - DeepSeek-V4.1-Flash-1017 on Strata's retired strata-dsv41
#                         engine (248.5 GiB on /models-nvme, which it mounts) — the
#                         same kind of swap lane; engine + serve from the v0.2.13
#                         feed assets, packaged by ./strata-dsv41-package.nix
#   qwen4-vk.nix        - the Vulkan Qwen4-35B-A3B lane: harsha-gouru/qwen4-vk,
#                         a from-scratch Vulkan 1.3 engine (./qwen4-vk-package.nix)
#                         on the official FP8 safetensors + DFlash2 K=4 (:8102 +
#                         qwen4-vk. subdomain; also a :8080 swap entry)
#   qwen4-tensorfold.nix- the TensorFold EXL3 + DFlash2 maximum-throughput
#                         Qwen4 lane (:8106, also a :8080 swap entry)
#   qwen4-tensorfold-int8.nix - the same engine on the EXL3-INT8 checkpoint:
#                         ~10-17% faster, text-only (:8107, :8080 swap entry)
#   mistral5-nano.nix   - Mistral 5 Nano (NemoChonk 95B-A7B, 2026-12-17) on stock
#                         llama.cpp HIP — a :8080 swap lane (:8103) until Strata
#                         grows the arch; see the module header for the flake-pin
#                         gate before its first start
#   radiance-nano.nix   - the same model on Radiance (StillDeadcode's AMD-native
#                         engine), the fast Nano lane: :8104 swap entry + the
#                         radiance. subdomain dashboard
#   breadchonk-nano.nix - the same base post-trained (Breadchonk v3.0) on a
#                         down-boosted Radiance pack — default swap lane on :8105
#   sd-server.nix       - Flux-schnell stable-diffusion.cpp server + sd. subdomain
#                         (started by gpu-mode, NOT at boot)
#   gpu-mode.nix        - the `gpu-mode` command: lease the R9700 to llm / sd /
#                         game (see ./gpu-mode.sh)
#   lfm3.nix            - llama.cpp Vulkan LFM3-1.7B on the RX 580 (console
#                         GPU) + lfm3. subdomain — a second card, OUTSIDE the
#                         R9700 lease, so it coexists with ./strata.nix
#   marlin.nix          - Marlin-4B on the RX 580, the boot-time small lane;
#                         LFM3 is manual-only because both cannot fit in 4 GiB
#   llama-log-viewer.nix- log viewer web app + logs. subdomain
#   ollama-bridge.nix   - legacy Ollama-compatible bridge (no proxy)
#   recallium.nix       - Recallium container + recallium./recallium-mcp.
#                         (its LLM calls ride on ./avalon.nix via /recallium-llm)
#   diamcp.nix          - diamcp container + mcp. subdomain
#   alexandria.nix      - Alexandria audiobook container (ROCm on the R9700, port 4200) + alexandria. subdomain
#   gpu-panel.nix       - GPU telemetry/overdrive/PID-fan web panel + gpu. subdomain
#
# The public TLS cert + the wildcard fallback vhost live in ../tls.nix;
# the subdomain vhosts use `useACMEHost = "ai.chrisdell.info"` to serve that
# same cert.

{
  imports = [
    # ./alexandria.nix
    # ./diamcp.nix
    ./gpu-panel.nix
    ./gpu-mode.nix
    ./lfm3.nix # re-enabled with the restored /home (Models/LFM3-1.7B exists)
    ./marlin.nix # Marlin-4B replaces LFM3 as the RX 580 boot-time lane
    # Re-enabled 2026-11-04 while Avalon was live (it passes
    # --log-prompts-dir). Under Strata nothing new is written to llama-logs/,
    # so the viewer keeps serving the historical index; harmless either way.
    ./llama-log-viewer.nix
    # llama-swap is DISABLED while the single-model Qwen3.8-Flash-Next server
    # runs: both want the R9700's VRAM and tens of GB of RAM, and that server
    # exists to run a model llama.cpp (stock) cannot fit. Re-enable this import
    # only by also disabling ./strata.nix below.
    # ./llama-swap.nix
    # Strata (./strata.nix) is the model server again since 2026-11-04: it was
    # superseded by ./avalon.nix that morning and rolled back the same day.
    # ai.strataModel is still "ud-iq4-xs" (below), so no pack flip-back was
    # needed. To flip engines: swap the two imports below - and revert
    # ./gpu-mode.sh + ./sd-server.nix to the matching era's version from git
    # history: the lease is engine-specific (Strata: /v1/status + POST
    # /v1/unload; Avalon: /health + /slots + unit-state eviction). Never
    # import both - they double-bind :8080.
    ./strata.nix
    # ./avalon.nix
    # The Inkling-2-Mini llama.cpp lane: joins the llm-router table and the
    # gpu-mode lease list via ai.swapEngines / ai.strataEngineUnits below.
    ./inkling.nix
    # The Qwen3.8-27B dense lane: DISABLED 2026-12-25 — zero starts in 90 days
    # of journal, the oldest model on the box (Aug 2026), superseded by every
    # newer lane, and its 20.3 GiB of GGUFs were deleted to free disk for the
    # breadchonk-nano trial pack. Re-enabling means re-fetching
    # unsloth/Qwen3.8-27B-GGUF (UD-Q5_K_XL) + the MTP sidecar by hand first;
    # the module file stays in the tree.
    # ./qwen27b.nix
    # The DeepSeek-V4.1-Flash-1017 lane: Strata's RETIRED strata-dsv41 engine
    # (prebuilt 0.2.13 feed assets, ./strata-dsv41-package.nix) reading a
    # Project Maya-format pack of 248.5 GiB on /models-nvme, which this module
    # also mounts. Same swap-table + gpu-mode lease membership.
    ./deepseek.nix
    # The qwen4-vk lane: harsha-gouru's from-scratch Vulkan engine
    # (./qwen4-vk-package.nix) on the official FP8 safetensors — the fastest
    # Qwen4-35B-A3B run on this card (147.4 tok/s, DFlash2 K=4). Not a
    # :8080 swap entry (no /v1/status); its own :8102 + vhost, and it joins
    # the gpu-mode lease stop list via ai.strataEngineUnits (mkAfter).
    ./qwen4-vk.nix
    # TensorFold's EXL3 + DFlash2 lane: the maximum-throughput Qwen4 option,
    # joined to :8080 on :8106 without changing any existing model.
    ./qwen4-tensorfold.nix
    # The INT8 lane: same engine, the faster EXL3-INT8 checkpoint, text-only
    # (its shards carry the vision tower as f16, the loader requires bf16);
    # joined to :8080 on :8107, image inputs stay on the 4.36 lane.
    ./qwen4-tensorfold-int8.nix
    # The Mistral 5 Nano (NemoChonk) lane: stock llama.cpp HIP (the arch
    # landed on mainline 2026-12-17; Strata has no mistral5 family), a
    # :8080 swap entry on :8103 via ai.swapEngines. ConditionPathExists
    # keeps it inert until scripts/fetch-mistral5-nano.sh has run — and
    # the locked llama-cpp pin predates the arch, so a flake update is
    # the gate on first start (see the module header).
    ./mistral5-nano.nix
    # The Radiance Nano lane: StillDeadcode's AMD-native engine (AQL kernel
    # dispatch, IQ*R trellis quant, native FP8 KV, DFlash2 drafting) on the
    # maintainer's single-card TP1 pack — 141 tok/s decode / 7,088 tok/s
    # prefill measured here against the llama.cpp lane's 17.6 / 1,050 on the
    # same prompts. :8080 swap entry on :8104, dashboard on radiance.
    # subdomain. ConditionPathExists keeps it inert until
    # scripts/fetch-radiance-nano.sh has run.
    ./radiance-nano.nix
    # The Breadchonk-Nano default lane: the same NemoChonk base post-trained
    # (JEPA step-PRM + derailment DPO), on a third-party down-boosted Radiance
    # pack. :8105 swap entry; ConditionPathExists keeps it inert until
    # scripts/fetch-breadchonk-nano.sh has run. Default swap engine since 2026-12-26.
    ./breadchonk-nano.nix
    # ./ollama-bridge.nix
    ./recallium.nix
    # SD shares the card with Strata via the gpu-mode lease (./gpu-mode.nix):
    # the service exists, starts only when asked (no wantedBy), and Strata's
    # before_load hook stops it if an LLM reload ever lands on the lease.
    # (Replaces ./sd-gate.nix, retired 2026-11-06 with the move to Flux.)
    ./sd-server.nix
  ];

  options.ai = {
    # Which llama-swap router serves litellm's LLM calls. It also picks the
    # backend behind llm.ai.chrisdell.info (public OpenAI-compatible endpoint,
    # see llama-swap.nix).
    #
    # ⚠️ Recallium no longer follows this: llama-swap is disabled while Strata
    # runs, and Recallium's /recallium-llm proxy now goes straight to Strata on
    # 127.0.0.1:8080 (see ./recallium.nix). This option is only read by
    # ./llama-swap.nix, so it is dead config until that import comes back.
    #
    # "r9700" is the only router that exists since 2026-09-26 (the vega and
    # rx580 routers were removed - too slow / too little VRAM); the option is
    # kept so the routing is explicit and a second GPU could be added back
    # without editing every consumer.
    recalliumGpu = lib.mkOption {
      type = lib.types.str;
      default = "r9700";
      description = "llama-swap router (r9700) serving litellm's LLM calls (unused while llama-swap is disabled)";
    };

    # Which model Strata serves (see ./strata.nix, which carries the GGUF/pack
    # paths and the per-model engine args for each). Every Flash-Next pack is
    # prepared by hand under /models/Strata/pack, and the unit's
    # ConditionPathExists refuses to start one that has not been built, so
    # switching is one line + a rebuild - never a surprise at boot.
    #   "iq3s"       GSQ-RCO IQ3_S, 78 GB, all experts in RAM (live since
    #                2026-10-06; docs/strata.md)
    #   "ud-iq4-xs"  Unsloth UD-IQ4_XS, 93.7 GB, ~4-bit dynamic: +8.6 GiB of
    #                experts and a smaller GPU expert cache, so slower at long
    #                context (docs/strata.md "UD-IQ4_XS")
    #   "ud-iq4-xs-v31"
    #                Unsloth's "Dynamic v3.1" re-cut of that same quant (2026-11-04):
    #                four shards instead of three, 345 of 1224 tensors re-typed and
    #                33 expert layers moved to Q5_0.  Needs the engine 0.1.57 that
    #                ships with Strata 0.2.11.
    #   "qwen36-ud-q4-k-xl"
    #                Qwen3.6-35B-A3B (the second FAMILY, not a Flash-Next pack):
    #                35B MoE / 3B active / 256 experts, Unsloth's 22.85 GB MTP
    #                GGUF read in place by the engine's own q36 path (no pack,
    #                no expert profile, MTP drafts from the file), 128K context
    #                chosen so every expert holds in the R9700's VRAM; ~180
    #                tok/s decode measured there by upstream vs 60-78 for
    #                Flash-Next, at a third of the context and a quarter of the
    #                model.  Needs scripts/fetch-strata-qwen36-35b-a3b.sh +
    #                scripts/repack-strata-qwen36-35b-a3b.sh (tokenizer only)
    #                and the 0.2.15 engine. The config's model_name
    #                ("qwen3.6-35b-a3b-ud-q4_k_xl") carries the arch string
    #                serve parses, hence the exact spelling.
    #   "coder-iq1m" ISTA-DASLab's Qwen3.8-Flash-Next CODER (GSQ-RCO-Coder,
    #                IQ1_M) — a third Flash-Next pack, not a new family: 256
    #                of the 512 experts per layer kept (the code/tools/vision
    #                ones), stored at IQ3_S's 3.5 bpw ("the IQ1_M in the name
    #                is the file's average, not a tensor type"). 58.4 GB on
    #                disk, arena 23.4 GB, so every expert is RAM-resident
    #                without a budget flag; its own expert-profile-coder.bin;
    #                MTP drafts it (upstream: no DFlash2 acceptance numbers
    #                for Coder). "needs ~32 GB of RAM, faster; weaker outside
    #                coding" (setup.py). Needs scripts/fetch-strata-coder-iq1m.sh
    #                + scripts/repack-strata-coder-iq1m.sh.
    # Enum = every key of ./strata.nix's `models` map, not just the ones this
    # box has ever boot-loaded: a selectable lane that is not in the enum can
    # never be made the primary, and Nix fails the evaluation with a message
    # that does not name the models map.
    strataModel = lib.mkOption {
      type = lib.types.enum [
        "iq3s"
        "ud-iq4-xs"
        "ud-iq4-xs-v31"
        "coder-iq1m"
        "qwen36-ud-q4-k-xl"
        "qwen36-256k-fp8"
        "qwen36-256k-fp4"
        "qwen36-128k-fp8"
        "qwen38-looped"
        "qwen4-35b-a3b"
      ];
      default = "iq3s";
      description = "the model Strata serves as the PRIMARY (boot/wake) engine: an iq3s / ud-iq4-xs[-v31] / coder-iq1m Flash-Next pack, a qwen36 lane, qwen38-looped (the looped-adapter Flash-Next) or qwen4-35b-a3b";
    };

    # The idle-card default for `gpu-mode llm` and the virtual model
    # `r9700-current`. Null keeps the Strata primary; a value must name an
    # entry in ai.swapEngines, which lets a non-Strata engine be the default.
    defaultSwapEngine = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "id of the default non-Strata swap engine; null = ai.strataModel";
    };

    # Every Strata engine unit, primary first, set by ./strata.nix from the
    # same list that generates the units. Read by ./gpu-mode.nix, which bakes
    # it into the `gpu-mode` command so a lease switch stops EVERY model
    # behind the swap shim (./gpu-mode.sh: GPU_MODE_LLM_UNITS), not just the
    # boot one. A third model joining the swap table therefore needs no
    # gpu-mode edit.
    strataEngineUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "strata"
        "strata-coder-iq1m"
        "strata-qwen36-ud-q4-k-xl"
      ];
      description = "systemd unit names of the Strata engine units (primary first) that share the R9700 llm lease";
    };

    # Swap-table engines that ./strata.nix does not build — an engine in a
    # different runtime entirely (./inkling.nix: stock llama.cpp, because
    # Inkling-2-Mini's inkling2_loop arch matches no Strata family). The
    # shim (./llm-router.py) routes to them by `model` exactly like the
    # Strata partners. Non-`always` entries also join ai.strataEngineUnits so
    # the gpu-mode lease stops them; `always = true` entries are independent
    # second-card lanes and are excluded from that stop list. Their units have
    # no wantedBy unless they are deliberately always-on (marlin.nix).
    swapEngines = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule (
          { ... }:
          {
            options = {
              id = lib.mkOption {
                type = lib.types.str;
                description = "the exact `model` name clients put in a request; must equal the engine's own /v1/models id";
              };
              unit = lib.mkOption {
                type = lib.types.str;
                description = "systemd unit llm-router starts/stops for this engine";
              };
              port = lib.mkOption {
                type = lib.types.port;
                description = "loopback port the engine serves on (must not collide with the strata engine ports)";
              };
              vramMinMiB = lib.mkOption {
                type = lib.types.int;
                default = 20000;
                description = "free-VRAM floor the shim waits for (via amd-smi) before starting this engine";
              };
              kind = lib.mkOption {
                type = lib.types.enum [
                  "strata"
                  "llama"
                  "vk"
                  "tensorfold"
                  "radiance"
                ];
                default = "strata";
                description = "readiness/drain dialect: strata = /v1/status loaded+activity.in_flight; llama = llama-server /slots (served only once the model is loaded; --slots); vk = qwen4-vk's server.py, whose /health answers only after the engine subprocess printed READY and which reports no in-flight count at all (the shim then counts its own proxied streams); tensorfold = TensorFold's /v1/models readiness endpoint, which answers only after the model is resident (the shim counts its own proxied streams for draining); radiance = Radiance's /stats, which only opens after the model is resident and reports in_flight directly";
              };
              # Some engines advertise nothing but an id on /v1/models (qwen4-vk's
              # server.py: {"id": model_name, "object": "model"}). The shim then
              # synthesises the context window from the unit's --max-ctx, which is
              # exactly what opencode's auto-context plugin reads to size a model.
              maxCtx = lib.mkOption {
                type = lib.types.int;
                default = 0;
                description = "context window the shim advertises in meta.n_ctx for an engine that reports none (0 = do not advertise)";
              };
              always = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "always-on engine on another GPU: route directly, never include it in R9700 live-model swaps or lease stops";
              };
            };
          }
        )
      );
      default = [ ];
      description = "non-Strata engines in the llm-router routing table";
    };
  };

  config = {
    # The quant this box serves. Both packs are built by hand under
    # /models/Strata/pack and the unit's ConditionPathExists refuses to
    # start one that is not there, so moving between them is this one line + a
    # rebuild.  ud-iq4-xs since 2026-10-09 (docs/strata.md "UD-IQ4_XS"), and
    # its "Dynamic v3.1" re-cut since 2026-11-05 - packed same day, 35 layers
    # with gate/up/down split across shards (native_experts v4, engine 0.1.57).
    # The old three-shard GGUFs and pack/ud-iq4-xs were deleted once v31 was
    # verified live, so "ud-iq4-xs" below is a schema entry only - switching
    # back to it means re-running scripts/fetch-strata-udiq4xs.sh + repack.
    #
    # Strata's own primary/fallback lane. It remains selectable by name on
    # :8080, but the idle-card default is separately selected by
    # ai.defaultSwapEngine below (Breadchonk since 2026-12-26). The looped lane
    # stays here as the Strata primary because its recurrent-depth adapter is
    # useful for long-think agentic work (docs/looped-flash-next.md).
    ai.strataModel = "qwen38-looped";

    # Breadchonk is the idle-card default: `gpu-mode llm`, a cold
    # `r9700-current` request, and OpenCode's default all select it. The
    # looped Flash-Next lane remains the Strata primary/fallback.
    ai.defaultSwapEngine = "breadchonk-nano";

    environment.systemPackages = with pkgs; [
      rocmPackages.rocminfo
      rocmPackages.amdsmi
      # Vulkan build of stable-diffusion-cpp for the R9700 (nixpkgs default is
      # CPU-only). Same derivation ./sd-server.nix runs as a service.
      (stable-diffusion-cpp.override { vulkanSupport = true; })
    ];

    # I think stable-diffusion-webui needs this
    systemd.tmpfiles.rules = [
      "L+    /opt/rocm   -    -    -    -    ${pkgs.rocmPackages.clr}"
      # Recallium container data dirs (container runs as uid 1000)
      "d /var/lib/recallium/data 0700 1000 1000 - -"
      "d /var/lib/recallium/wal 0700 1000 1000 - -"
      "d /var/lib/recallium/documents 0700 1000 1000 - -"
      "d /var/lib/recallium/secrets 0700 1000 1000 - -"
    ];

    # Stop crashes for large context sizes
    boot.kernelParams = [ "amdgpu.lockup_timeout=10000" ];
  };
}
