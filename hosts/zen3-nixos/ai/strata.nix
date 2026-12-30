{
  config,
  lib,
  pkgs,
  ...
}:

# Strata on the R9700 (HIP/gfx1201): the Qwen3.8-Flash-Next experiment that
# replaces llama-swap. The llama-swap import in ./default.nix is commented
# out while this runs - both want the R9700's VRAM and tens of GB of RAM, and
# the whole point of Strata is to run a model llama.cpp could not fit.
#
# The engine + serve layer are packaged by ./strata-package.nix. Model data
# stays OUT of the store and is prepared ONCE by hand before this unit will
# start. We run the *highest* GSQ-RCO quant, IQ3_S (3.50 bpw non-uniform),
# up from IQ3_XXS (3.00 bpw) as of 2026-10-06. Only shard 1 differs between
# the two: shard 2 is the single per_layer_token_embd (PLE) table and is
# byte-identical across every GSQ-RCO quant (LFS sha256 316b46f3…), so it is
# hardlinked beside the IQ3_S shard below and read from disk either way.
# The PLE table is 26.82 GiB; shard 1 grows 43.81 -> 51.05 GiB, i.e. ~+7 GiB
# of routed-expert bytes that live in RAM (experts ~40 -> ~47 GiB). Unsloth's
# UD-* files are a different (packable, but larger) family - see docs/strata.md:
#
#   1. the two GGUF shards are in ggufDir, from
#      https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF
#      (shard 1 = experts/dense, shard 2 = the per_layer_token_embd table).
#      Because the pack tools need numpy + the pinned llama.cpp gguf-py, run
#      them with the engine's own python and STRATA_GGUF_PY:
#
#   PY=$(grep -o '/nix/store/[^ ]*-python3[^ ]*/bin/python3' ${strata}/bin/strata-server)
#   export STRATA_GGUF_PY=<llama.cpp-src>/gguf-py   # the pinned rev
#   cd ${strata}/share/strata/tools
#   # 2. the pack (index + dense tensors + tokenizer, ~1.5 GB):
#   $PY iq_pack.py --gguf ${nativeGguf} --out ${packDir}
#   # 3. the MTP draft runtime (~6 GB; the GSQ-RCO GGUF ships NO MTP head,
#   #    so the 31 mtp.* tensors always come from the BF16 checkpoint):
#   $PY mtp_fetch.py fetch --out ${modelDir}/mtp
#   $PY mtp_pack.py --src ${modelDir}/mtp --experts q2_0 \
#     --out ${modelDir}/mtp/mtp-q2_0.gguf
#   $PY mtp_rt.py --gguf ${modelDir}/mtp/mtp-q2_0.gguf --out ${mtpDir}
#   cp ${strata}/share/strata/data/draft_vocab.bin ${mtpDir}/   # cjk subset
#
# nginx: owns the "/" location on the IP vhost (llama-swap's old root) and a
# public strata.ai.chrisdell.info vhost.
#
# Two families, one switch. `config.ai.strataModel` (default "iq3s", defined in
# ./default.nix) picks the GGUF/pack pair and the per-model engine args;
# everything else (the R9700 lease, KV policy, nginx, the config JSON shape) is
# shared. Family one is the Qwen3.8-Flash-Next pack pipeline (MTP runtime,
# expert profile, PLE shard):
#
#   scripts/fetch-strata-udiq4xs.sh       # 3 shards, size + sha256 verified
#   scripts/repack-strata-udiq4xs.sh      # iq_pack.py --compat-bf16 (REQUIRED here)
#   scripts/fetch-strata-udiq4xs-v31.sh   # "Dynamic v3.1" re-cut: 4 shards
#   scripts/repack-strata-udiq4xs-v31.sh  # same recipe, pack/ud-iq4-xs-v31
#   scripts/fetch-strata-coder-iq1m.sh    # the Coder (ISTA expert-pruned variant)
#   scripts/repack-strata-coder-iq1m.sh   # plain iq_pack, NO --compat-bf16
#
# Its experts are 59.5 GB (55.4 GiB) against IQ3_S's 51.05 GB, so it needs
# --resident-budget-gib (see models.ud-iq4-xs below) and it costs GPU expert
# cache: the same 24.87 GiB holds ~11,000 of its experts instead of 13,104, so
# long-context decode drops (measured reasoning for docs/strata.md: ~33-37 tok/s
# at 255K vs 41). 262144 ctx itself is unaffected - the int8 KV is 13.7 KB/token
# and quant-independent. Switch only when that trade is wanted; the unit will not
# start a pack that has not been prepared (ConditionPathExists).
#
# Inside family one, models.coder-iq1m is the third Flash-Next pack this box
# can serve: same qwen4exp engine line, but half the experts (ISTA's Coder),
# its own expert profile, no --resident-budget-gib and no DFlash2 — the entry
# says why.
#
# Family two is Qwen3.6-35B-A3B (models.qwen36-ud-q4-k-xl below): an
# own-path engine (src/qwen35 in the tree, ggml arch qwen35moe) that reads ONE
# GGUF in place - no pack, no expert profile, no PLE, and drafting from the
# file's own MTP block (--mtp N is a draft COUNT on that path, not a folder).
# Fetch/pack it with scripts/fetch-strata-qwen36-35b-a3b.sh +
# scripts/repack-strata-qwen36-35b-a3b.sh (tokenizer only); the entry says why.

