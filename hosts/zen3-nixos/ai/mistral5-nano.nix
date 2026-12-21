{
  config,
  lib,
  pkgs,
  llamaCppPkgs,
  ...
}:

# Mistral 5 Nano (NemoChonk) on the R9700 — the llama.cpp swap lane.
#
# Mistral 5 Nano Preview (mistralai/NemoChonk-Nano-95B-A7B-Preview, released
# 2026-12-17 under the Mistral Ecosystem Open-Weight 5 licence, jointly
# pretrained with NVIDIA): 95.2B-total / 6.7B-active MoE with 512 routed
# experts (top-10 + 1 shared) released natively in MXFP4, 40 blocks of GDP
# linear attention mixed with DSA sparse attention (top-2048 positions, ONE
# 256-dim KV head), 1M native context, text+image, MTP head.
#
# WHY IT FITS HERE AT ALL: the shape is our shape — 512-expert MoE whose
# ~45 GiB of MXFP4 experts stream from system RAM while the card caches the
# rest, exactly the pattern the Strata Flash-Next lane already runs. The same
# 4-bits-where-it-counts file decodes ~30 tok/s on a 16 GB card + 64 GB RAM
# (community, llama.cpp Vulkan) and 31.5 tok/s / ~690 tok/s prefill on an
# R9700 pair with ~20 GiB resident in RAM — on this single 32 GiB card
# llama.cpp's `fit` fills the card and spills the deepest expert layers to
# RAM. One KV head makes context nearly free: 128K costs ~1.5 GB of KV.
#
# WHY STRATA CANNOT RUN IT (yet): the `mistral5`/NemoChonk GGML arch matches
# no Strata family — support landed in mainline llama.cpp only on 2026-12-17
# (PR #35028, commit 80ca635) with the built-in MTP follow-up on 2026-12-18
# (#35052), and no tagged llama.cpp release carried it as of 2026-12-18. So
# this is a `kind = "llama"` swap engine like the old Inkling lane and
# ./qwen27b.nix: the shim's /slots dialect decides when it is loaded.
#
# THE FLAKE PIN GATE, CLEARED 2026-12-21: this lane originally staged against
# a llama-cpp pin from 2026-11-23 — BEFORE #35028 — and the load died with
# "unknown model architecture: 'nemochonk'". The input is now pinned to
# KI3P/llama.cpp 36f1f5f (master + unmerged PR #35314, see flake.nix note).
# WHY THE PR AND NOT PLAIN MASTER (live, 2026-12-21): short chats decode fine
# on plain master, but every agent-shaped request (>~1.3K prompt tokens)
# degenerated into a token loop (`$opencode` garbage for 31,945 tokens before
# the client gave up; needle retrieval failed at 2.5K/7K/24K). That is
# llama.cpp #35129 on this exact GPU: NemoChonk's hyper-connection mul_mats
# (K=1..3, N=3072*ubatch) fall to rocBLAS, which silently miscomputes GEMMs
# with >65535 grid blocks on gfx1201 (ROCm/rocm-libraries #14983) — corrupted
# prefill means the model cannot read its own context. #35314 routes those
# shapes to a dedicated small-K kernel (and ROCm prefill is ~2.5x faster as a
# side effect). Revert the pin to ggml-org master once #35314 merges.
#
# THE FILES: scripts/fetch-mistral5-nano.sh pins repo REV + size + sha256 to
# /models-nvme/Mistral-5-Nano-GGUF. `UD-Q4_K_XL` keeps Mistral's MXFP4 experts
# losslessly (98 % of the weights; the rest Q8_0) — UD-Q8_K_XL would save
# nothing on the experts, and the -00002-of-00002 shard MUST sit beside shard
# 1 (ConditionPathExists guards both). Two optional files are fetched but NOT
# in the run line: `mmproj-F16.gguf` (vision: costs ~3.1 GiB of VRAM that
# otherwise holds experts, ~1.4 tok/s measured) and
# `mtp-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf` (`--spec-type draft-mtp`:
# the community R9700+RAM rig measured it SLOWER than no drafting, 19.4-23.0
# vs 23.5 tok/s — keep it as a CUDA-style A/B file, not the default).
#
# THE RUN LINE: model card sampling (temperature 1.0, top-p 1.0, min-p
# 0.005 — the same settings for every reasoning effort), `--jinja` for the
# official chat template (Unsloth measured stock ggml parsing 292/301
# reference conversations; #35028 fixed the tool-call parsing on mainline —
# re-verify tool round-trips in an agent harness before trusting it), and
# `-ub 2048`: experts held in RAM are copied to the card every ubatch, so a
# bigger ubatch copies them less often (+33 % prefill for -4 % decode,
# measured; 4096 pushes more experts out of VRAM, 512 is slower to prefill).
# `--n-gpu-layers` is deliberately NOT set: the default `fit` is load-bearing
# (a manual 99 disables fit and OOMs the load — measured on the sibling rig).
#
# CLIENT-SIDE FOOTGUNS (preview, so treat as field notes):
#   * `reasoning_effort` goes through `chat_template_kwargs` as `low` /
#     `high` (default) / `max` — any other value (e.g. `medium`) is a 400.
#   * The launch-day failure mode across several independent testers is
#     THINKING RUNAWAY: the model spends the whole `max_tokens` budget on
#     reasoning and answers with an empty string (`finish_reason: "length"`,
#     0 content tokens). llama.cpp has no `reasoning_budget_tokens` here, so
#     the client must treat that shape as a failure and retry larger — the
#     same rule the Recallium shim and the Qwen4 thinking cap encode for our
#     own lanes.
#   * It is a PREVIEW: Mistral changed Large 4 between preview and GA, so
#     the REV pin is what freezes our numbers, and the 97.7-100 % cyber
#     refusal rate is a real behaviour difference from our other lanes.
#
# THE UNIT is swap-only (no wantedBy): strata-swap starts it on a `model`
# mismatch while the llm lease is live, and ./gpu-mode.nix stops it for
# sd/game/off via ai.strataEngineUnits — same membership as every other
# swapEngines entry, so the boot default stays Strata.

