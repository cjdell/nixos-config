{
  config,
  lib,
  pkgs,
  ...
}:

# Inkling-2-Mini on the R9700 — the STRATA swap lane.
#
# Thinking Machines' Inkling 2 Mini (released 2026-11-20, Apache 2.0): 26.4B
# MoE / 3.4B active (5.4B effective — layers 6-17 of 24 run THREE times with
# shared weights, so 48 layer-visits per token), 8 of 128 experts per layer,
# hybrid local/global attention (4 global layers of 24, sliding window 1024
# for the rest), natively multimodal. The GGML arch is `inkling2_loop`.
#
# WHY STRATA NOW (this changed 2026-11-22/24 — the lane used to be llama.cpp
# because Strata could not run this arch at all): Strata 0.2.19 shipped
# `strata-inkling`, a dedicated shape engine for exactly this model
# (engine/src/inkling2 + a first-class HIP backend listing gfx1200/gfx1201),
# with native DSpark drafting (the thing llama.cpp still lacks — mainline PR
# ggml-org/llama.cpp#32218 open), 1..64 continuous batching, and direct
# GGUF_RAW loading of the Unsloth file already on disk (both GGUF layouts
# accepted since 0.2.21). 0.2.23 (2026-11-27, inkling engine 0.1.70) is what
# we run since 2026-11-28: upstream's own R9700 table doubles decode on this
# card (72.6-72.9 -> 136.7-150.2 tok/s, SQ-20 v2, DFlash 2 on by default for
# RDNA2/3/4 + R9700, fast mode on by default for the R9700 — answers can
# shift slightly, `STRATA_INK_SM120=0` off), plus the 16 KiB "v2" model
# files, #7226 keeping slots under --parallel 2, and no shutdown hang.
# Reference points: upstream's own R9700 row (SQ-10): 99-106 t/s decode, 3,982 t/s prefill;
# the community RDNA4 benchmark bundled in that tree (RX 9070 XT 16 GB,
# SQ-10, 0.2.20): 62 t/s short / 44 t/s at 16K depth, 2.3K t/s prefill,
# 13.2 GiB VRAM — versus this card's llama.cpp lane at 33-36 t/s decode and
# 551 t/s on a live 53.6K prefill (see git history of this file, the
# 2026-11-23 measurements).
#
# WHY A SEPARATE BLEEDING-EDGE BUILD AND NOT A BUMP OF ./strata.nix: our own
# upstream issue #6420 — the layers 18-22 prefill spin that forced the revert
# to 0.2.13.1 (docs/strata-prefill-stall-2026-11-20.md) — was closed
# 2026-11-26 by the FORMAT bot as housekeeping, NOT fixed (bring it back with
# /reopen once the title/form passes). Nothing in the 0.2.18..0.2.23 notes
# touches that class, so the Flash-Next engine stays pinned and only
# strata-inkling moves: separate binary, separate serve instance. Flip
# ./strata.nix's pin after a Flash-Next-on-0.1.7x retest of #6420 says so.
#
# HOW IT JOINS THE SWAP: unchanged from the llama era — ai.swapEngines entry,
# id `inkling-2-mini-ud-q4_k_xl` on :8094, and strata-swap routes by `model`
# (drain -> stop live -> wait VRAM -> start this unit -> wait /v1/status
# loaded:true -> forward). kind now defaults to "strata": the 0.2.23 serve
# layer answers /v1-status style exactly like the main lane (loaded,
# activity.in_flight), so the shim needs nothing special and gpu-mode's
# lease list (ai.strataEngineUnits) is unchanged — same unit name.
#
# THE FILES: the GGUF stays where scripts/fetch-inkling-2-mini.sh put it
# (Mainline_Support layout, = Strata's ALT_GGUF pin, so both engines read
# the same bytes). scripts/fetch-inkling-strata.sh adds the strata-side
# companions, size+sha pinned to v0.2.23's inkling_family.py: tokenizer.json
# + chat_template.jinja (serve's chat dialect — the unit's ExecStartPre
# turns them into tokenizer/vocab.json once via the package's
# tools/inkling_tokenizer.py), Inkling-2-Mini-Vision-v2.strata (the engine
# reads images ONLY from this shard — the mmproj-F16.gguf beside the GGUF is
# llama.cpp's projector and stays that way), and dflash2.safetensors, the
# DFlash 2 sidecar the engine finds BESIDE the model
# (inkling_family.dflash2_sidecar; ours is Strata's pre-quantized "mix",
# 551,600,700 B). The DSpark-era files (mtp.safetensors, Unsloth's Q8_0
# dspark gguf) are recognised legacy: nothing on this lane reads them.
# ConditionPath-
# Exists keeps the unit down until the fetch ran, as everywhere here.
#
# RUN LINE = what `strata launch` writes for this build (adopt.py) + the
# community RDNA4 bench's shape: --native <SQv2-20 pack> --max-context
# 163840 --kv fp8 (HIP supports fp16/fp8 only) --chunk 512 --vision
# <Vision-v2>; serve itself adds `--draft dflash2 --draft-beam 1
# --draft-adapt` when dflash2.safetensors sits beside the model
# (inkling_kind.drafter_args; beam 1 = one linear chain, upstream's
# measured equal-to-tree pick; --draft-adapt turns drafting off for 40
# steps per request when its measured gain falls below 0.93). With the
# SQ-20 pack the fit table puts all expert bodies + trunk on the card
# (~18 GiB) — no --vram-experts-gb/--ram-experts-gb override, the planner on
# a 32 GiB card has nothing to spill (the 9070 XT bench NEEDED them on
# 16 GiB; we do not). Drafting is pinned "dflash2" instead of the "auto"
# default: "auto" runs a ~3 min measured probe (1.10x gain gate) at the
# first start of a placement, and we want the deterministic thing here.
#
# A/B against the old llama lane without reverting the unit (stop this unit
# first — two ~17 GB models do not share 32 GB; and grep pgrep for a second
# llama-server/strata before believing any GTT number, AGENTS.md): the old
# run line is in this file's git history (llamaCppPkgs.rocm, -b 1024 -ub 512,
# q8_0 KV, 33-36 t/s decode / 551 t/s live 53.6K prefill, 2026-11-23).