let
  strata = pkgs.callPackage ./strata-package.nix { };
  # Strata 0.2.21 / engine 0.1.67, built for ONE target: `strata-q36`, the
  # Qwen3.6-35B-A3B own-path engine.  It exists because that engine grew
  # `--kv fp32|fp16|fp8|fp4` (0.1.6x), and the 262,144-token question is
  # entirely a KV-width question - see ./strata-q36-package.nix's header and
  # the qwen36-256k entries in the models map below.  The Qwen3.8-Flash-Next
  # lanes keep `strata` (0.2.13.1 + engine 0.1.59.1) untouched.
  strataQ36 = pkgs.callPackage ./strata-q36-package.nix { };
  # The looped-adapter build of the SAME 0.1.70 qwen engine (alesha-pro/Strata
  # feat/looped-qwen4exp, forked from upstream main in our v0.2.23 era): the
  # only engine that executes a Looped Qwen3.8-Flash-Next adapter, and its
  # serve layer is the mandatory pair — the --loop-* passthrough whitelist is
  # in its strata_control/user_args.py, upstream's has no such line.
  # See ./strata-looped-package.nix's header.
  strataLooped = pkgs.callPackage ./strata-looped-package.nix { };
  # PR Niko1221/Strata#7774 (saatvik-viniak:qwen4-35b-a3b on the v0.2.25 tree,
  # engine 0.1.73) built `-DSTRATA_GEOMETRY=q4_lite`: the Qwen4-35B-A3B engine.
  # A separate binary because the geometry is a build-time shape (40-layer
  # trunk, hidden 2048, 16:2 QSA heads) — see ./strata-q4-package.nix's header
  # for why no existing lane could host it, and the models.qwen4-35b-a3b
  # entry below for the run line it enables.
  strataQ4 = pkgs.callPackage ./strata-q4-package.nix { };
  # The ROCm 10.0.0 runtime the engine loads instead of nixpkgs' 7.2.3; see
  # ./rocm10-runtime.nix for why it is not nixpkgs and how it is fetched.
  rocm10 = pkgs.callPackage ./rocm10-runtime.nix { };
  # The model-selecting shim on :8080, ported from ./llm-router.py to Rust
  # (crates/llm-router/; the Python file stays in the repo as the legacy
  # reference). Same unit contract, env vars, swap logic and metric names.
  llmRouter = pkgs.callPackage ../../../crates/llm-router/nix/package.nix { };

  # Model layout. The GGUFs stay where they were downloaded (~/Models); only
  # the hand-prepared pack and MTP runtime live under modelDir.
  modelDir = "/models/Strata";
  mtpDir = "${modelDir}/mtp/rt";

  # The Looped Qwen3.8-Flash-Next adapter (./strata-looped-package.nix lane),
  # fetched by scripts/fetch-looped-flash-next.sh with pinned commits and
  # sha256s onto the second NVMe (/models-nvme, declared by ./deepseek.nix —
  # and /home is 99 % full anyway, next to the other big weights it belongs).
  # Live is the sliderforthewin MERGED ckpt (measured faster than the original
  # on the Strix Halo box, 51.3 vs 48.2 tok/s); alesha-pro's original sits
  # beside it at ../alesha-pro/ for adapter A/B.
  loopedAdapterDir = "/models-nvme/looped-flash-next";
  loopedAdapter = "${loopedAdapterDir}/sliderforthewin";

  # ---- the 0.2.21 / engine 0.1.67 lanes, parameterised ---------------------
  # Every lane that runs the 0.2.21 build is declared here, so the engine/serve
  # pairing lives in one place.  Two shapes share it:
  #   * the 262,144 pair (`qwen36-256k-fp8` / `-fp4`), text-only, --kv narrowed;
  #   * `qwen36-128k-v221`, the SAME 131072 run line and the same picture
  #     reader as the deployed `qwen36-ud-q4-k-xl`, only the engine moves.
  #     That one is a measurement arm, not a feature: 0.2.17 fixed K-quant
  #     ssm_alpha/ssm_beta and Q4_K down-expert loading (#3925, #5595) and this
  #     family's GGUF is a K-quant, so "was the pinned engine the reason for
  #     the 41-57 tok/s recorded on 2026-11-23?" is a question only this pair
  #     can answer.  It costs nothing until started (no wantedBy).
  qwen36_v221 =
    {
      width,
      port,
      # `maxContext`, not `context`: this is a `rec`, so an attribute of the
      # same name could only refer to itself.
      maxContext ? 262144,
      # Vision is `null` (pictures off) for the 256K arms: serve's reader is a
      # second resident process (upstream measured 1,325 MiB for this model's
      # mmproj-F16) and at 262,144 every GiB of 31.86 belongs to the experts.
      # ./strata-q36-package.nix therefore builds no strata-vision either; the
      # 128K A/B arm sets this to the GGUF's mmproj instead, because the lane
      # it is being compared against runs with pictures.
      mmprojFile ? null,
      suffix ? "${width}",
      # Drafts per step. Swept 0 / 2 / 3 on 2026-11-26 and 2 won outright
      # (110.2 / 178.7 / 177.6 cold, 40.5 / 49.0 / 49.1 at 122K fill), so this
      # is now documentation rather than a knob: 2 is setup.py's pin and no
      # entry overrides it.
      mtpDepth ? 2,
      # The shim's gate, not the engine's.  null = no explicit floor (the
      # ownPath default in vramMinFor); the 256K arms must be stricter or the
      # swap silently gets a hybrid CPU-expert pool.
      minVram ? null,
    }:
    rec {
      selectable = true;
      ownPath = true;
      arch = "qwen35moe";
      # Loopback-only engine slot, named rather than auto-numbered: the number
      # is what the shim routes to, and pinning it here means a lane added
      # later cannot renumber this one. (8091 primary, 8092 coder,
      # 8093 q36-128K-fp32, 8094 inkling, 8095 qwen27b, 8096/8097 the 256K
      # pair, 8099 q36-128K-fp8, 8100 qwen38-looped.)
      inherit port;
      # The 0.2.21 build, engine 0.1.67: the only one of the three with --kv.
      package = strataQ36;
      engineBin = "strata-q36";
      ggufDir = "/models/Qwen3.6-35B-A3B-MTP-GGUF";
      # The tokenizer pack is size-agnostic (scripts/repack-strata-qwen36-35b-a3b.sh
      # extracts it; only the repack script ever reads the GGUF), so these lanes
      # reuse the 128K entry's pack rather than making another copy.
      packDir = "${modelDir}/pack/qwen36-ud-q4-k-xl";
      nativeGguf = "${ggufDir}/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf";
      pleGguf = null;
      mmproj = mmprojFile;
      # `vision` is a boolean switch here, not the section itself: the section
      # is built once from the entry's mmproj (see `vision =` below), and
      # serve starts the reader only for a dict. true = "the normal picture
      # path", null = text-only, which is exactly what an entry without
      # pictures has to say.
      vision = if mmprojFile == null then null else true;
      # NOT just "-ud-q4_k_xl": own_path_fit.from_model_name() matches the
      # whole suffix against HYBRID_MIN_GIB, and that table's arithmetic is
      # fp32-only (47,104 B/token) — a name it parses would let serve's
      # pre-start gate quote fp32 numbers at a run that does not use them. With
      # the width/size tag IN the suffix the parse returns None and the gate is
      # deliberately silent (the same posture the Q3/IQ3 sizes get, per
      # docs/qwen36-256k-vram.md), so the run line is the only sizing
      # authority. It also keeps the swap table's `id` unique, which the plain
      # qwen3.6-35b-a3b-ud-q4_k_xl name already occupies.
      modelName = "qwen3.6-35b-a3b-ud-q4_k_xl-${suffix}";
      context = maxContext;
      args = [
        "--native"
        nativeGguf
        "--max-context"
        (toString context)
        "--prefill"
        "auto"
        # 2 drafts per step - setup.py's pin, "measured best on the R9700".
        # The MTP block is 1 of the 11 KV-bearing layers, so it costs
        # 4,096 B/token at fp32 and ~1 KB/token narrowed: keep it.
        # `mtpDepth` is parameterised only so the depth sweep (0/2/3) is a
        # config entry rather than a hand-run engine; 2 is setup.py's pin.
        "--mtp"
        (toString mtpDepth)
        # THE reason this lane exists. fp8 = symmetric int8, one float scale per
        # (KV head, cell); fp4 = q4_0 blocks after a 256-point Hadamard
        # rotation (the rotation is not optional upstream either - without it a
        # K-channel outlier flattens the other 31 of 256 dims: KL 5.19 nats vs
        # 0.0115). Upstream's logits-level KL/step against fp32: fp16 0.0044,
        # fp8 0.0064, fp4 0.0115, top-1 token identical 8/8 steps.
        "--kv"
        width
      ];
      # The engine reads the GGUF itself; the hand-prepared parts are the
      # tokenizer pack and the file, plus the picture reader's mmproj when this
      # arm has one (serve opens it, so the unit must not start without it).
      preconditions = [
        nativeGguf
      ]
      ++ lib.optional (mmprojFile != null) mmprojFile
      ++ [ "${packDir}/tokenizer/vocab.json" ];
      # The shim's gate, not the engine's: ~26.2 GiB (fp4) to ~27.4 GiB (fp8)
      # of the 31.86 GiB card has to be genuinely free or the engine goes
      # hybrid, which is a 2x decode loss said nowhere. See vramMinFor.
      # Omitted when null so vramMinFor's ownPath default applies.
    }
    // lib.optionalAttrs (minVram != null) { vramMinMiB = minVram; };

  # One entry per prepared pack; config.ai.strataModel (./default.nix) picks one.
  #   pleGguf    the shard holding the 26.82 GiB per_layer_token_embd table,
  #              passed as --ple-gguf; null = let the engine find it itself
  #              (generate.cpp:2209-2212 scans --native's shard set), which is
  #              what setup.py:5351 does for anything with more than 2 shards.
  #   extraArgs  per-model engine args on top of the shared set below.
  models = {
    # GSQ-RCO IQ3_S (3.50 bpw), two shards: shard 1 experts/dense, shard 2 the
    # PLE table (byte-identical across every GSQ-RCO quant, hardlinked).
    iq3s = {
      ggufDir = "/models/Qwen3.8-Flash-Next-GSQ-RCO-GGUF";
      packDir = "${modelDir}/pack/iq3s";
      nativeGguf = "/models/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S-00001-of-00002.gguf";
      pleGguf = "/models/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S-00002-of-00002.gguf";
      modelName = "qwen3.8-flash-next-iq3s";
      extraArgs = [ ];
    };

    # Unsloth UD-IQ4_XS (~4-bit Unsloth Dynamic), three shards. Each shard is
    # its own GGUF container: shard 1 is metadata only (0 tensors), shard 2
    # carries 373 tensors incl. the PLE table (IQ4_XS, same 26.82 GiB as GSQ's
    # shard 2), shard 3 the rest. --native is shard 1, like setup.py's shards[0].
    #
    # --resident-budget-gib 55 = setup.py's own recommendation for this box
    # (resident_budget_gib, setup.py:1515-1521: RAM 94 GiB - UNSLOTH_RAM_LEFT_GB
    # 24 - ceil(KV streamed to RAM ~3), capped at int(arena_gb 59.5 / 1.0737) =
    # 55): every expert in RAM, no SSD expert tier. That is +8.6 GiB over the
    # IQ3_S engine's 46.84 GiB of resident experts, leaving ~24 GiB free.
    # Without the flag the engine would try to hold all 55.4 GiB in its own
    # arena and the box OOMs; the flag is what makes the pack runnable here.
    ud-iq4-xs = {
      ggufDir = "/models/Qwen3.8-Flash-Next-UD-IQ4_XS-GGUF";
      packDir = "${modelDir}/pack/ud-iq4-xs";
      nativeGguf = "/models/Qwen3.8-Flash-Next-UD-IQ4_XS-GGUF/Qwen3.8-Flash-Next-UD-IQ4_XS-00001-of-00003.gguf";
      pleGguf = null;
      # The "-unsloth-" marker is load-bearing since 2026-11-04: DFlash2's gate
      # (strata_control/drafting.py _SUPPORTED_NAME) accepts only
      # -gyro-* / -unsloth-* / a bare (q|iq|tq)N quant suffix after
      # "qwen3.8-flash-next", and the old "...-ud-iq4-xs" shape silently lost
      # DFlash2 ("Drafting: MTP (DFlash2 is for Qwen3.8-Flash-Next only)").
      # UD *is* Unsloth Dynamic, so the marker is honest. The name is cosmetic
      # at runtime: serve routes any requested model to the loaded one, so no
      # client config depends on it - but /v1/models and /metrics echo it, and
      # it must keep matching that regex (re-check on version bumps).
      modelName = "qwen3.8-flash-next-unsloth-ud-iq4-xs";
      extraArgs = [
        "--resident-budget-gib"
        "55"
      ];
    };

    # Unsloth "Dynamic v3.1" UD-IQ4_XS (2026-11-04 re-upload, revision
    # d9620119), FOUR shards (1 = metadata only, 2/3 = tensors, 4 = the 26.8
    # GiB PLE table). Another file than the three-shard set above: 345 of 1224
    # tensors changed type and 33 expert layers moved to Q5_0, which is what
    # engine 0.1.57 is the floor for (setup.py:434 UNSLOTH_V31_ENGINE = (0, 1, 57), still that value
    # on 0.2.13.1, which builds 0.1.59.1). experts_bpw is unchanged at 3.999; the arena is 60.4 GB (55's cap
    # was arena 59.5 -> int(59.5/1.0737) = 55, here int(60.4/1.0737) = 56).
    # --native is shard 1 again and --ple-gguf stays null: with >2 shards the
    # engine scans the shard set itself for the PLE table. Since 0.2.12 a
    # shortfall of this budget that the file cache can cover no longer fails the
    # start - it loads through the file cache and logs "expert reads now go
    # through the file cache (X GiB of RAM free for them, Y GiB limit)" (#5327,
    # PR #5531); read that line as "RAM is short on this box", not "the pack is
    # broken", and check before raising the budget further.
    ud-iq4-xs-v31 = {
      selectable = true; # in the llm-router table (see the swap block below)
      ggufDir = "/models/Qwen3.8-Flash-Next-UD-IQ4_XS-v31-GGUF";
      packDir = "${modelDir}/pack/ud-iq4-xs-v31";
      nativeGguf = "/models/Qwen3.8-Flash-Next-UD-IQ4_XS-v31-GGUF/Qwen3.8-Flash-Next-UD-IQ4_XS-00001-of-00004.gguf";
      pleGguf = null;
      # "-unsloth-" keeps the DFlash2 name gate (see the entry above); the
      # "-v31" tail stays inside its [a-z0-9._-]+ character class.
      modelName = "qwen3.8-flash-next-unsloth-ud-iq4-xs-v31";
      extraArgs = [
        "--resident-budget-gib"
        "56"
      ];
    };

    # Looped Qwen3.8-Flash-Next — the SAME v31 pack and engine version with a
    # 268 MB recurrent-depth adapter (MIT): the core layers [16,32) run T=2
    # times per token (64 effective layer applications), so the model refines
    # in latent space instead of writing out a 26k-token think chain.
    # Upstream's paired T=2-vs-T=1 eval (731 LiveCodeBench v6 problems, H200):
    # pass rate 84.7→85.6 %, total tokens −34.2 %, wall-clock −2.1 % — the
    # tokens saved pay for the ~31 % per-token decode drop, and on
    # long-think-heavy items it wins outright (LCB v6 77.7→85.7 %, think
    # tokens −33.5 %). The deal is workload-shaped: short non-thinking turns
    # lose ~30 % decode and −4.2 pp on direct benchmarks, so this is NOT the
    # boot default — it is a second unit to swap to by name on :8080 and
    # compare. Full write-up: docs/looped-flash-next.md.
    #
    # Engine: ./strata-looped-package.nix (fork, engine 0.1.70 — the same
    # engine the primary lane runs). Adapter: `loopedAdapter` above.
    # --loop-cd-omega stays at its default 0.0: LoopCD-Hidden extrapolation is
    # what upstream's T=3 configurations use (omega 0.15, their default_t3
    # export); the T=2 evals — including the merged adapter's own scorecard —
    # ran without it. DFlash2 keeps drafting (fork docs + the Halo run: 88.5-
    # 91.1 % acceptance at T=2), and the name keeps `-unsloth-` inside
    # _SUPPORTED_NAME's -unsloth-[a-z0-9._-]+ — the "-looped" tail sits in
    # that character class, verified against drafting.py:501.
    #
    # noBatch: the fork REFUSES --batch with --loop-adapter ("--batch stops at
    # start", docs/LOOPED_ADAPTER.md), so this unit's strata-batch alternative
    # pins parallel=1 (see the batch-mode block): a global `strata-batch on`
    # must never be able to crash-loop this lane.
    #
    # The fork fixes T at startup — per-request loop_passes overrides and
    # --loop-direct-t1 are upstream PR #7673, draft as of 2026-12-03. So
    # "looping off" is a name-swap back to the primary v31 unit, which also
    # keeps name-blind traffic (Recallium, whose shim forces
    # enable_thinking=false — exactly the traffic the −4.2 pp regression would
    # hit) on the stock 48-layer lane.
    qwen38-looped = rec {
      selectable = true;
      # The fork build: engine AND its paired serve (the --loop-* whitelist).
      package = strataLooped;
      port = 8100; # hand-picked, see the roster in the qwen36_v221 comment
      ggufDir = "/models/Qwen3.8-Flash-Next-UD-IQ4_XS-v31-GGUF";
      # The same pack, tokenizer and expert profile as the primary v31 run:
      # the adapter changes the compute graph, not the weights.
      packDir = "${modelDir}/pack/ud-iq4-xs-v31";
      nativeGguf = "${ggufDir}/Qwen3.8-Flash-Next-UD-IQ4_XS-00001-of-00004.gguf";
      pleGguf = null;
      modelName = "qwen3.8-flash-next-unsloth-ud-iq4-xs-v31-looped";
      noBatch = true;
      extraArgs = [
        # Same RAM budget as the primary's entry: same pack, same box.
        "--resident-budget-gib"
        "56"
        "--loop-adapter"
        "${loopedAdapter}/ckpt_final.safetensors"
        "--loop-passes"
        "2"
      ];
      # + the adapter pair beyond the family-one default (pack index + mmproj):
      # ConditionPathExists then turns a missing /models-nvme into a clean
      # inactive unit, not an ENOENT crash loop on the swap.
      preconditions = [
        "${packDir}/index.txt"
        mmprojDefault
        "${loopedAdapter}/ckpt_final.safetensors"
        "${loopedAdapter}/ckpt_final.json"
      ];
    };

    # ISTA-DASLab's Qwen3.8-Flash-Next **Coder** (GSQ-RCO-Coder-GGUF, IQ1_M),
    # selectable in llm-router since 2026-11-22.  setup.py's FAMILY entry:
    # "half the experts (code, tools, images kept): needs ~32 GB of RAM,
    # faster; weaker outside coding" — 256 of the 512 experts per layer
    # survive, stored like IQ3_S at 3.5 bpw.  The "IQ1_M" in the name is the
    # FILE's average bpw, not a tensor type (repo card: "No individual weight
    # is stored at 1.89 bits"), so no new kernels and no engine floor beyond
    # MIN_ENGINE — the pinned 0.1.59.1 reads it today.  Same qwen4exp
    # architecture, same tokenizer, and its shard 2 (the PLE table) is
    # byte-identical to the old GSQ-RCO set's — CODER_FILES pins it at the
    # very sha 316b46f3… this file's header names — and it reads pictures
    # through the SAME mmproj we already hold.
    #
    # 58.4 GB download, arena 23.4 GB (setup.py MODELS["IQ1_M"], no "budget"
    # flag): every expert is RAM-resident without --resident-budget-gib, and
    # the same 24-ish GiB GPU expert cache now holds twice the experts per GiB
    # — "faster" is the point of this pack, at "weaker outside coding", which
    # is why it is a swap option and not the boot default.
    #
    # Two things make it NOT just another set of literals:
    #   * `profile` — the family entry names its OWN expert profile
    #     (expert-profile-coder.bin, 12,288 ranked pairs vs the full model's
    #     24,576 — the pruned experts are gone from the ranking). The shipped
    #     file is in the package; see expertProfileFor.
    #   * `dflash2 = false` — drafting.py SUPPORTED_FAMILIES is qwen/gyro/
    #     unsloth only: "Not Swift (UkisAI's fine-tune), Coder (ISTA-DASLab's
    #     coding version) or NVFP4: no DFlash2 acceptance numbers for them,
    #     they start the MTP", and _SUPPORTED_NAME does not match "…-coder-…"
    #     either. The shared MTP runtime (mtpDir — the 31 mtp.* tensors from
    #     the BF16 original, which the GSQ-RCO files never shipped) drafts
    #     for it exactly as it did in the IQ3_S era, so engineArgsFor keeps
    #     --mtp/--spec/--spec-min-p untouched.
    # Fetch/pack: scripts/fetch-strata-coder-iq1m.sh +
    # scripts/repack-strata-coder-iq1m.sh (plain iq_pack, NO --compat-bf16 —
    # that flag is for Unsloth files' Q8_0 dense side, not this recipe).
    coder-iq1m = rec {
      selectable = true;
      ggufDir = "/models/Qwen3.8-Flash-Next-GSQ-RCO-Coder-GGUF";
      packDir = "${modelDir}/pack/coder-iq1m";
      nativeGguf = "${ggufDir}/Qwen3.8-Flash-Next-GSQ-RCO-IQ1_M-00001-of-00002.gguf";
      pleGguf = "${ggufDir}/Qwen3.8-Flash-Next-GSQ-RCO-IQ1_M-00002-of-00002.gguf";
      # Upstream's own model_name form is qwen3.8-flash-next-coder-iq1_m
      # (drafting.py's docstring); the underscore is NOT parsed by anything
      # (own_path_fit only matches "qwen3.6-35b-a3b-", and DFlash2 rejects
      # both spellings alike), so this keeps the string clients type.
      modelName = "qwen3.8-flash-next-coder-iq1m";
      profile = "expert-profile-coder.bin";
      dflash2 = false;
      extraArgs = [ ];
    };

    # Qwen3.6-35B-A3B ("the 35B a3b") - the SECOND FAMILY, live as an option
    # since 2026-11-18 (engine 0.2.15).  Upstream's OWN_PATH_FAMILIES.qwen36
    # (setup.py): 35B MoE, 3B active (256 experts, top-8), "a smaller cousin of
    # Qwen3.8-Flash-Next with the same tokenizer", Apache 2.0.  GGML architecture
    # `qwen35moe` - the family directory in the tree is src/qwen35/ and its engine
    # file q36_engine.cu, which is why sources say both 3.5 and 3.6; the CATALOG
    # NAME is Qwen3.6-35B-A3B (there is no Qwen3.5-35B-A3B entry), and serve's
    # own_path_fit matches model_name on the exact prefix "qwen3.6-35b-a3b-".
    #
    # An OWN-PATH engine: `strata` switches to it by the GGUF's architecture
    # (STRATA_HAVE_QWEN35, linked by our HIP build - cmake/strata_gpu_engine.cmake
    # "the engine path for the same family").  ONE GGUF, read in place: NO pack,
    # NO expert profile, NO PLE shard, NO RAM budget - the engine places the
    # experts itself (every one in VRAM where they fit, else the hybrid mode:
    # most-used in VRAM, the rest computed by the CPU pool, STRATA_Q36_CPU_POOL).
    # Drafting is the MTP block INSIDE the GGUF: on this path `--mtp N` is a
    # draft COUNT per step, not the Flash-Next draft-LAYER folder (doctor.py:
    # "--mtp 2 is the draft depth, not a folder (#3298)"), so the shared mtpDir,
    # the DFlash2 machinery (its _SUPPORTED_NAME regex is Qwen3.8-only, and
    # serve's drafting.apply() deliberately skips other families), --expert-cache
    # and --conversation-cache-* all do NOT apply.  The run line below mirrors
    # setup.py's install_own_path step 7 verbatim; --max-context is NOT
    # YaRN-extended (that path has no rope scaling yet; 262144 trained).
    #
    # Why 131072: strata_control/own_path_fit.py sizes the card as 8.55 GiB base
    # + 1.31 GiB hybrid minimum + 47,104 B/token (fp32 KV of the 10 attention
    # layers + the MTP block, PLUS the engine's full-context fp16 K/V for prompt
    # attention - so `--kv int8` does not exist here) and defaults to 128K.
    # On this 32 GiB R9700 with UD-Q4_K_XL (22.85 GB: experts ~21.2 + dense ~4.5)
    # one 128K session is right at "every expert stays in VRAM": upstream's own
    # measurement HERE - "a 32 GB R9700 at 128K: 4 slots left 15 of 256 experts
    # per layer, decode 81 tok/s against ~180" - which is both why parallel
    # slots are NOT offered on this card (own_path_parallel_recommend returns 0,
    # mirrored in configFileBatch below) and the expected solo speed: ~180 tok/s
    # decode, vastly more than Flash-Next's 60-78, at the cost of 128K not 384K
    # context and a 4x smaller model.  262144 needs ~11.1 GiB of KV + the same
    # weights - it fits on paper, but it crosses into "experts to CPU" territory
    # upstream never measured on this card; raise only with fresh eyes open.
    #
    # model_name MUST keep the "qwen3.6-35b-a3b-" prefix + the size's lower-case
    # form: own_path_fit.from_model_name parses the size back out of it for the
    # startup context check, and FAMILY_MODEL_NAMES maps arch->name.
    # `rec`: this entry builds nativeGguf/args/preconditions from its own
    # ggufDir/packDir (the Flash-Next entries above repeat literal paths instead).
    qwen36-ud-q4-k-xl = rec {
      selectable = true;
      ownPath = true;
      arch = "qwen35moe";
      # Named (not auto-numbered) so a lane added later cannot renumber it:
      # 8091 primary, 8092 coder, 8093 here, 8094 inkling, 8095 qwen27b,
      # 8096/8097 the 256K lanes.
      port = 8093;
      ggufDir = "/models/Qwen3.6-35B-A3B-MTP-GGUF";
      packDir = "${modelDir}/pack/qwen36-ud-q4-k-xl"; # tokenizer ONLY (strata_tokenizer.py)
      nativeGguf = "${ggufDir}/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf";
      pleGguf = null;
      # Unsloth's picture reader for this file (same qwen3vl_merger projector
      # family as Flash-Next's, so OUR strata-vision build - the pinned
      # llama.cpp's mtmd - reads it).  It lives in ggufDir: like every model
      # file it stays OUT of the store (scripts/fetch-strata-qwen36-35b-a3b.sh).
      mmproj = "${ggufDir}/mmproj-F16.gguf";
      modelName = "qwen3.6-35b-a3b-ud-q4_k_xl";
      context = 131072;
      args = [
        "--native"
        nativeGguf
        "--max-context"
        (toString context)
        "--prefill"
        "auto"
        # 2 drafts per step - setup.py's own pin, "measured best on the R9700".
        "--mtp"
        "2"
      ];
      # The engine reads the GGUF itself; the only hand-prepared parts are the
      # tokenizer pack (scripts/repack-strata-qwen36-35b-a3b.sh) and the files.
      preconditions = [
        nativeGguf
        mmproj
        "${packDir}/tokenizer/vocab.json"
      ];
    };

    # Qwen3.6-35B-A3B at 262,144 — the 256K lane, two cache widths, same file.
    # The desk arithmetic in docs/qwen36-256k-vram.md said this card cannot hold
    # UD-Q4_K_XL at 256K (weights 21.29 + fp32 KV 11.48 + ~3.2 of buffers ≈ 36
    # against 31.86) and that the honest route was a 13-16 GiB quant.  Engine
    # 0.1.67 narrowed the cache instead — `--kv fp32|fp16|fp8|fp4`
    # (upstream's own bench: at 262,144 the KV is 11.56 GiB fp32 / 6.06 fp16 /
    # 3.35 fp8 / 1.65 fp4) — so the file we already have lands at ~26.2 GiB
    # (fp4) / ~27.4 GiB (fp8), fully resident, with room for the chunk
    # buffers.  Read those two numbers as the trade:
    #   fp8  2.87 GiB of KV, KL/step 0.0064  — the safe arm, ~4.4 GiB spare
    #   fp4  1.65 GiB of KV, KL/step 0.0115  — the fast arm, ~5.9 GiB spare
    # Both are on the SAME weights, so this A/B isolates the cache exactly:
    # at a FULL 256K cache the decode has to read the whole thing every token,
    # so the width is the decode speed at depth (upstream's own fill table:
    # 84.3 -> 6.8 tok/s fp16 at 126K fill on a 12 GiB card *with hybrid
    # experts*, which is why their number is not ours and why
    # scripts/qwen36-256k-check.sh measures fill, not window).
    # Both entries are selectable NOW, i.e. they join the swap table and get a
    # unit each (`systemctl start strata-qwen36-256k-fp4`, or a request whose
    # `model` names them).  Nothing starts at boot — the shim only swaps while
    # an engine is already live — so their cost until tested is one more engine
    # in the closure.  If you want 0.2.21 out of the system entirely, delete
    # these three entries (they are the only reference to
    # ./strata-q36-package.nix).
    qwen36-256k-fp8 = qwen36_v221 {
      width = "fp8";
      port = 8096;
      minVram = 27000;
    };
    qwen36-256k-fp4 = qwen36_v221 {
      width = "fp4";
      port = 8097;
      minVram = 27000;
    };

    # The 131072 lane with the cache narrowed to fp8 (1.4 GiB of KV instead of
    # 5.9).  This is the measured best everyday configuration, not a guess: on
    # 2026-11-26, same GGUF, same engine (0.1.67), same MTP depth, same picture
    # reader, only the KV width differing:
    #   fp32 KV, 0.1.67    175.2 cold / 23.2 @ 60K fill / 11.8 @ 122K
    #   fp32 KV, 0.1.59.1  107.2 cold / ~22.5          / ~11.5      (its own log)
    #   fp8  KV, 0.1.67    178.7 cold / 75.4           / 49.0
    # So the width is worth 3.25x at 60K fill and 4.15x at 122K — the depth
    # collapse is the dense attention read, not a loader bug — while the engine
    # bump on its own buys only MTP (dead on the pin: "drafts accepted 0 of 0"
    # on every request) and ~2x prefill.  fp8 over fp4 HERE is the quality
    # call: KL/step 0.0064 against fp32 vs 0.0115, and at this window the two
    # are within ~6% on speed (fp4 read 48.4 at 138K fill on the 256K window).
    # Pictures stay ON: this window keeps ~3.5 GiB spare with the reader
    # resident, which the 256K pair cannot afford.
    #
    # The measurement arms that produced those numbers (a fp32-KV lane on
    # 0.1.67, and --mtp 0 / 3 over this lane) were deleted once the matrix was
    # recorded — see docs/qwen36-256k-vram.md, "Measured on the card".  Depth 3
    # was 49.1 against depth 2's 49.0 at 122K fill (and worse cold: 177.6 vs
    # 178.7) on 78% draft acceptance instead of 91%, so `--mtp 2` stands.
    qwen36-128k-fp8 = qwen36_v221 {
      width = "fp8";
      port = 8099;
      maxContext = 131072;
      mmprojFile = "/models/Qwen3.6-35B-A3B-MTP-GGUF/mmproj-F16.gguf";
      # NOT "fp8": that would be the 256K fp8 entry's id, and the swap table
      # routes by id (the assert in swapConfig is what caught this).
      suffix = "128k-fp8";
      # Measured use is 32,624-3,491 = 29.1 GiB, so the same 27,000 floor the
      # 256K pair carries: the shim must refuse rather than start this on a
      # card a straggler has not finished releasing (the engine would quietly
      # put experts in the CPU pool and say nothing).
      minVram = 27000;
    };

    # Qwen4-35B-A3B (released 2026-12-03, Apache-2.0) — the FIRST model on the
    # `qwen4exp` family's SMALL shape (`q4_lite`: 35B total / ~3.8B active,
    # 40 trunk layers, 256 experts top-8+1, 30 Gated DeltaNet + 10 Qwen Sparse
    # Attention layers, the 20B n-gram PLE/engram table, a native MTP head,
    # 1M trained context, multimodal). Same architecture line as our
    # Qwen3.8-Flash-Next lanes — the published GGUF is literally
    # general.architecture = "qwen4exp" — so this is a family-one pack entry,
    # not an own-path one: `--pack` + `--expert-profile` + `--ple-gguf` +
    # `--mtp <runtime>`, exactly the PR's measured run line
    # (docs/QWEN4_35B.md in the engine tree; 100.6-104.3 tok/s chat decode,
    # 2,550-4,756 tok/s prefill, 1M-context needle correct, all on V100s).
    #
    # ENGINE: ./strata-q4-package.nix — PR Niko1221/Strata#7774 (still open
    # as of 2026-12-04; v0.2.25 predates the model). The build pins
    # `-DSTRATA_GEOMETRY=q4_lite`, so this is a dedicated binary like the
    # q36/inkling/looped lanes and cannot move a Flash-Next answer.
    #
    # THE RUN LINE'S THREE QUIRKS (all from the PR docs, none optional):
    #   * `--native` is the 40-block TRUNK VIEW the repack writes from shard 1
    #     (merged tensors split, in-file MTP tail dropped, block_count/
    #     compress_ratios/recurrent_layers cut to the trunk); the engine's
    #     artifact guard still refuses the raw 41-block file.
    #   * `--native-dense-gguf` MUST name the trunk view too: with only
    #     `--native`, the engine adds the `--ple-gguf` file to the dense list
    #     and refuses every tensor it holds twice as a duplicate.
    #   * `--ple-gguf` is shard 2 (the 11.5 GB IQ4_NL engram table — the same
    #     byte-identical-across-quants shard trick as Flash-Next's PLE), and
    #     `--mtp` is the mtp_qwen4_rt.py conversion of the published
    #     mtp-Q8_0 sidecar: the SHARED mtpDir is the 48-layer Flash-Next
    #     runtime, a different tensor layout, hence this entry's `mtpDir`.
    # `dflash2 = false`: drafting.py's _SUPPORTED_NAME is Qwen3.8-only (the
    # PR's custom-pack DFlash2 route — "family": "qwen4", tap block-input —
    # is not wired here yet), so no `drafting` key and the literal --spec 4
    # --spec-min-p 0.5 --mtp <rt> run: 40.3 % draft acceptance, +15 % chat /
    # +27 % agent in the PR's measurements.
    #
    # CONTEXT: 262144, not the model's native 1,048,576. The PR proves 1M
    # lives (`--max-context 1048576 --kv int8 --kv-resident 20480` = 3.09 GiB
    # pinned K/V), but the trained window IS 1M so no rope flags are needed
    # at any height — 262144 is the conservative first deploy; raising the
    # entry's `context` is the one-line follow-up when the swap is trusted.
    #
    # DISK: all model data lives on /models-nvme (/home is 99 % full):
    #   scripts/fetch-strata-qwen4-35b-a3b.sh    # 2 shards + MTP sidecar, pinned sha256
    #   scripts/repack-strata-qwen4-35b-a3b.sh   # trunk view + pack + profile + MTP runtime
    # vramMinFor keeps the family-one 30,000 MiB floor: expert-cache auto
    # wants the whole card (the 5090 run held all 10,240 experts resident).
    # VISION ON 2026-12-05: the lane started text-only (`vision = null`);
    # pictures now run through the MAIN lane's strata-vision (the default
    # `visionPackage` — the Qwen4 mmproj is the same qwen4exp ViT family, so
    # no third encoder build) with the lane's OWN mmproj, fetched by
    # scripts/fetch-strata-qwen4-35b-a3b.sh --extra mmproj. The vision
    # section hardcodes gpu = false (CPU reader), so --vision allocates only
    # the M-RoPE table and the expert cache is untouched; a missing mmproj is
    # a ConditionPathExists failure (it is in preconditions), not a flap.
    qwen4-35b-a3b = rec {
      selectable = true;
      package = strataQ4;
      port = 8101; # hand-picked, see the roster in the qwen36_v221 comment
      ggufDir = "/models-nvme/Qwen4-35B-A3B-UD-Q4_K_XL-GGUF";
      packDir = "/models-nvme/Strata/pack/qwen4-35b-a3b";
      nativeGguf = "${ggufDir}/qwen4-35b-a3b-trunk40.gguf";
      pleGguf = "${ggufDir}/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf";
      # The 40x256 ranking make_profile.py generates (absolute path =
      # expertProfileFor passes it through, see its comment).
      profile = "${packDir}/expert-profile.bin";
      # The mtp_qwen4_rt.py conversion of the published Q8_0 sidecar — NOT
      # the shared /models/Strata/mtp/rt (48-layer Flash-Next layout).
      mtpDir = "${packDir}/mtp/rt";
      # The lane's OWN mmproj — NOT mmprojDefault (that is Flash-Next's ISTA
      # encoder); same qwen4exp ViT family, so the main lane's strata-vision
      # reads it unchanged.
      mmproj = "${ggufDir}/mmproj-BF16.gguf";
      vision = true;
      # Upstream's own model_name form (bench configs: "qwen4-35b-a3b-ud-q4_k_m");
      # ours names the UD-Q4_K_XL file it actually reads. Nothing parses the
      # string (own_path_fit only matches "qwen3.6-35b-a3b-", DFlash2 rejects
      # the whole family) — it is the id clients type on :8080.
      modelName = "qwen4-35b-a3b-ud-q4_k_xl";
      context = 262144;
      dflash2 = false;
      # Thinking cap, tokens.  With no `reasoning_budget_tokens` in the config,
      # serve's #123 `answer_room` rule is the only bound: for the 32000-token
      # max_tokens the agent harnesses send it allots thinking 24000 tokens, and
      # on this family that ceiling is reached in practice — this unit's journal
      # logged turns of 23,903 / 23,963 / 15,550 thinking tokens (250 s / 236 s /
      # 171 s wall) before the answer, and one 24-minute opencode session spent
      # 85,921 reasoning tokens to produce 4,215 output tokens.  8000 is the
      # number that keeps genuine reasoning possible (~10K words, ~90 s at the
      # measured 80-95 tok/s) while making a runaway turn finite.  serve closes a
      # capped think block the way the model would (a wrap-up, then `</think>`)
      # and continues from the prefix it already holds; a request can still set
      # its own `reasoning_budget_tokens` (0 = no cap).  Revert: delete this line.
      thinkingBudget = 8000;
      extraArgs = [
        # Load-bearing, see THE RUN LINE'S THREE QUIRKS above.
        "--native-dense-gguf"
        nativeGguf
        # The PR's run line: keep 512 MiB off the card's edge for the
        # prompt-path head (serve's own 700 MiB reserve is gated on
        # vision gpu=true, which this lane does not have — the vision
        # section hardcodes gpu = false).
        "--vram-reserve-mib"
        "512"
      ];
      preconditions = [
        nativeGguf
        pleGguf
        mmproj
        "${packDir}/index.txt"
        "${packDir}/tokenizer/vocab.json"
        profile
        "${mtpDir}"
      ];
    };
  };

  model = config.ai.strataModel;
  m = models.${model};

  # An external swap engine can be the idle-card default even though it is not
  # a Strata models-map entry. Keep the Strata primary as the fallback and put
  # the selected external entry first in the shim table, so its BOOT/default
  # and the alias wake target agree.
  defaultSwapEngine =
    if config.ai.defaultSwapEngine == null then
      null
    else
      lib.findFirst (e: e.id == config.ai.defaultSwapEngine) null config.ai.swapEngines;
  defaultModel = if defaultSwapEngine == null then m.modelName else defaultSwapEngine.id;

  # The Flash-Next pack pipeline vs the own-path engine (see the models map):
  # ownPath entries carry their complete `args`, `mmproj`, `context` and
  # `preconditions`; the shared run line below is Flash-Next-only.
  ownPath = m.ownPath or false;

  # ---- the swap table (llm-router, ./llm-router.py) ------------------------
  # One card cannot host two engines, but the OpenAI `model` field can still
  # *choose* between them: llm-router.service owns :8080 (every nginx location
  # already points there) and behind it one serve process per SELECTABLE model
  # lives on loopback:
  #
  #   strata.service         config.ai.strataModel       127.0.0.1:8091   (shim-only)
  #   strata-<key>.service   every other selectable      127.0.0.1:8092..  (shim-only)
  #
  # A models-map entry joins the table when it says `selectable = true` (the
  # old ones whose GGUFs were deleted are deliberately not marked: ConditionPathExists
  # would only turn a request naming them into a confusing swap failure). The
  # primary is the table's first entry unless ai.defaultSwapEngine selects an
  # external entry; that entry is first so MODELS[0] is the shim's own
  # boot/default convention and the alias wake target agree. Nothing starts at
  # boot (no wantedBy on any engine) and the shim only ever SWAPS between table
  # entries while one is already live — it never starts an engine onto the
  # off-lease card (./gpu-mode.nix owns that lease). The first request pays the
  # model load.
  # A request whose `model` names none of them (absent included) goes to the
  # live engine untouched, which is how Recallium's name-blind calls keep
  # working. The partners keep their table positions by attr-name sort order,
  # stable across evaluation; the same list is shared with gpu-mode via
  # ai.strataEngineUnits so a lease switch stops every engine, not just the boot one.
  # Ports: 8081 llama-swap (disabled), 8085 sd, 8086 lfm3, 8090 recallium-shim
  # are the neighbours; 8091.. are the loopback-only engine slots.
  swapPort = 8080;
  primaryPort = 8091;
  partnerPort0 = 8092;
  # Ports are the shim's private address space, but they still have to be
  # unique, and three of them are already hand-picked elsewhere: 8094 is
  # ./inkling.nix's and 8095 is ./qwen27b.nix's (both arrive through
  # ai.swapEngines), and the older strata lanes now name their own (see the
  # `port` on the models entries).  So the AUTO list is "partnerPort0 upwards,
  # minus every port somebody already claimed": it keeps every existing unit on
  # the number it has today and hands a new entry one that cannot collide.
  # swapConfig asserts the whole list is distinct either way.
  claimedPorts =
    map (e: e.port) config.ai.swapEngines
    ++ (map (v: v.port) (lib.attrValues (lib.filterAttrs (_: v: v ? port) models)));
  partnerPortFor =
    let
      slots = lib.filter (p: !lib.elem p claimedPorts) (lib.genList (i: partnerPort0 + i) 24);
    in
    i: builtins.elemAt slots i;
  partnerModels =
    let
      keys = lib.attrNames (lib.filterAttrs (_: v: v.selectable or false) models);
    in
    lib.imap0 (i: k: {
      key = k;
      mm = models.${k};
      unit = "strata-${k}";
      stateDir = "/var/lib/strata-${k}";
      port = models.${k}.port or (partnerPortFor i);
    }) (lib.filter (k: k != model) keys);
  # What VRAM must be free before each engine may start, per the shim's
  # amd-smi gate: flash-next's cache auto-fill wants essentially the whole card
  # (loaded, it leaves ~666 MiB — the Coder pack is no exception, its smaller
  # experts only mean the cache holds more of them), q36 needs its ~25.8 GiB of
  # weights plus graphs at 128K. The gate is a safety margin against a
  # not-yet-dead predecessor, not a sizing reservation; `before_load` (stop
  # sd-server) is already in every config.
  # An entry may name its own floor (`vramMinMiB`), and the qwen36-256k entries
  # DO: their start needs ~26.2 GiB (21.29 weights + ~1.6 KV at --kv fp4 +
  # state + ~3.2 of buffers/graphs), so 25,000 MiB would let the shim start
  # them on a card with a straggler still holding a gigabyte — which is exactly
  # docs/qwen36-256k-vram.md's trap: the engine then puts most experts per
  # layer in the CPU pool, runs, and says nothing. A too-high floor here fails
  # LOUD (the shim refuses the swap), a too-low one fails SILENT and slow.
  vramMinFor = mm: mm.vramMinMiB or (if mm.ownPath or false then 25000 else 30000);

  # 0.2.17 no longer ships expert-profile.bin in terminal/data (profiles come
  # from the model feed now; setup.py names e.g. expert-profile-coder.bin per
  # model), but 0.1.63 still REQUIRES a static profile whenever the run line
  # asks for the resident CPU-expert tier ("--resident-cpu-experts requires
  # --mmap-experts and a static --expert-profile" - it exits 2 without one, and
  # --resident-budget-gib is what asks for that tier here). So the 0.2.15
  # profile (196 KB, 24576 ranked pairs) is carried in the model-data area
  # beside the pack and GGUFs - verified accepted by 0.1.63 at startup - and
  # regenerated later from our own traffic with --expert-profile-save P (#477).
  # On 0.2.13.1 (engine 0.1.59.1) the shipped profiles live in the package
  # after all, and a family may need its OWN one: the Coder pack keeps only 256
  # of the 512 experts per layer, so its ranking is a different file
  # (expert-profile-coder.bin, half the pairs) — an entry says which via `profile`.
  # `profile` may also be an ABSOLUTE path — a generated file the packages do
  # not ship (Qwen4's uniform 40x256 ranking, make_profile.py --n-layer 40 in
  # scripts/repack-strata-qwen4-35b-a3b.sh) — which then lives in the model
  # data area like every other model file.
  expertProfileFor =
    mm:
    let
      p = mm.profile or "expert-profile.bin";
    in
    if lib.hasPrefix "/" p then p else "${strata}/share/strata/data/${p}";

  # ISTA's vision encoder for Flash-Next: a 27-layer ViT + the projector into
  # the language model (0.85 GiB). Model data, so it lives beside the GGUFs and
  # NOT in the store — scripts/fetch-strata-mmproj.sh puts it there and checks
  # it against upstream's pinned size + SHA-256. One file serves every
  # Flash-Next family (setup.py:388/403/413/422 all point at the ISTA GSQ-RCO
  # repo), so switching `ai.strataModel` needs nothing extra. An OWN-PATH
  # family names its own (m.mmproj): Qwen3.6-35B-A3B's is Unsloth's
  # mmproj-F16.gguf, the same qwen3vl_merger projector family, fetched by
  # scripts/fetch-strata-qwen36-35b-a3b.sh.
  mmprojDefault = "/models/mmproj-Qwen3.8-Flash-Next-BF16.gguf";
  mmproj = m.mmproj or mmprojDefault;

  # 262144 = the model's native trained window. REVERTED from 393216 on
  # 2026-11-30 to get the YaRN tax off every request: the 384K window existed
  # only as 1.5x YaRN, and YaRN rescales EVERY position, so 100% of traffic -
  # including 2K-token requests - ran on interpolated geometry to keep a deep
  # band (262-384K) alive that 9.4% of requests used (max 376,805 over the
  # 79,753-request log of that era). Owner's call: quality over raw depth -
  # long sessions get COMPRESSED instead, and compression is now cheap: engine
  # 0.1.70 reads fresh prompts of 20K-231K at 2,925-3,210 tok/s (measured live
  # in /var/lib/strata/strata.log the day of the revert; the 1184 t/s at 255K
  # in docs/strata.md is the 2026-10-04 IQ3_S/old-engine figure, stale ~2.6x).
  # ~32 s to re-read 100K compressed tokens. opencode picks the new limit up
  # by itself: users/cjdell/opencode/plugins/auto-context.ts sets the context
  # limit from meta.n_ctx on /models, so its auto-compress fires below 262144
  # within its 60 s poll - but any client with a hardcoded 384K must be
  # re-pointed or it starts hitting window-edge rejections.
  # History in case the trade is revisited: raised to 393216 on 2026-10-15
  # when traffic hit 211,459 (81% of the window). Its costs were small: VRAM
  # ZERO with --kv-resident 32768 (only 32768 cells/layer resident whatever
  # --max-context is; the expert cache is sized off *free* VRAM), int8 KV at
  # 12,672 B/token (12 QSA layers x 1056 B; docs/strata.md's 13.7 KB/token
  # counts the draft layer) = 3.09 GiB at 262144 -> 4.64 at 393216, box-used
  # ~58.5 -> ~60 GiB of 94. The one thing that is NOT small is the rope
  # geometry, and "K in the cache is post-RoPE, so one run one scaling" - it
  # is fixed at startup and no A/B within a run is possible.
  # The --rope-scaling yarn / --rope-scale pair in engineArgs is now emitted
  # only for ctx > 262144 and is MANDATORY there, not tuning: the GGUF carries
  # qwen4exp.context_length and NO rope.scaling.type, so a raised --max-context
  # without it is raw extrapolation with no warning (--yarn-orig-ctx defaults
  # to 262144). At any ctx past that the scale is derived as ctx/262144.
  # 524288 was rejected then and stays rejected: 2x YaRN.
  # (Flash-Next; own-path entries carry their own context - the models map.
  # coder-iq1m carries no `context` of its own, so it follows flashContext too
  # - the conditional rope flag is also what keeps the IQ1_M pack from ever
  # inheriting a YaRN rescale it never needed.)
  flashContext = 262144;
  context = m.context or flashContext;

  # Mirrors setup.py's args for the 2-shard native IQ3_XXS pack (setup.py:4224),
  # with --kv int8 and KV streaming (--kv-resident) for the long context.
  # --ple-gguf is the shard holding the per_layer_token_embd table (shard 2).
  # For an OWN-PATH entry (Qwen3.6) the whole block below is Flash-Next-only:
  # the entry's own `args` (setup.py's install_own_path step 7 verbatim) runs
  # instead - the q36 engine reads the GGUF itself and setup.py calls --rope-
  # scaling / --kv / --resident-budget-gib / --expert-profile "Flash-Next
  # settings" the q36 model "does not use".
  #
  # Parameterised by model (llm-router, ./llm-router.py): whichever entry is
  # the primary (config.ai.strataModel) and whichever is the swap partner are
  # built through this same function, so the two units' engine lines cannot
  # drift apart by construction.
  engineArgsFor =
    mm:
    let
      ctx = mm.context or flashContext;
    in
    if mm.ownPath or false then
      mm.args
    else
      [
        "--pack"
        mm.packDir
        "--native"
        mm.nativeGguf
      ]
      ++ lib.optionals (mm.pleGguf != null) [
        "--ple-gguf"
        mm.pleGguf
      ]
      ++ [
        "--expert-profile"
        (expertProfileFor mm)
        "--expert-cache"
        "auto"
        "--prefill"
        "auto"
        "--spec"
        "4"
        "--spec-min-p"
        "0.5"
        # The Flash-Next MTP runtime by default (the 31 mtp.* tensors from
        # the 48-layer BF16 checkpoint); a family with its own drafter
        # layout names its own `mtpDir` — the Qwen4 entry below points at
        # the mtp_qwen4_rt.py conversion of the published Q8_0 sidecar.
        "--mtp"
        (mm.mtpDir or mtpDir)
        "--max-context"
        (toString ctx)
      ]
      # YaRN only when the window exceeds the trained 262144 (see flashContext:
      # live ctx is 262144 and this is EMPTY by design - the point of the
      # 2026-11-30 revert was to stop rescaling positions we never need to).
      # Where it does fire it is MANDATORY, not tuning: the GGUF declares no
      # rope scaling, so a raised ctx without this pair is raw extrapolation.
      # Confirm it engaged in /var/lib/strata/strata.log when non-empty:
      #   "rope scaling yarn, factor <scale> (freq_scale ..., mscale ...), --max-context <N> against a trained context of 262144"
      ++ lib.optionals (ctx > 262144) [
        "--rope-scaling"
        "yarn"
        "--rope-scale"
        (toString (ctx / 262144))
      ]
      ++ [
        "--kv"
        "int8"
        "--kv-resident"
        "32768"
        # ---- parked conversations (the multi-agent cache) --------------------
        # A chat or an agent resends its whole conversation on every turn.  By
        # default the engine keeps exactly ONE live session, so when an agent and
        # its subagents alternate requests they throw each other's KV away and
        # every turn re-reads the whole prompt from token 0.  Observed here before
        # this change: a 92,571-token prompt read at ~1.6K tok/s = ~56 s for a turn
        # that should have read a few hundred tokens, and the engine's own request
        # log showed reused=0 on every request that followed a different
        # conversation (consecutive turns of the same one reused 68-76K of ~75-85K).
        # Parking keeps up to `slots` independent conversations in host RAM (their
        # K/V pages + the ~118 MB/turn checkpoints) and restores the one a request
        # continues.  Matching is by exact token/image prefix only - no client
        # session id - so it is transparent to Pi and its subagents.  It costs host
        # RAM, not VRAM, and the cache slot is a switch-time decision: it degrades
        # to a fresh read, never a failure.
        #
        # Sizing for this box (94 GiB RAM, int8 KV 12,672 B/token, but a PARKED
        # conversation costs ~15-18 KB/token - measured from two live
        # "restored N tokens (live)" deltas, 1.2-1.4x the raw KV because it also
        # carries the GDN/SSM state - PLUS a per-conversation snapshot term that
        # peaked at 3.68 GiB.  So one FULL-LENGTH 393216 conversation is
        # ~5.7 GiB + ~3.7 GiB = ~9.4 GiB, and the old 12288 budget (which live
        # traffic had filled exactly: max bytes=12,852,981,612, evictions=100)
        # would then hold one max-length conversation and nothing else - i.e. it
        # stops working at the moment an agent and its subagent both need a slot.
        # 16 GiB keeps two of them parkable.  Past the budget the
        # least-recently-used conversation is evicted, so this is a cap, not a
        # reservation.  `--conversation-cache-min-free-mib` (default 2560) is the
        # RAM floor: parking is skipped when there is no room.
        # 2026-11-20: briefly set to 0 while testing the park-overlap theory -
        # that was REFUTED (a stall still happened at 53,909 of a 158K prompt),
        # and off costs exactly what the cache exists for: every turn then
        # re-reads its whole prompt ("prompt 160036 tokens = 0 reused + 160036
        # read"), i.e. no reuse across turns and no parked conversations, and a
        # full re-read is the very shape that hits the stall. Restored.
        "--conversation-cache-mib"
        "16384"
        "--conversation-cache-slots"
        "12"
        # Only park conversations worth a slot; one-shot probes / titles /
        # classification calls are cheap to re-read and must not evict a long
        # agent conversation (the log line is "skip parking (N tokens, below the M
        # minimum)").  2048 also skips the root-only checkpoint of a tiny request.
        "--conversation-cache-min-tokens"
        "2048"
      ]
      ++ (mm.extraArgs or [ ]);

  # Primary shorthand (kept for the comment/history anchors below).
  engineArgs = engineArgsFor m;

  # The run config serve/server.py reads: the engine binary (the Nix build),
  # its args, and the tokenizer. Kept read-only in the store for now; edit
  # this file and rebuild to change engine args (the web Settings view would
  # need a writable copy in /var/lib/strata instead).
  #
  # Two store files come from this one attrset (see strata-batch below): the
  # solo config, and `configFileBatch` = the same with `"parallel": 2`, which
  # makes serve's parallel_args() append `--batch 2` (serve/server.py:3874).
  # Parameterised exactly like engineArgsFor (mm = the models map entry,
  # stateDir = the unit's StateDirectory); the literals below are otherwise
  # untouched from the single-model era.
  runConfigBaseFor = mm: stateDir: {
    # The engine binary, per ENTRY.  Every Flash-Next entry takes the pinned
    # 0.2.13.1 build; the qwen36-256k entries below name their own 0.2.21
    # `strata-q36` build (./strata-q36-package.nix) because that is where
    # `--kv fp16|fp8|fp4` exists at all - on 0.1.59.1 the flag is swallowed by
    # the serve catch-all ("ignoring --kv ... not an option of this engine")
    # and the run silently goes hybrid.
    exe = "${mm.package or strata}/bin/${mm.engineBin or "strata"}";
    args = engineArgsFor mm;
    # Drafting. 0.2.10 made DFlash2 (incoai's block drafter, packed under
    # /models/Strata/dflash2/ by drafting_fetch.ensure() from pinned
    # safetensors - pack sha checked against upstream's PINNED bytes) the Auto
    # pick for Qwen3.8 on HIP; "mtp" was the 0.2.7.1-era behaviour and the
    # A/B baseline (MTP: 48-66 tok/s decode on real 250 K traffic, 68.7 % draft
    # acceptance, spec 6). serve's strata_control/drafting.apply() shapes the
    # args below for whichever drafter is chosen: dflash2 strips
    # --mtp/--spec-min-p/our --spec and adds --draft dflash2 --draft-model
    # <pack> --draft-fallback none --mtp-draft-vocab ... --spec 6 --draft-conf
    # <by free VRAM>, picking the SELQ4 pack (0.72 GB VRAM vs 0.89) because our
    # HIP engine reads it. With --draft-fallback none, a DFlash2 that cannot
    # start FAILS the start rather than silently running MTP: revert = "mtp".
    # 0.2.11 added: a start that DIES of short VRAM is retried once with NO
    # drafter (reason SHORT_OF_VRAM, never silently MTP) - watch "short of
    # memory" in strata.log at our 232 MiB free.
    # 0.2.12 -> 0.2.13.1, this card, verified against the tree (not the changelog):
    #   * AUTO NO LONGER MEANS DFlash2 HERE. drafting.py gained
    #     AUTO_MTP = {("hip","gfx1201"): "the DFlash2 prompt stall (11 of 50
    #     engines on 0.2.11); PE-RDNA4's fix is pending"} - on an R9700 Auto
    #     now starts the MTP drafter. Only Auto: the comment is explicit that
    #     "DFlash2 chosen by name (the Drafting step, the app's dropdown,
    #     `--drafting dflash2`, a saved \"drafting\": \"dflash2\") still starts
    #     DFlash2", which is us, so this line is what keeps the drafter we
    #     measured (+2-2.5 % decode over MTP, 71-78 % acceptance vs MTP's 68.7,
    #     expert slots UP 10608->10717, 95-98 % cache hits on live agent
    #     traffic, no stall in 6 days since 2026-11-04).
    #   * THE STALL ITSELF IS STILL OPEN and it is our configuration: upstream's
    #     "Radeon gfx1201: DFlash2 chosen by hand can stall on the prompt (11 of
    #     50 engines on 0.2.11); the engine stops itself and the next request
    #     restarts it", listed in 0.2.12 AND 0.2.13 as "not looked at again".
    #     Symptom here would be a prefill that never finishes and a following
    #     request that starts clean - which looks exactly like the #29 watchdog
    #     class in docs/strata-hang.md, so check for it before blaming the KV
    #     streaming again. If it ever bites: "drafting": "mtp" is the one-line
    #     revert, and that is also what Auto would pick for us now.
    #   * NOTHING ELSE MOVES: _SUPPORTED_NAME is byte-identical (our
    #     -unsloth-ud-iq4-xs-v31 name still passes the gate), SPEC_WINDOW is
    #     still 6 with WIDE_WINDOW 8 reserved for gfx1151 and the big-Blackwell
    #     class (drafting.py:778 window_for - gfx1201 keeps 6), the pack pins
    #     are unchanged (REPO/REVISION a22a1744, selq4 CONVERTED_BYTES
    #     339,694,592 / sha 4a42b982...), so the existing pack is reused and
    #     nothing downloads.
    #   * Strata's NEW tuned drafter (0.34 GB, "qwen3.8-flash-next-dflash2.
    #     strata1.q4_0-selq4.pack", +2.4..5.0 % where measured) deliberately
    #     does NOT apply to this card: SET_DEFAULTS has
    #     ("hip","unsloth-ud-iq4_xs-v31") -> tuned=True but where="gfx1151",
    #     tuned_applies() returns `arch == "gfx1151"`, and the table's own
    #     comment says "NOT enabled: ... gfx1201 / R9700 (the DFlash2 prompt
    #     stall is open)". So pack_path() keeps handing us the stock selq4 pack
    #     - and do NOT "upgrade" to the tuned one by hand while the stall is open.
    #   * #5153 is still in the open list and it is our run shape (DFlash2-only):
    #     restoring a parked conversation can fail "conversation snapshot:
    #     invalid K/V extent" - the turn survives, the next request re-reads the
    #     prompt. grep /var/lib/strata/strata.log for it if conversation-cache
    #     reuse drops.
    # (The `drafting` KEY is appended below the literal, Flash-Next-only — the
    # block above documents the drafter; finalize explains why the key moves.)
    cwd = stateDir;
    tokenizer = "${mm.packDir}/tokenizer";
    model_name = mm.modelName;
    log = "${stateDir}/strata.log";
    # nginx proxies with the client's original Host header, and the serve
    # layer refuses any name it was not told about (DNS-rebinding guard) -
    # without this the public vhosts 403. 192.168.49.50 already answers.
    allowed_hosts = [
      "strata.ai.chrisdell.info"
      "llama.ai.chrisdell.info" # old llama-swap UI name, now a Strata alias
      "llm.ai.chrisdell.info" # old OpenAI-compatible name, now Strata
    ];
    # The engine is a HIP build (only gfx1201 kernels). Since the 5950X CPU
    # swap there is no iGPU at all, and amd-smi lists exactly one HIP device:
    # the R9700 (GPU 0, UUID 47ff7551-…; BDF 09:00.0 now, 03:00.0 before —
    # match by UUID, not BDF). HIP_VISIBLE_DEVICES=0 pins that one.
    backend = "hip";
    # ROCm 10.0.0 (TheRock) runtime, fetched into the store by
    # ./rocm10-runtime.nix. serve/server.py's child_env() PREPENDS lib_dirs
    # to the engine's LD_LIBRARY_PATH, which overrides the Nix build's RUNPATH
    # to nixpkgs' ROCm 7.2.3 - so the same binary loads the ROCm 10
    # libamdhip64/hsa-runtime. This is the fix for the #879 poisoned-context
    # class: same binary, same source, runtime only = 0 fires in 1911 requests
    # (vs 2/1399 on 7.2.3 the same day; the ROCm 7.2.1 r9700 libs fire again).
    # docs/strata-degeneration.md, docs/strata-maintainer-report.md.
    # Until 2026-10-14 this was /opt/rocm-10.0/lib laid down by hand by
    # scripts/setup-rocm10-libs.sh (long since deleted with the /opt tree).
    # child_env() silently DROPS a missing dir,
    # so that needed an ExecStartPre `test -e` to stop a silent fall back to
    # the buggy 7.2.3; a store path cannot be missing, so the guard is gone.
    lib_dirs = [ "${rocm10}/lib" ];
    # ---- image input (vision) ----------------------------------------
    # This section IS the switch. serve/server.py's engine_args() adds
    # `--vision` to the engine when it is present (#1322 — a config with the
    # section but without the flag advertised images and then refused every
    # picture), and the serve layer runs `strata-vision` as a resident second
    # process: `ENC <img> <out>` in, one SVE1 record of float32
    # [n_tokens][2560] out, which the engine splices in at the prompt's
    # `<|image_pad|>` rows with 2-D M-RoPE positions (generate.cpp:9682).
    #   gpu = false is forced, not a preference. 0.2.0 added an AMD GPU picture
    # reader (tools/vision gained STRATA_VISION_HIP -> `strata-vision-hip`;
    # R9700: 57 ms vs 3.13 s per picture) but it keeps ~1.4 GiB of VRAM, and
    # the expert cache runs at 232 MiB free - so we ship the plain CPU
    # `strata-vision` (STRATA_VISION_CUDA/HIP off, docs/AMD_HIP.md's CPU path)
    # and keep gpu = false. Unchanged on 0.2.13.1, where setup.py:5295
    # build_vision_hip still builds the CPU reader ALWAYS (its docstring: "the
    # CPU reader always (the fallback)") and the HIP one only for a "gpu"
    # vision choice - our package runs the build_vision_cpu recipe, so the
    # GPU encoder is not even in the store. What that buys us is VRAM: `--vision`
    # alone allocates only the (max_context+64)x3 int32 M-RoPE table
    # (generate.cpp:3201) = 4.5 MiB, and the 700 MiB `--vram-reserve-mib` the
    # serve layer adds is gated on gpu = true. The expert cache (232 MiB
    # free) is untouched. Upstream's GPU-encoder table (-2..8 % decode) does
    # not apply for that reason.
    #   What it does cost: encode time on the CPU — upstream measures ~3 s at
    # 300 image tokens on 8 cores (6-13 s on 4), and encoding takes the FIFO
    # turn, so generation waits for it. Encoder peak RSS is 1.2 GiB (flash
    # attention on, which is the AVX2 case here) to 2.2 GiB (off): real on a
    # box with the OOM history in docs/strata.md, but transient.
    #   model = the text GGUF, opened VOCAB-ONLY (strata_vision.cpp:31
    # `mp.vocab_only = true`) — no weights load, it is only there for the
    # image token ids. max_tokens = the most tokens one picture becomes (a
    # 640x480 photo is ~300; 1024 keeps small text/charts legible and costs
    # encode time roughly in proportion). `min_tokens` (mtmd's
    # image_min_tokens) is deliberately NOT set: upstream keeps it off because
    # raising it changes image answers and mtmd only wants >=1024 for
    # grounding tasks (pointing, counting).
    # Text-only requests are unaffected: upstream states the output is
    # bit-identical with images on when the VRAM is the same, and the serve
    # layer only touches a prompt that actually carries image parts.
    # `null` is a real option, not an oversight: serve adds `--vision` only
    # `if isinstance(cfg.get("vision"), dict)` (server.py engine_args), so an
    # entry that says `vision = null` starts WITHOUT pictures.  The qwen36-256k
    # entries do exactly that — see their comment (the reader's VRAM belongs to
    # the experts there, and ./strata-q36-package.nix deliberately does not
    # build a strata-vision to pair with it).  The 128K q36 lanes set
    # `vision = true` instead, which is what makes this branch build the
    # section from their own `mmproj`.
    vision =
      if (mm.vision or true) == null then
        null
      else
        {
          exe = "${mm.visionPackage or strata}/bin/strata-vision";
          mmproj = mm.mmproj or mmprojDefault;
          model = mm.nativeGguf;
          gpu = false;
          max_tokens = 1024;
        };
    env.HIP_VISIBLE_DEVICES = "0";
    # Local #879 instrumentation (see strata-package.nix): when a window's logits come
    # out non-finite, dump the first non-finite (layer, row, col, raw bits) per
    # grouped-expert stage. Tracks down whether our fire is the same
    # 0x7FFFFFFF routed-expert data-path garbage the CUDA reporter saw - the thing
    # upstream still cannot reproduce (#879 open; 1,870 R9700 requests) and has asked us
    # for capture data. Since 0.1.43 this is opt-in in the code too: the flags are only
    # allocated with this set to 1, because every audit probe is an extra node in the
    # captured verify graph (~10 per layer) and 0.1.43 measured that cost while removing
    # nodes for +1.6-2.0% decode. Set to "0" (or drop the key) to get upstream's window
    # graph back byte for byte once we have a capture.
    # The GUARD is upstream's now (#1892, on by default, STRATA_NAN_GUARD=0 disables):
    # the poisoned window emits nothing, the caches are dropped and the prompt is read
    # again from token 0, so this only observes - it never changes an answer.
    env.STRATA_KERNEL_AUDIT = "1";
    # 2026-11-20 long-prompt stall: every failure (269-289K-token prompts, three
    # engine builds, two boots) hangs inside a prompt chunk at layers 18-22 with
    # the GPU holding work, the host idle and NO amdgpu error (no ring timeout,
    # no reset, no overdrive failure).  The one kernel that only runs in the
    # failing range is the matrix-core QSA block scorer - it engages above
    # 28,672 tokens ("the matrix-core QSA block scorer is on once a prompt is
    # past 28,672 tokens", STRATA_SELECT_WMMA) - and STRATA_PREFILL_TIMING puts
    # it at 16.3% of prompt GPU time here.  Reverting it is the documented
    # switch (upstream: "STRATA_SELECT_WMMA=0 ... turns it off", first-token KL
    # 0.002 above 30K, so answers barely move); cost is ~5% prompt speed at
    # 98K. This is the causal probe - if the stalls stop, it is that kernel.
    # REFUTED as the cause on 2026-11-20 16:14 (same stall with it off). Left at
    # the default: the matrix-core QSA block scorer on above 28,672 tokens.
    # ALSO REFUTED (16:19): with STRATA_PREFILL_ISSUER=0 there is no
    # strata-issue thread any more, and the request still stalls at 79,491 of a
    # 150K prompt with the GPU at 100% busy / 60 W - so the copy ring is not the
    # owner either. Left at the default (threaded issue on).
    # Safety net while the above is on trial: the default watchdog (60 s) turns a
    # stall that would have finished into a failed turn.  Widen it so a slow
    # chunk completes instead of erroring (the trade: a truly stuck request now
    # holds the single slot for up to 3 minutes).
    env.STRATA_WATCHDOG_S = "180";
    # NOT set, measured here 2026-11-10 (see the STRATA_PF_FUSED_Q50 bullet in the
    # 0.2.12/13 block below for the A/B): enabling the fused Q5_0 prompt kernel is
    # a ~12 % prefill saving on paper and 0.08 s per request in practice on this
    # box, against changing the arithmetic of 33 of our 48 expert layers.
    # 0.1.44 turned on TWO more RDNA4 defaults that apply to us and we deliberately take
    # them (upstream's numbers, not our measurements - so these are the first suspects if an
    # answer changes or a prompt behaves differently after that deploy, and the A/B is one
    # line each way):
    #   * STRATA_HC_Q8 - on by default for gfx1200/gfx1201 (native_dense.cpp:46-70). The
    #     hyper-connection projections are read as Q8_0 instead of BF16: R9700 decode
    #     +2.5..4%, mean KL 0.0003-0.0010, so answers CAN differ in near-ties. For our pack
    #     (repacked with --compat-bf16, so its 195 hc_* tensors are BF16) the engine
    #     requantizes that BF16 copy to Q8_0 at load - a little more load time and arena.
    #     Revert: env.STRATA_HC_Q8 = "0";
    #   * STRATA_GFX12_CHUNK - a bare `--prefill auto` (what engineArgs passes) may now chunk
    #     prompts at 32768 since 0.2.11 (16384 in 0.1.44-0.2.10, 8192 before; the RAM guard steps
    #     32768 -> 16384 -> 8192 when available RAM does not cover the extra slot loan + 6 GiB,
    #     which is the case worth watching here: --resident-budget-gib 55 on 94 GB; watch RAM during
    #     long prompts and the "chunk" lines in strata.log). Upstream on an R9700: IQ3_S 20K +12.1 %,
    #     UD-Q4_K_XL 20K +26 %; the "Known problems" note says chunk-size changes flip a few agent
    #     prompts via near-tie block selection - answers CAN differ from 0.2.10 at those depths.
    #     Revert: env.STRATA_GFX12_CHUNK = "16" (keep 16384) or "0" (8192);
    #     STRATA_GFX12_DEFAULTS = "0" reverts all gfx12 defaults at once.
    #     Same release on gfx12, both fine here: the prompt staging ring grows 96 -> 256/192 slots
    #     (STRATA_GFX12_RING=0 back; upstream: first-token logits and greedy hashes identical), and
    #     the K-quant MMQ prompt kernels turn on for UD-Q4/Q5/Q6_K_XL files (STRATA_MMQ_KQ=0 back) -
    #     our pack is IQ4_XS, an i-quant, whose MMQ prompt path was already built in.
    # What 0.2.12/0.2.13 change on THIS card (verified against 628f7495):
    #   * STRATA_GDN_CHUNKED - NEW in 0.2.12, ON for us: the CHUNKED GDN (gated-delta) SCAN replaces the recurrent
    #     one on the prompt path. 0.2.12 gated it at prompt chunks of 30,000+ tokens (upstream R9700: 32K +6.1 %,
    #     64K +6.7 % - its "R9700 32K prompts +8.6-11.6 %" headline is largely this); 0.2.13 made it the engine's own
    #     default and dropped the gate: generate.cpp:3821-3830 runs apply_gdn_chunked_default(true, all_gfx12) -
    #     "Linux, every visible card gfx12: the chunked GDN scan from the first chunk (was the launcher's
    #     GDN_STACK_GFX12)" - so with our one gfx1201 card EVERY prompt chunk takes it. ⚠️ Do not go looking for
    #     proof in the log or the environment: the engine sets it with setenv(..., 0) in-process, before
    #     apply_arch_defaults, so the "prompt chunks of 30,000+ tokens use the chunked GDN scan" line is
    #     deliberately suppressed (upstream's own comment says so) and /proc/<engine>/environ never shows a
    #     post-exec setenv anyway. A/B is the only check: env.STRATA_GDN_CHUNKED = "0" (or STRATA_GFX12_DEFAULTS="0"
    #     for every gfx12 switch at once). It IS a different kernel, so this is the first suspect for "the model
    #     answered differently after 2026-11-10", at ANY depth - which is itself new: 0.2.11 only differed above
    #     28,672 tokens, via STRATA_SELECT_WMMA, whose banner does print ("the matrix-core QSA block scorer is on
    #     once a prompt is past 28,672 tokens"). STRATA_MMQ_KQ is never read for an i-quant pack.
    #     Measured on this deploy (0.2.13.1, engine 0.1.59.1): 60-78 tok/s decode at ~200K context, expert cache
    #     95-98 % hits, DFlash2 acceptance 74-76 % - against 67.9 tok/s on 0.2.11.
    #   * the 0.2.13 hipBLASLt line ("Windows RX 9070 / R9700: the hipBLASLt table is no longer used
    #     by default", gemm.cu:319) does not touch us - it reads like it does. The table only ever
    #     applies if a tuning/<arch>-hipblaslt-<ver>.txt sits BESIDE the engine binary, and our Nix
    #     build has never installed one (own_tuning_dir() finds nothing), so we have run plain
    #     hipBLAS on every version. Nothing to set; STRATA_HIPBLASLT_TABLE=on would be the first
    #     time this box used a table, and it changes answers' last digits.
    #   * OFF - tried, measured, and deliberately left off (it is written for our exact pack,
    #     so it will keep looking attractive; the numbers below are why it is not worth it):
    #     STRATA_PF_FUSED_Q50 - MEASURED HERE 2026-11-10 and NOT WORTH IT, so it stays unset.
    #     It is written for exactly our pack (moe_fused_iq.cu:1940 "Q5_0 down (UD-IQ4_XS-v31:
    #     33 of 48 layers...)"): with =1 those layers' down projection takes the fused int8
    #     prompt kernel (native_w11_kernel) instead of gather + FP16 dequantize + hipBLASLt
    #     (`d_covered_on(T_Q5_0)`, moe_fused_iq.cu:1967 - on gfx12 the switch alone gates it, no
    #     STRATA_PF_F16 needed). Prompt path only: native_expert_grouped, where the #879 audit
    #     probes sit, is called from verify.cpp:2375 (decode), so this cannot blind the audit.
    #     A/B on this box (cold prompts - a unique nonce line defeats the exact-prefix reuse;
    #     identical prompts per arm; median prompt tok/s): 8.7K 2161 -> 2672 (+24 %), 36K 2671
    #     -> 2804 (+5 %), 109K 3113 -> 3293 (+5.8 %); decode unchanged (55-76 tok/s both arms,
    #     as expected for a prefill-only switch); a deep-needle retrieval probe was correct in
    #     all 9 runs, so no visible quality loss. Upstream's headline (R9700 2K +44 %, 8K +40 %)
    #     is real at 2K-ish depths but not at ours. WHY NOT: this box barely prefills - across
    #     58,154 logged requests the cold-read size is p50 223 / p90 1.9K / p99 34K tokens
    #     (91 % under 4K: the 16 GiB conversation cache and KV reuse eat the rest), so applying
    #     the measured curve to that distribution saves 4,561 s of a 38,402 s prefill lifetime
    #     (11.9 %) = **0.08 s per request on average**, with only 670 requests (1.2 %) saving
    #     more than a second. Two to three minutes of prefill a week is not worth changing the
    #     arithmetic of 33 of 48 layers on every prompt while #879 (a non-finite poison IN the
    #     MoE path) is open and un-reproduced: the kernel mix on the prompt path is exactly what
    #     we want unchanged when comparing a future capture. Upstream keeps it opt-in on RDNA4
    #     for the same class of reason. If it is ever revisited, the A/B is one env line and the
    #     prompts are in `scripts/strata-pf-ab.sh` (it also caught a one-off 246 tok/s cold read
    #     that did NOT reproduce in 3 further runs - ignore single outliers at this depth).
    # Carried over from 0.1.43 and unchanged: STRATA_ROUTE_TAIL_SKIP=7 and the measured PCIe
    # share are still on for gfx12 (we hold ~43% of the experts in the GPU cache, so the skip
    # is active; KL ~0.003-0.006). 0.2.11 additionally stopped having setup write
    # STRATA_ROUTE_TAIL_SKIP=0 for Unsloth files on these cards - never applied to us, this
    # config is Nix-made and the skip has been our engine default since 0.1.43.
    # `STRATA_ROUTE_TAIL_SKIP=0 --pcie-frac 0` is the A/B the
    # maintainer asks for while #879 is open - pin those before reporting a capture.
    # Hang watchdog (#29) work-around, 2026-10-08: ROCr maps paged host
    # allocations through a KFD userptr, and while the kernel reclaims those
    # host pages the GPU's queues get suspended; a restore that keeps
    # returning -EAGAIN leaves them suspended for tens of seconds -> "no
    # progress for 60 s" during long-prompt prefill (we hit it at 49K-186K
    # tokens, with --kv-resident 32768 streaming KV into host RAM). Setting
    # this to 0 makes ROCr use plain mmap/ioctl instead of userptr.
    # Upstream report #750 is two Radeon AI PRO R9700 on ROCm 7.2 - this box
    # (rocm-runtime 7.2.3, clr 7.2.3; the knob string is present in
    # libhsa-runtime64.so.1). Their measurement: same outputs, same median
    # (16.65 s vs 16.63 s), the 29.8 s / 42.2 s outliers gone, solo requests
    # a little slower (3.55 -> 3.69 s). One change at a time: if this does
    # not move it, the next candidate is GPU_PINNED_MIN_XFER_SIZE=1048576
    # (#920). Details: docs/strata-hang.md.
    env.HSA_USERPTR_FOR_PAGED_MEM = "0";
    # GPU leasing (./gpu-mode.nix). serve/server.py runs this shell command
    # before it (re)loads the engine and only proceeds once it exits. Its
    # purpose: if an engine reload ever lands while the sd lease is held
    # (someone started strata.service manually during `gpu-mode sd`), we
    # take the card back decisively before paying the multi-minute reload,
    # so strata and sd-server (./sd-server.nix) never fight over VRAM. On a
    # box in the normal llm mode (or at boot) sd-server is already stopped
    # and the stop is a no-op. (Until 2026-11-06 this stopped sd-gate, the
    # on-demand spawner this replaces; the gate's reverse-direction
    # eviction over POST /v1/unload is gone — gpu-mode owns the switch.)
    before_load = "${pkgs.systemd}/bin/systemctl stop sd-server";
  };

  # finalize: the per-family keys on top of the shared base.
  #
  #   * `drafting` — the key the block above documents — stays with
  #     DFlash2-capable Flash-Next: qwen/gyro/unsloth per drafting.py
  #     SUPPORTED_FAMILIES. The own-path family gets NO drafting key, exactly
  #     like upstream's install_own_path config: its MTP block drafts (the count is
  #     literal in its args), and serve's drafting layer is Qwen3.8-Flash-Next
  #     by design (drafting.supported_model(): "another model: its drafting is
  #     not this choice's business (DeepSeek, Swift, Coder, NVFP4, Qwen3.6...)").
  #     A saved "drafting" for a name that fails the gate falls back to MTP and
  #     reshapes the run line - on the q36 path --mtp is a COUNT, so a reshaped
  #     line is broken. Absent cannot misfire; that is also what setup writes.
  #     The same reasoning covers the Coder (`dflash2 = false`): upstream has
  #     no DFlash2 acceptance numbers for it ("they start the MTP"), and the
  #     shared mtpDir runtime is exactly what drafts it — no key, no reshape,
  #     the engineArgsFor literals run untouched.
  #   * `arch` — serve's family tag (FAMILY_MODEL_NAMES -> /v1/models naming +
  #     the qwen35moe thinking defaults temperature 1.0 / top_p 0.95 / top_k 20
  #     / presence_penalty 1.5, the model_arch card-defaults gate, the #5715
  #     startup context check via own_path_fit). setup.py writes it for
  #     own-path configs; Flash-Next configs have never carried it (serve
  #     infers qwen4exp from the tokenizer), so it stays conditional.
  finalize =
    cfg: mm:
    cfg
    // lib.optionalAttrs (mm.dflash2 or (!(mm.ownPath or false))) {
      drafting = "dflash2";
    }
    // lib.optionalAttrs (mm ? arch) {
      arch = mm.arch;
    }
    # #123: serve reads `reasoning_budget_tokens` as the default thinking cap for
    # every request on this engine (a request's own value wins, 0 turns the cap
    # off).  Only lanes that declare `thinkingBudget` carry it — see the
    # qwen4-35b-a3b entry above.  Without it the only bound is serve's own
    # answer_room rule: budget = max_tokens - min(max(ANSWER_RESERVE_MIN,
    # max_tokens/4), max_tokens/2) = 24000 for the 32000-token requests the agent
    # harnesses send, and that is the ceiling these turns run up against.
    // lib.optionalAttrs (mm ? thinkingBudget) {
      reasoning_budget_tokens = mm.thinkingBudget;
    };

  # The serve configs: primary = config.ai.strataModel in /var/lib/strata
  # (byte-identical to the pre-swap era), one per partner in its own state dir
  # so the engines never share strata.log. Every one goes through the same
  # finalize (runConfigBaseFor mm stateDir) mm path, so no unit's engine line
  # can drift from the primary's by construction.
  runConfig = finalize (runConfigBaseFor m "/var/lib/strata") m;
  partnerConfigs = map (
    p:
    let
      solo = finalize (runConfigBaseFor p.mm p.stateDir) p.mm;
    in
    p
    // {
      inherit solo;
      # Same OWN-PATH / noBatch rule as the primary's configFileBatch below:
      # parallel=1 is the documented explicit-solo form, so strata-batch
      # on|off is a no-op there and cannot crash-loop the lane (see the
      # batch-mode block).
      batch = solo // {
        parallel = if (p.mm.ownPath or false) || (p.mm.noBatch or false) then 1 else 2;
      };
    }
  ) partnerModels;

  # `strata-batch on|off|status` (./strata-batch.sh, installed on PATH) picks
  # between these by writing /var/lib/strata/batch-mode; strataExec below reads
  # it at every service start, so the choice survives reboots AND rebuilds, and
  # `gpu-mode llm` starting strata honors whatever mode is set.
  #
  # Why a toggle and not just parallel=2 always: the engine carves the slot
  # sessions at STARTUP, "before the expert cache is sized, so --expert-cache
  # auto leaves them room" (generate.cpp:6822), and there is no runtime
  # re-allocation — BADM admits a conversation into an already-allocated slot,
  # nothing ever hands VRAM back to the cache when the second stream goes away.
  # So --batch 2 pays 2.34 GiB of the expert cache (measured: 1.17 GiB per
  # slot session at our --kv-resident 32768 + 2 x 85 MiB private DFlash2
  # drafter clones, dflash2.hpp:67) EVEN AT IDLE - cache 24.54 -> 21.99 GiB,
  # 10,742 -> 9,632 slots. What a start in batch mode still does
  # NOT cost a solo request: an alone request never enters a batch window
  # ("Alone ... the solo path (GEN, with drafts: the fastest stream)",
  # server.py:2230), and since 0.2.13.1 slots that DO run carry their own
  # DFlash2 drafts (generate.cpp:6850: an explicit --draft dflash2 + --batch
  # pair turns STRATA_BATCH_DF2 on per card - ours does; STRATA_BATCH_DF2=0
  # opts out). The pinned-RAM side is the one to watch here: with KV streaming
  # each slot's whole-KV cache takes pinned RAM, ~3.3 GiB at our 262144 ctx
  # (was ~4.9 at the 393216 era), and this box has a -cram OOM history.
  # Analysis + measurements:
  # docs/strata-batching.md.
  #
  # OWN-PATH exception (Qwen3.6): `"parallel"` there means serve's own-path
  # batch-slot config (setup.py writes cfg["parallel"], the engine carves slot
  # sessions - own_path_parallel_*), and on THIS card upstream's own measured
  # numbers say do not: "a 32 GB R9700 at 128K: 4 slots left 15 of 256 experts
  # per layer, decode 81 tok/s against ~180" -> own_path_parallel_recommend()
  # returns 0 ("not offered there"). So for an ownPath model the batch2 config
  # carries parallel = 1 ("parallel requests: one at a time", upstream's own
  # explicit-solo form): strata-batch on|off keeps working as a command and
  # the journal still names the chosen config, but a q36 start can never be
  # talked into slots by a stale batch-mode file - the solo line is the only
  # one this card has ever been measured to want.
  configFile = pkgs.writeText "strata-${model}.json" (builtins.toJSON runConfig);
  configFileBatch = pkgs.writeText "strata-${model}-batch2.json" (
    builtins.toJSON (
      runConfig
      // {
        # parallel_args(): must be an int >= 2 (a bool is rejected by name).
        # ownPath: 1 = the explicit one-at-a-time form, see the block above.
        # noBatch: an entry whose engine REFUSES --batch (the looped lane: the
        # fork stops at start on --batch + --loop-adapter) gets the same
        # explicit-solo form, so strata-batch on cannot crash-loop it.
        parallel = if ownPath || (m.noBatch or false) then 1 else 2;
      }
    )
  );

  # Per-partner store configs (solo + the batch toggle's alternative), folded
  # into the exec wrapper so a models-map entry is all a new model needs.

  # Unit entry point: pick the run config per service start from the mode file.
  # Anything but exactly "2" (absent file, garbage, "off") is the solo config,
  # so a broken mode file can never strand the LLM - worst case is today's
  # behaviour. The choice is echoed into the journal. Both engines read the
  # same /var/lib/strata/batch-mode (strata-batch); on an ownPath model the
  # batch2 config is parallel=1, so the toggle simply does nothing there.
  execFor =
    name: solo: batch: port: mm:
    pkgs.writeShellScript "strata-exec-${name}" ''
      mode=$(${pkgs.coreutils}/bin/cat /var/lib/strata/batch-mode 2>/dev/null || echo off)
      cfg=${solo}
      if [ "$mode" = "2" ]; then cfg=${batch}; fi
      echo "strata-exec-${name}: batch-mode=$mode -> ''${cfg##*/}"
      # The serve layer comes from the SAME package as the engine: 0.2.21
      # serve speaks 0.2.21 engine's protocol, 0.2.13.1 serve speaks
      # 0.1.59.1's.  Pairing them per entry is what lets the q36-256k unit run
      # engine 0.1.67 while every Flash-Next unit stays on the pinned build.
      exec ${mm.package or strata}/bin/strata-server --engine strata --config "$cfg" --host 127.0.0.1 --port ${toString port}
    '';
  strataExec = execFor "primary" configFile configFileBatch primaryPort m;
  execForPartner =
    p:
    execFor p.key (pkgs.writeText "strata-${p.key}.json" (
      builtins.toJSON p.solo
    )) (pkgs.writeText "strata-${p.key}-batch2.json" (builtins.toJSON p.batch)) p.port p.mm;

  # The shim's routing table (read at its ExecStart via LLM_ROUTER_CONFIG): the ids
  # clients put in `"model"` are exactly the configs' model_name values, which
  # serve's own /v1/models echoes - so what the shim advertises, the engines
  # confirm. The default entry is first: MODELS[0] is the shim's own
  # boot/default entry. The remaining non-Strata engines from ai.swapEngines
  # (./inkling.nix) — same routing, but `kind` tells the shim to speak
  # llama-server's readiness
  # dialect (/slots) instead of /v1/status. Their ports come from their own
  # modules, so the whole list is asserted distinct: a partner's auto-assigned
  # 8092+N port must never silently collide with a hand-picked swapEngines port
  # (the shim would route one model onto the other's engine). The assert lives
  # INSIDE this lazy binding, never at the module's `in`: forcing config at
  # module-collection time from a top-level assert is an infinite recursion.
  # A VIRTUAL model: a name that means "the card", not an engine. Agents that
  # do not care which competent model they get (subagents, title generators,
  # classification passes, the supervisor's judge calls) can ask for
  # `r9700-current` and never pay a reload: the shim answers with whatever is
  # already resident. If nothing is resident it loads `wake` — the default,
  # the same lane `gpu-mode llm` selects — and only when gpu-mode's lease file
  # says the card is on the llm lease, so a background agent can never
  # take VRAM away from Flux or a game. Full contract: the header of
  # ./llm-router.py. Another virtual name is one more entry here.
  swapAliases = [
    {
      id = "r9700-current";
      wake = defaultModel;
      description = "whatever model is resident on the R9700: never swaps; loads the default lane if nothing is up";
    }
  ];

  swapEngineConfig = e: {
    id = e.id;
    unit = e.unit;
    port = e.port;
    vram_min_mib = e.vramMinMiB;
    kind = e.kind;
    max_ctx = e.maxCtx;
    always = e.always;
  };

  swapConfig =
    let
      allPorts = [
        primaryPort
      ]
      ++ (map (p: p.port) partnerModels)
      ++ (map (e: e.port) config.ai.swapEngines);
      allIds = [
        m.modelName
      ]
      ++ (map (p: p.mm.modelName) partnerModels)
      ++ (map (e: e.id) config.ai.swapEngines)
      # A virtual name must not shadow a real engine: the shim routes by id, so
      # an alias spelled like a lane would be ambiguous.
      ++ (map (a: a.id) swapAliases);
      defaultEntries =
        if defaultSwapEngine == null then [ ] else [ (swapEngineConfig defaultSwapEngine) ];
      otherSwapEngines =
        if config.ai.defaultSwapEngine == null then
          config.ai.swapEngines
        else
          lib.filter (e: e.id != config.ai.defaultSwapEngine) config.ai.swapEngines;
    in
    assert (config.ai.defaultSwapEngine == null || defaultSwapEngine != null);
    assert (lib.all (p: lib.count (q: q == p) allPorts == 1) allPorts);
    # ... and every `model` a client can put in a request resolves to exactly
    # one unit. Two entries over the same GGUF (the fp8/fp4 pair) make this
    # worth asserting: the shim routes by this id, so a duplicate would send
    # half the traffic to whichever unit the table happens to hit first.
    assert (lib.all (i: lib.count (j: j == i) allIds == 1) allIds);
    pkgs.writeText "llm-router.json" (
      builtins.toJSON {
        models =
          defaultEntries
          ++ [
            {
              id = m.modelName;
              unit = "strata";
              port = primaryPort;
              vram_min_mib = vramMinFor m;
              max_ctx = m.context or 0;
            }
          ]
          ++ map (p: {
            id = p.mm.modelName;
            unit = p.unit;
            port = p.port;
            vram_min_mib = vramMinFor p.mm;
            max_ctx = p.mm.context or 0;
          }) partnerConfigs
          ++ map swapEngineConfig otherSwapEngines;
        aliases = swapAliases;
      }
    );

  strataRootLocation = {
    # :8080 is llm-router now (./llm-router.py), not the engine: it
    # advertises both models and swaps the units behind itself on a `model`
    # mismatch. The timeouts below already cover the swap (a switched-to
    # engine may be mid-load when the forwarded request lands).
    proxyPass = "http://127.0.0.1:${toString swapPort}";
    recommendedProxySettings = true;
    proxyWebsockets = true;
    extraConfig = ''
      # First token can take minutes (the engine loads ~70 GB / fills the
      # expert cache); SSE must stream un-buffered.
      proxy_read_timeout 3600s;
      proxy_send_timeout 3600s;
      proxy_buffering off;
      # Image input: a base64 picture in a chat request is ~1.37x the file on
      # disk, and nginx's default body cap is 1 MiB — a phone photo would 413
      # at the proxy before Strata ever saw it. Strata's own cap is 32 MiB
      # (serve/server.py IMAGE_URL_MAX = 32 << 20), so match it.
      client_max_body_size 32m;
    '';
  };