let
  models = "/models-nvme/Mistral-5-Nano-GGUF";
  # shard 1 is the container llama.cpp opens; it resolves shard 2 by name.
  model = "${models}/UD-Q4_K_XL/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00001-of-00002.gguf";
  shard2 = "${models}/UD-Q4_K_XL/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00002-of-00002.gguf";
  port = 8103; # roster: 8091 strata .. 8098 deepseek, 8100 looped, 8101 q4, 8102 vk, 8103 here
  alias = "mistral-5-nano-ud-q4_k_xl";

  llama-server = llamaCppPkgs.rocm;

  # The R9700 is the only HIP device visible (the mesa layer hides the console
  # RX 580 from HIP entirely); HIP_VISIBLE_DEVICES=0 pins it, as in
  # ./qwen27b.nix.
  env = {
    HIP_VISIBLE_DEVICES = "0";
  };

  runArgs = [
    "--host"
    "127.0.0.1"
    "--port"
    (toString port)
    "--model"
    model
    "--alias"
    alias
    # Pool 524288 = two parked conversations of 262144 tokens each. KV is
    # ~11.4 KiB/token (single 256-dim head), so the whole pool is ~6 GB:
    # ~1.3 GB rides on free VRAM, the rest spills to system RAM inside the
    # default 8 GiB cache-ram allowance. Upstream verified retrieval to 128K
    # (#35208); deeper is empirically fine here.
    "--ctx-size"
    "524288"
    # fit default (NO --n-gpu-layers — see the header).
    "--ubatch-size"
    "2048"
    # CONVERSATION PARKING: --parallel 2 keeps two agent conversations
    # resident, each capped at 262144 by --kv-unified-per-slot over the
    # shared unified KV pool. llama.cpp assigns a slot per conversation
    # hash, so a returning turn prefills only its new tokens instead of
    # re-reading the whole context; idle slots stay parked (the shim's
    # drain only counts slots with state "processing", so parking never
    # blocks a swap). Raise to 3 (KV ~9 GB) if three lanes are wanted.
    "--parallel"
    "2"
    "--kv-unified"
    "--kv-unified-per-slot"
    "262144"
    "--slots"
    "--jinja"
    # Model-card sampling, identical for every reasoning effort.
    "--temp"
    "1.0"
    "--top-p"
    "1.0"
    "--min-p"
    "0.005"
    "--log-prompts-dir"
    "/home/cjdell/nixos-config/llama-logs"
  ];

  # kind "llama": /slots answers only once the model is loaded (--slots),
  # empty list = idle — the shim's drain/ready dialect for llama.cpp lanes.
  swapEntry = {
    id = alias;
    unit = "mistral5-nano";
    port = port;
    # Weights 53.4 GB against a 31.86 GiB card: `fit` fills the card and
    # spills the deepest expert layers to RAM, so the shim must not start it
    # while a predecessor still holds anything material.
    vramMinMiB = 28000;
    kind = "llama";
    # llama-server's /v1/models reports no meta; the shim advertises this as
    # meta.n_ctx so opencode's auto-context sizes the model correctly.
    maxCtx = 262144;
  };

in
{
  ai.swapEngines = [ swapEntry ];

  systemd.services."mistral5-nano" = {
    description = "llama.cpp HIP server (Mistral 5 Nano / NemoChonk 95B-A7B UD-Q4_K_XL) on the R9700 — strata-swap lane";
    documentation = [
      "https://mistral.ai/news/mistral-5"
      "https://huggingface.co/unsloth/NemoChonk-Nano-95B-A7B-Preview-GGUF"
    ];
    after = [ "network.target" ];
    # Swap-only, like the other partners: strata-swap starts it on a `model`
    # mismatch; NO wantedBy, so the boot default stays Strata. Runs as root
    # because /home/cjdell is 700.
    unitConfig.ConditionPathExists = [
      model
      shard2
    ];

    serviceConfig = {
      ExecStart = lib.concatStringsSep " " ([ "${llama-server}/bin/llama-server" ] ++ runArgs);
      Environment = lib.mapAttrsToList (k: v: "${k}=${v}") env;
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 120;
      LimitCORE = 0;
    };
  };
}