let
  strataInkling = pkgs.callPackage ./strata-inkling-package.nix { };
  # The serve layer with our monitor fixes (./inkling-metrics.diff): prefill
  # progress per slot + before the first engine line, and the request table's
  # decode rate (it read "-" for every request on this lane).  A copy of the
  # share tree with the diff applied and bin/strata-server re-pointed at it -
  # the engine binary is the package's, so this costs a file copy rather than
  # a HIP rebuild.  See ./strata-inkling-serve.nix.
  serve = pkgs.callPackage ./strata-inkling-serve.nix { inherit strataInkling; };
  # The same store-built ROCm 10.0.0 runtime ./strata.nix puts first in
  # LD_LIBRARY_PATH (its header explains why it is not nixpkgs'). Verify a
  # boot with: sudo cat /proc/$(pgrep -f 'strata-inkling --serve')/maps | grep -c rocm10
  rocm10 = pkgs.callPackage ./rocm10-runtime.nix { };

  models = "/home/cjdell/Models/Inkling-2-Mini-GGUF";
  # Strata's NATIVE pack, not the Unsloth GGUF, from 2026-11-24 23:05 — the
  # depth wedges are a headroom problem and the GGUF is what consumed the
  # headroom.  Shape of every wedge on the GGUF (three in one evening, all at
  # 107-122K prompt length, one slot and two slots alike): the read finishes
  # (`reading the prompt: 107,605 of 107,605 tokens`), no first token follows
  # for 230-300 s, GPU pinned at 100 % GFX / 145 W / umc 27 % with the engine
  # reporting 4 threads and ONE core at 104 % CPU, while `vram` reads ~22.8 GiB
  # used / ~9.7 GiB free and GTT is at noise.  What makes it a headroom problem
  # is the arena:
  #   expert arena budget 26.00 GiB -> 25.64 GiB      (restart 1)
  #   expert arena budget 26.60 GiB -> 26.23 GiB      (restart 2)
  #   expert arena budget 26.90 GiB -> 26.53 GiB      (restart 3)
  # `--info` on the GGUF says build=GGUF-NVFP4 and the engine's log says
  # "native lossless GGUF_RAW GPU kernels active for 512/3072 experts (zero
  # S_K transcode)" — the engine expands a 17.63 GB GGUF into a 26.5 GiB arena,
  # leaving ~4 GiB of a 31.86 GiB card for K/V plus the depth-proportional
  # prefill scratch.  fp8 K/V bought reuse back at 118K (reused 118,162;
  # prefill 6,067 ms vs 157,253 ms) and the lane still wedged.
  #
  # These are the engine's own packs, and they are what every published Inkling
  # number is measured on.  SQ-20 (18.02 GiB) is upstream's "matched the
  # original exactly in every test" pick — 0.00000 KL, 100 % top-1 — and on a
  # 24 GiB card it already runs entirely in VRAM, so on this 32 GiB card it
  # leaves ~12 GiB for K/V + scratch against the GGUF's ~4 GiB.  Since
  # 2026-11-28 we run the 0.2.23 RE-LAYOUT, SQv2-20 (same weights, 16 KiB
  # aligned, 19,374,768,128 B; the 0.2.22-era Inkling-2-Mini-SQ-20.strata
  # stays on disk as recognised legacy until deleted).  SQ-10
  # (9.75 GiB, 92.35 % top-1) is the pack upstream's own R9700 row was measured
  # with (99.0-106.5 t/s decode, 3,982 t/s prompt) and the fallback if SQ-20
  # still wedges: it maximises headroom at a real quality cost.  SQ-15
  # (13.36 GiB, 96.68 %) sits between them.  Files: scripts/fetch-inkling-strata.sh.
  #
  # REVERT to the GGUF in one line: "${models}/Inkling-2-Mini-UD-Q4_K_XL.gguf"
  # (still on disk; it is the llama.cpp lane's model too).
  model = "${models}/Inkling-2-Mini-SQv2-20.strata";
  vision = "${models}/Inkling-2-Mini-Vision-v2.strata";
  # The DFlash 2 sidecar: NOT a run-config arg — serve finds it BESIDE the
  # model (inkling_family.dflash2_sidecar) and adds `--draft dflash2` to the
  # engine itself. It is in ConditionPathExists so a lane that is supposed to
  # draft cannot silently start without its drafter. The DSpark-era files
  # (mtp.safetensors, Unsloth's dspark Q8_0) are recognised legacy; the
  # 0.2.23 lane reads neither.
  dflash2 = "${models}/dflash2.safetensors";
  tokenizerDir = "${models}/tokenizer";
  share = "${serve}/share/strata";
  port = 8094; # engine slots: 8091 strata, 8092 coder, 8093 q36, 8094 inkling
  alias = "inkling-2-mini-ud-q4_k_xl";

  # argv: <out_dir> <tokenizer.json> <chat_template.jinja>. A file rather
  # than an inline `-c` so the ExecStartPre line stays one shell word of
  # Nix-interpolated paths (see the ExecStartPre comment below).
  tokenizerScript = pkgs.writeText "inkling-tokenizer.py" ''
    import sys
    sys.path.insert(0, ${builtins.toJSON share} + "/tools")
    import inkling_tokenizer
    out, tj, ct = sys.argv[1:4]
    print(inkling_tokenizer.convert_files(tj, ct, out))
  '';

  # What adopt.py's inkling branch writes for a GGUF build, by hand, plus the
  # conversation-parking contract (see inkling-conversation-park.diff).
  runConfig = pkgs.writeText "strata-inkling.json" (
    builtins.toJSON {
      exe = "${strataInkling}/bin/strata-inkling";
      backend = "hip";
      arch = "inkling2_loop"; # serve routes the whole Inkling dialect by this (serve/inkling_kind.py)
      cwd = share;
      args = [
        "--native"
        model
        "--max-context"
        # 160K.  Measured on this card 2026-11-24 (fp16 KV, chunk 2048,
        # DSpark off), from live VRAM between two depths - not from an estimate:
        #   model + arena, no K/V      18,623 MiB
        #   a 20,394-token chat        22,084 MiB
        #   119,350 + 20,457 held      29,582 MiB
        # marginal cost = (29,582-22,084)/(119,350-20,394) = 0.0758 MiB/token
        # (~78 KB).  So 147456 needs 29,800 MiB and left 2.8 GiB idle - the
        # "3 GB on the table".  163840 needs 12,419 MiB of K/V -> ~31.0 GiB
        # used, ~1.6 GiB spare, which is the headroom the prefill scratch
        # wants.  176K would leave ~600 MiB (too tight); 200K+ needs the
        # smaller SQ-10 pack (10.5 GB) or parking on, since 32,624 MiB total
        # minus 18,623 of weights is ~165K tokens of K/V in all.
        "163840"
        # FP8 K/V, switched from fp16 on 2026-11-24 22:00 (see the measurements below: fp16 is the faster format at
        # depth, and that is not why it was dropped).  fp16 at 116K leaves the card with nothing for the prefill
        # scratch: arena 25.64 GiB + K/V ~31.5-31.9 GB of 32.6 GB, so the depth-proportional scratch went to
        # host-mapped memory - measured GTT 5,296 MiB at 111K against 95 MiB at 20K - and a spilled scratch is not
        # retained between turns, which killed prefix reuse outright: `reused: 0`, prefill 128,783 ms on EVERY turn
        # of a 116K conversation (the 99K turns just before it were `reused ~99.9%`, prefill 700-1,700 ms).  22 t/s
        # decode with a working cache beats 32 t/s behind a two-minute cold read, and fp8 halves K/V (~2 GB back at
        # 116K).  REVERT THIS if depth decode matters more than reuse for the session in hand: `"fp8"` -> `"fp16"`.
        # Original fp16 rationale (measured 2026-11-24 on this card, --bench, gen 128): fp8 is a shallow-depth trick
        # and a depth penalty - at a 512-token prompt it is faster (95.1 vs 53.2 t/s) but from ~4K it loses, and by
        # the depth a real agent session sits at it is ~35% slower:
        #   @32768: fp8 37.8  fp16 48.5
        #   @65536: fp8 23.0  fp16 40.3
        #   @98304: fp8 22.6  fp16 34.6
        "--kv"
        "fp8"
        # CHUNK 512, from 2048 on 2026-11-25 00:05 — the one variable that matches the wedge's shape.  The
        # engine stalls on EXACTLY one chunk (`reading the prompt: 2,048 of 81,042 tokens, 198 s so far`), then
        # "reads" the remaining 79,000 in 10 s (7,900 t/s — it skipped them) and then produces no first token for
        # 300 s with GPU 100 % / 119 W / umc 10 % and two engine threads in R.  With `--chunk 2048` the SWA ring is
        # sized to exactly `window 1024 + chunk 2048 = 3,072` positions ("SWA KV ring 3072 positions (window 1024,
        # forward_batch span cap 2048)"), i.e. the forward-batch span EQUALS the ring's window term; 512 puts the
        # span below the 1024 window instead.  Cost, measured earlier on this card (8K prompt): 512 -> 874 t/s,
        # 1024 -> 1137, 2048 -> 1348, 4096 -> 1346 (plateau); at 32K: 1024 -> 1219 vs 738 at 512; at 65K: 1083 vs
        # 640.  So this is ~40 % of the prefill rate at depth, spent to find out whether the chunk boundary is the
        # bug — revert to `"2048"` if it is not.
        "--chunk"
        "512"
        "--vision"
        vision
        # NO drafter arg here: 0.2.23's serve adds `--draft dflash2
        # --draft-beam 1 --draft-adapt` itself when the sidecar is beside the
        # model (inkling_kind.drafter_args), and passes `--draft off` when it
        # is not. An old `--dspark <file>` line still starts (fit_dspark), but
        # the DSpark path is gone from the lineup.
      ];
      tokenizer = tokenizerDir;
      model_name = alias;
      log = "/var/lib/inkling/inkling.log";
      lib_dirs = [ "${rocm10}/lib" ];
      # Same shim path as the main lane: forwarded agent traffic keeps the
      # public Host header, so the serve DNS-rebinding guard needs the names.
      allowed_hosts = [
        "strata.ai.chrisdell.info"
        "llama.ai.chrisdell.info"
        "llm.ai.chrisdell.info"
      ];
      # DRAFTING ON as dflash2, from 2026-11-28 (0.2.23): DFlash 2 replaced
      # DSpark as the ONLY Inkling drafter (owner decision 2026-11-26), and
      # the R9700 2x decode claim in the release notes IS this drafter on
      # this card (72.6-72.9 -> 136.7-150.2 tok/s). The old DSpark-off
      # rationale is kept in git history at c3befbcf: DSpark was never A/B'd
      # cleanly (the 0.2-11 tok/s readings were ORPHAN ENGINES holding the
      # card, see ExecStopPost, not the drafter) and its documented upside
      # was only +2-2.5 % — a different drafter, a different story. If a
      # wedge hunt needs drafting off, `drafting = "off"` is the one-line
      # revert (or just move dflash2.safetensors away — serve then starts
      # `--draft off`). Beam/adapt ride inkling_kind's defaults (chain +
      # adaptive); cfg keys "draft_beam"/"draft_adapt" override per engine.
      drafting = "dflash2";
      # ONE slot, from 2026-11-24 22:30: the second slot is the only thing that has produced every stall on this
      # lane, and this box runs ONE conversation.  The failures, all measured here in the last two hours, are one
      # shape: a second ~110-120K context resident beside the live one - 218-232K tokens of K/V against a 163,840
      # pool - so the LIVE request cannot hold its own K/V, nobody makes progress, and the GPU spins at 100 % /
      # 118-166 W (0.2 tok/s decode, or a read that finishes and never emits a first token for 300 s).  The second
      # copy was never a second chat in any capture: the route trace showed the same conversation's PREVIOUS TURN
      # held in the other slot (e.g. `slots held [115931, 0], prefix per slot [115780, 0]`).  Engine-side parking
      # (our inkling-conversation-park.diff) was supposed to hand that idle slot's K/V back and never fired - zero
      # `[ink-ckpt] parked slot` lines in a full evening - so the slot just sat on the pool.  The 0.2.23 bump
      # DROPPED that patch (see strata-inkling-package.nix: inert at parallel=1, upstream now owns the problem -
      # #7226 "with --parallel 2, two long Inkling chats keep their slots").
      #
      # What this costs: a title/probe call that continues nothing now overwrites the agent's cached conversation
      # (upstream's complaint: "a side request (20 tokens) replaced the cached chat (78361 tokens)"), so the turn
      # after one pays a cold read (~150 s at 110K) instead of reusing.  That is the deliberate trade: one cold read
      # per side call is cheaper than a dead lane, and at this depth reuse of the main conversation is the only
      # thing that makes turns fast (`reused ≈ 122K`, prefill ~1 s, with fp8 K/V).
      #
      # REVERT to 2 only after a soak of 0.2.23 upstream-#7226 behaviour on this card (the park that used to be
      # our defence is gone, see above), or the 2026-11-24 stalls come straight back.  `parallel = 2` was chosen
      # for cache separation, not throughput.
      parallel = 1;
      env = {
        HIP_VISIBLE_DEVICES = "0"; # only the R9700 is HIP-visible (gfx803 is out of ROCm)
        # STRATA_INK_PARK is gone with the park patch it belonged to (see the
        # parallel=1 note above and strata-inkling-package.nix; both restorable
        # from c3befbcf). Nothing else here: fast mode is ON by default for the
        # R9700 in 0.2.23 and upstream's 2x decode table was measured with it
        # ON - `STRATA_INK_SM120 = "0"` is the documented switch if an answer
        # comparison ever needs the exact-old path.
      };
      before_load = "${pkgs.systemd}/bin/systemctl stop sd-server";
    }
  );