in
{
  # Every Strata engine unit, primary first — the one list gpu-mode must stop
  # when the card leaves the llm lease (./gpu-mode.nix bakes it into the
  # command, ./gpu-mode.sh reads it), so adding a selectable model here needs
  # no gpu-mode edit.
  ai.strataEngineUnits = [
    "strata"
  ]
  ++ map (p: p.unit) partnerConfigs
  ++ map (e: e.unit) (lib.filter (e: !e.always) config.ai.swapEngines);

  # `strata-batch` — two conversations at once on the R9700, on demand.
  # Solo is the default (boot, no mode file); see ./strata-batch.sh for the
  # trade and the strataExec comment above for what a batch start costs.
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "strata-batch" ''
      export PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.curl
          pkgs.gnugrep
          pkgs.gnused
          pkgs.systemd
        ]
      }:/run/setuid-programs
      exec ${pkgs.bash}/bin/bash ${./strata-batch.sh} "$@"
    '')
  ];

  # The swap partners: one unit per selectable model other than the primary,
  # on 127.0.0.1:8092+, each in its own state dir, and deliberately NO
  # wantedBy — only llm-router starts them (on a `model` mismatch), exactly
  # like sd-server is gpu-mode-only. That keeps the boot story unchanged (a
  # reboot always restores ai.strataModel) and makes `systemctl status
  # strata-<key>` the whole audit trail of the last swap to that model. The
  # same strataExec batch-mode logic applies; on an ownPath entry the batch2
  # config is parallel=1, a documented no-op.
  #
  # Shipped as an inline module, and imported, because a plain
  # `systemd.services = <attrs>` assignment and the `systemd.services.strata`
  # / `.llm-router` PATHS below cannot coexist in one attrset literal in
  # either order (Nix calls that a duplicate `systemd.services`), and rooting
  # the generated block at `config.` would force this whole module under an
  # explicit `config` — a 200-line re-indent for nothing. An inline module is
  # ordinary option definitions merged as usual (the generated names are
  # strata-<key>, never plain strata, so they never collide with those two),
  # and as a closure it sees the `let` above (partnerConfigs, execForPartner)
  # without threading.
  imports = [
    (
      { ... }:
      {
        systemd.services = lib.listToAttrs (
          map (
            p:
            lib.nameValuePair p.unit {
              description = "Strata swap model (${p.key}: ${p.mm.modelName})";
              after = [ "network.target" ];
              unitConfig.ConditionPathExists =
                p.mm.preconditions or [
                  "${p.mm.packDir}/index.txt"
                  (p.mm.mmproj or mmprojDefault)
                ];
              serviceConfig = {
                ExecStart = execForPartner p;
                StateDirectory = "strata-${p.key}";
                Restart = "on-failure";
                RestartSec = 10;
                LimitCORE = "0";
                TimeoutStartSec = "infinity";
                TimeoutStopSec = 120;
              };
            }
          ) partnerConfigs
        );
      }
    )
  ];

  systemd.services.strata = {
    description = "Strata (Qwen3.8-Flash-Next across GPU VRAM, RAM and CPU)";
    after = [ "network.target" ];
    # Swap-only, like the partners: NO wantedBy, so nothing loads at boot.
    # llm-router starts it on a `model` mismatch; gpu-mode llm starts it
    # explicitly. The boot default is "nothing loaded" — the first request
    # pays the model load.
    # Don't crash-loop before the hand-run model prep has produced a pack.
    # The mmproj is a second such precondition: with a `vision` section the
    # serve layer starts the encoder BEFORE the engine and a missing file takes
    # the whole service down (Restart=on-failure would loop), so the guard
    # covers it too — the unit then stays inactive instead of flapping.
    # An ownPath entry names its own set (models.*.preconditions): the single
    # GGUF + its mmproj + the tokenizer pack, where a Flash-Next pack's
    # index.txt would be — the q36 engine reads the GGUF itself, so its files
    # ARE the pack.
    unitConfig.ConditionPathExists =
      m.preconditions or [
        "${m.packDir}/index.txt"
        mmproj
      ];

    serviceConfig = {
      # strataExec above: picks solo vs batch run config from
      # /var/lib/strata/batch-mode at every start (strata-batch, ./strata-batch.sh).
      # Serves on 127.0.0.1:8091 — the public face is llm-router on :8080.
      ExecStart = strataExec;
      # The engine log (config "log") is written here; StateDirectory creates it.
      StateDirectory = "strata";
      Restart = "on-failure";
      RestartSec = 10;
      # No core dumps. The engine's hang watchdog (#29) SIGABRTs itself, and
      # each dump was 32 GB of model weights + KV on "/" (81 G free) - and
      # useless: bin/strata is stripped with no build-id, so there is nothing
      # to symbolize, and all 41 threads sit in libc syscall stubs waiting on
      # the GPU. The journal line names the stall (layer + token) instead.
      # Full write-up: docs/strata-hang.md.
      LimitCORE = "0";
      # Loading the model is a multi-minute, tens-of-GB operation.
      TimeoutStartSec = "infinity";
      TimeoutStopSec = 120;
    };
  };

  # llm-router — the model-selecting front (Rust port in crates/llm-router/,
  # ported line-for-line from ./llm-router.py, which stays as the legacy
  # reference: advertise all, exact-match routing, swap-with-rollback, never
  # start onto an off-lease card). Runs as ROOT, unlike the DynamicUser
  # shims: its job is systemctl stop/start of the engine units, which needs
  # PID-1 privileges; it is loopback-only, and the engines behind it keep
  # their own user + Host allow-list.
  systemd.services."llm-router" = {
    description = "LLM router (all models on :8080, R9700 swaps and always-on GPU lanes)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # No wants = [ "strata.service" ]: the shim must not pull the engine in
    # at boot. Nothing loads until a request names a model (or gpu-mode llm).
    environment.LLM_ROUTER_CONFIG = toString swapConfig;
    # Liveness completions (answer budget <= 4 tokens AND <= 1024 chars of
    # message text) are answered by the LIVE engine instead of reloading a
    # model for one token; a swap waits up to 180 s for an in-flight request to
    # finish, then answers a 409 "busy" without stopping anything. Both are
    # defaults in crates/llm-router/src/params.rs (née ./llm-router.py) —
    # kept here so the behaviour is visible where the unit is declared.
    environment.LLM_ROUTER_PROBE_MAX_TOKENS = "4";
    environment.LLM_ROUTER_PROBE_MAX_CHARS = "1024";
    environment.LLM_ROUTER_DRAIN_SECS = "180";
    # The virtual model's wake guard: ./gpu-mode.sh writes this file on every
    # lease switch, and the shim loads a model for `r9700-current` only while it
    # says "llm" (absent = boot = llm). Same default as the script's own.
    environment.LLM_ROUTER_LEASE_FILE = "/var/lib/gpu-mode/lease";
    # Generated-content capture: one JSONL record per generation request at
    # request end (rotation: .1 at 64 MiB, one generation kept). Exists for
    # the 2026-12-30 breadchonk-nano compaction incident — four attempts hit
    # finish=length at the 32,768-token cap and the looping text was nowhere
    # on disk. Bodies are capped at 32 MiB per response (body_truncated).
    environment.LLM_ROUTER_CONTENT_LOG = "/var/log/llm-router/content.jsonl";
    path = [
      pkgs.coreutils
      pkgs.rocmPackages.amdsmi
      pkgs.systemd
    ];
    serviceConfig = {
      ExecStart = "${llmRouter}/bin/llm-router";
      Restart = "always";
      RestartSec = 2;
      LogsDirectory = [ "llm-router" ];
    };
  };

  services.nginx.virtualHosts = {
    # ---- IP vhost: Strata at the root (the location llama-swap used). ----

    "192.168.49.50".locations = {
      "/" = strataRootLocation;
    };

    # ---- Public subdomain ----

    "strata.ai.chrisdell.info" = {
      useACMEHost = "ai.chrisdell.info";
      forceSSL = true;
      locations."/" = strataRootLocation;
    };
  };
}