in
{
  # strata-swap routing entry (consumed in ./strata.nix's swapConfig). The
  # kind is now the default "strata": this lane's serve layer answers
  # /v1/status loaded/in_flight like the main lane.
  ai.swapEngines = [
    {
      id = alias;
      unit = "inkling-2-mini";
      port = port;
      vramMinMiB = 25000; # after the strata stop: experts+trunk+KV+drafter want ~23 GiB free
      # (NOT raised to cover the "expert arena 25.54 -> 24.84 GiB: only 27.75 GiB free" line - that is the engine's
      # own trunk+vision+drafter already resident when it sizes the arena, not another program: with the card
      # completely idle, amd-smi read 32,567 MiB free and the engine still reported the same 27.75 GiB
      # (measured 2026-11-24).  The arena is 24.84 GiB in normal operation.)
    }
  ];

  systemd.services."inkling-2-mini" = {
    description = "Strata strata-inkling 0.2.23 server (Inkling-2-Mini SQv2-20 pack, DFlash 2) on the R9700 — strata-swap lane";
    documentation = [
      "https://huggingface.co/strata-engine/Inkling-2-Mini-Strata"
      "https://github.com/Niko1221/Strata/releases/tag/v0.2.23"
    ];
    after = [ "network.target" ];
    # The serve layer's own routing trace (`_inkling_route`: prompt length, each slot's held tokens, busy flags and the
    # prefix match per slot) - the line that names WHY a request took the slot it took, without which every
    # wrong-slot/cold-reread report has to be guessed from /slots afterwards.
    environment = {
      STRATA_DEBUG = "1";
    };
    # Swap-only, like the strata partners: strata-swap starts it when a
    # request names it; NO wantedBy, so the boot default stays Strata.
    # Runs as root because /home/cjdell is 700 (the llama-log-viewer reason).

    unitConfig.ConditionPathExists = [
      model
      vision
      dflash2
      "${models}/tokenizer.json"
      "${models}/chat_template.jinja"
    ];

    serviceConfig = {
      # Turn the pinned tokenizer.json + chat_template.jinja into the
      # tokenizer/vocab.json dir (what serve and adopt.py check), once.
      # tools/inkling_tokenizer.py imports stdlib only on this path.
      #
      # The paths go in as argv, not interpolated into a `bash -c '...'`:
      # inside a Nix indented string `'''` writes TWO quotes, so the inline
      # form produced `bash -c ''` plus three loose lines, which systemd
      # rejected ("Missing '=', ignoring line") and silently dropped — the
      # tokenizer step then never ran on a fresh model directory.
      ExecStartPre = pkgs.writeShellScript "inkling-tokenizer" ''
        set -eu
        test -e ${tokenizerDir}/vocab.json && exit 0
        exec ${pkgs.python3}/bin/python3 -B ${tokenizerScript} \
          ${tokenizerDir} ${models}/tokenizer.json ${models}/chat_template.jinja
      '';
      StateDirectory = "inkling";
      ExecStart = ''
        ${serve}/bin/strata-server --engine strata --config ${runConfig} \
          --host 127.0.0.1 --port ${toString port}
      '';
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 120;
      # A stop/restart has left the ENGINE behind: systemd reported the unit
      # "Deactivated successfully" while strata-inkling --serve kept its
      # 20+ GiB, so the next engine started with no room, its experts went to
      # host RAM and decode collapsed to 0.2-11 tok/s (2026-11-24: two orphan
      # engines plus a stray bench held 31.9 of 32.6 GiB with 700 MiB free,
      # which read exactly like a broken drafter and cost a day of chasing).
      # The pattern names the FULL deployed argv (bin/ + the model path) on
      # purpose: a short one like 'strata-inkling --serve' also matches an
      # operator's `pgrep -af ...`/`grep` line, and the first version of this
      # killed the shell that ran the stop.  The `-` ignores "no match".
      ExecStopPost = "-${pkgs.procps}/bin/pkill -f 'bin/strata-inkling --serve --native /home/cjdell/Models/Inkling-2-Mini-GGUF'";
      # Engine watchdog aborts (#29) used to dump 32 GB cores on / here.
      LimitCORE = 0;
    };
  };
}
