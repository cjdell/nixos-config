# breadchonk-nano — Breadchonk-Nano-95B v3.0 on the R9700, the Radiance
# Default swap lane (:8105).
#
# WHY THIS LANE EXISTS: breadchonk-nano-95b (chleba, CHD-Data) is a
# post-training of the EXACT base ./radiance-nano.nix serves
# (mistralai/NemoChonk-Nano-95B-A7B-Preview) — Temporal Step-PRM JEPA +
# derailment-focused DPO + orthogonal weight souping, baked into plain weights
# (no runtime hooks). The merge touches only shard 1's 88 BF16 matrices
# (32 Global DSA + 56 shared experts); all 512 MXFP4 routed experts, the
# vision tower and MTP-3 are bit-identical to base. Author-claimed (self-
# reported, paired n=2,396, deterministic grading, zero LLM judge):
#   Terminal-Bench 2.1   50% -> 87.5%  (+37.5pp, 9W/0L, McNemar p=0.0039)
#   LiveCodeBench        +11.2pp, HumanEval+ +7.3pp
#   average output tokes -32.5%, agent timeouts -75%
#   regressions: IFEval -3.3%, Global-MMLU -3.0%, FinQA -2.0%
# The token economy is the point for THIS box: opencode agent traffic is
# wall-clock-bound by thinking spirals, and fewer tokens compounds per turn
# even at a lower tok/s.
#
# THE PACK: breadchonk-v3-37g-downboost-mtp.rad (37.14 GiB on disk, 33.93 GiB
# loaded text-only) from eumesmobernas/Breadchonk-Nano-95B-v3-DownBoost-37G-
# Radiance — a third-party quant published 2026-12-25, ZERO community
# validation yet. Asymmetric down-boost: dense INT8 trunk + shared experts from
# the v3.0 merge, 16/28 ffn_down_exps layers at EXPCALIB-calibrated u3/u4
# (every entry blk.5-16 and exit blk.45-66 layer), all gate_up + coupled u2
# MTP from danielcherubini's EXPCALIB IQ2R-XL calibration — the SAME lineage
# as our deployed nemochonk-nano-iq2r-xl-df2.rad, so the draft machinery is
# known-good on this engine. Quant author measured on an RX 9070 XT 16 GB
# (Radiance v2.13.0): 114.6 t/s decode vs 129.0 stock IQ2R-XL (-11%), but
# agentic tasks 1.7-1.8x faster in wall clock; held-out PPL 5.2793 vs 5.2966
# for the plain breadchonk IQ2R-XL. NOT measured on this card — that is what
# the A/B against ./radiance-nano.nix (scripts/bench-radiance.sh, same
# prompts) is for.
#
# VISION: the pack's Pixtral processor resizes to its 1540-pixel longest
# edge. At patch 14 that is a 110x110 grid = 12,100 raw patches in one
# encoder pass, so mm-max-patches must allow that native image (the old 4096
# cap was the client-side 896-pixel workaround and rejected it).
# vision-tower-placement: ram keeps the 3.11 GiB Pixtral tower in pinned
# host memory rather than spending the card's nearly-full VRAM on it. The
# pack's author measured with the tower off on small machines; this 32 GiB
# R9700 lane keeps it in RAM beside the expert pool.
#
# THE PLACEMENT: expert_tiered like the current lane, but the host pool is
# 16 GiB, not the recipe's 22.5: the recipe's number is sized for a 16 GiB
# card (where ~20 GiB of experts spill to RAM); on this 32 GiB card the
# text-only load spills only ~6 GiB past the ~28 GiB weights pool, so 16 GiB
# is headroom, not a requirement. Tune down after the first clean load if
# /stats shows the pool underused.
#
# MAX-MODEL-LEN: the recipe's 327680, tried on the released image
# 2026-12-28. The recipe header says its 320K FP8 KV was measured on
# "v2.13.0 (+ PRs #1561 & #1685)" — a local build; the released v2.13.0
# image carries neither (the changelog's newest merged PR is #1638, so
# #1685 postdates the tag), and 262144 was what it provably served.
#
# THE EXPERIMENT, 2026-12-28: accepted, kept. The released image starts
# clean at 327680 and re-carves the KV pool to 655,520 tokens / 4.04
# GiB; its startup line claims the pool "backs 100% of the worst case (2
# sequences all at 327680 tokens)", so the max-num-seqs: 2 deviation
# below still fits two full-length sessions. A needle-in-haystack probe
# at 293,455 prompt tokens (cold, 0 cached, ~61 s wall) retrieved both
# needles, the second planted past the old 262144 line — so FP8 KV
# writes/reads beyond the old ceiling work on the released image, and
# #1561/#1685 were not the gate the recipe header implied. Live traffic
# after the bump is healthy (prefix hit ~0.97, peaks ~140K ctx, zero
# failures). Revert is one line (maxCtx = 262144) + rebuild if
# production ever misbehaves past the old window.
#
# DRAFTING: the recipe's full adaptive block verbatim (coupling on, traversal
# verify, adaptive depth 1-3 stop 0.45, suffix drafting) — num-speculative-
# tokens: 3 matches what ./radiance-nano.nix measured best on this card
# anyway (3 -> 141.4, 7 -> 129.5, 0 -> 90.0 tok/s).
#
# DEVIATIONS FROM THE RECIPE, all deliberate:
#   max-num-seqs: 2 (recipe's 1 is for a 16 GB card; the KV math here is
#     identical to the current lane's — one 256-dim KV head, fp8 — which runs
#     2 sequences at 262144 fine; drop to 1 if this pack proves tighter)
#   reasoning-effort-map: ours, not the recipe's (medium=low would make
#     opencode's default effort answer differently than today's lane — the
#     A/B must change ONE thing: the pack); the recipe's `reasoning-effort:
#     low` default is dropped for the same reason — the current lane has no
#     such default, so an effort-less request thinks the same on both lanes
#   checkpoint-inside: auto dropped — not in the v2.13.0 schema (verified
#     against `radiance --help` inside the image); Radiance refuses unknown
#     keys at startup
#   prefix-cache-mib: 32768 + TTL 0 (ours, proven on this box; the recipe
#     sizes its cache for 32 GB of RAM)
#   no thinking-token-budget cap beyond the recipe's 6144 — kept, it is part
#     of the measured conciseness configuration
#
# THE UNIT is swap-only (no wantedBy): llm-router starts it on a `model`
# mismatch while the llm lease is live, and ./gpu-mode.nix stops it for
# sd/game/off through ai.strataEngineUnits. `kind = "radiance"` is the shim's
# readiness/drain dialect (same as ./radiance-nano.nix). It is the default
# swap engine since 2026-12-26; no subdomain — the API prefix below and direct
# 127.0.0.1:8105 are the whole surface.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  port = 8105; # roster: 8091 strata .. 8103 llama-nano, 8104 radiance, 8105 here
  image = "docker.io/stilldeadcode/radiance:2.13.0";
  modelDir = "/models-nvme/Breadchonk-Nano-Radiance";
  pack = "breadchonk-v3-37g-downboost-mtp.rad";
  maxCtx = 327680;

  configFile = pkgs.writeTextFile {
    name = "breadchonk-nano.yaml";
    text = ''
      # Generated by ./breadchonk-nano.nix. Pack recipe:
      # eumesmobernas/Breadchonk-Nano-95B-v3-DownBoost-37G-Radiance
      # (breadchonk-37g-radiance-320k-fp8.yaml), adapted to this box — see the
      # module header for every deviation.
      server:
        host: "127.0.0.1"
        port: ${toString port}
        log: info

      memory:
        gpu-headroom-mib: 96
        host-headroom-mib: 4096

      models:
        breadchonk-nano:
          model: /models/${pack}
          tp: 1
          # Tiered: the text load (33.93 GiB) exceeds the ~28 GiB weights
          # pool; the spill goes to the pinned host pool below.
          placement: expert_tiered
          host-pool-mib: 16384
          kv-cache-dtype: fp8
          state-cache-dtype: f32
          embedding-placement: ram
          # Native Pixtral maximum: 1540 / 14 = 110 patches a side, 12,100
          # raw patches in one pass. Keep the tower in pinned host RAM.
          mm-max-patches: 12100
          vision-tower-placement: ram
          # The recipe's adaptive draft block, verbatim.
          num-speculative-tokens: 3
          draft-window: fixed
          draft-coupling: on
          draft-verify: traversal
          draft-depth: adaptive
          draft-depth-max: 3
          draft-depth-min: 1
          draft-depth-stop: 0.45
          draft-depth-load: on
          draft-suffix: on
          draft-suffix-max: 5
          draft-hybrid: off
          max-model-len: ${toString maxCtx}
          max-num-seqs: 2
          max-num-batched-tokens: 2048
          prefix-resume: nearest
          # The recipe also sets `checkpoint-inside: auto`, but that key is not
          # in the v2.13.0 schema (it belongs to the PRs the recipe header cites
          # as not-yet-released); Radiance refuses unknown keys at startup, so
          # it stays out. Match the current lane's 48 slots: eight slots caused
          # checkpoint eviction and full-prefill on resumed conversations.
          checkpoint-dtype: bf16
          checkpoint-slots: 48
          # Host RAM for evicted attention blocks; TTL 0 keeps a conversation
          # until the memory is wanted (same as the current Radiance lane).
          prefix-cache-mib: 32768
          prefix-cache-ttl: 0
          # Part of the recipe's measured conciseness configuration.
          thinking-token-budget: 6144
          # Model-card sampling, identical for every reasoning effort.
          temp: 1.0
          top-p: 1.0
          min-p: 0.005
          # The Mistral v15 template only knows low/high/max; keep the
          # current lane's map so opencode's effort levels behave identically
          # across the A/B.
          reasoning-effort-map: { medium: high, auto: high, xhigh: max, minimal: low, none: low }
    '';
  };

  pullImage = pkgs.writeShellScript "breadchonk-nano-pull" ''
    set -e
    if ! ${pkgs.podman}/bin/podman image exists ${image}; then
      echo "pulling ${image} (1.4 GB) ..."
      timeout 600 ${pkgs.podman}/bin/podman pull ${image}
    fi
  '';
in
{
  # llm-router routing entry (consumed by ./strata.nix's swapConfig). `id` is
  # what Radiance's /v1/models reports (its model key), so the name clients put
  # in `"model"` is the name the engine answers.
  ai.swapEngines = [
    {
      id = "breadchonk-nano";
      unit = "breadchonk-nano";
      port = port;
      # Same floor as the current Radiance lane: wait until the card is
      # essentially empty before loading ~28+ GiB of weights next to whatever
      # held it before.
      vramMinMiB = 30000;
      kind = "radiance";
      maxCtx = maxCtx;
    }
  ];

  systemd.services.breadchonk-nano = {
    description = "Radiance TP1 (Breadchonk-Nano-95B v3.0, 37G down-boost + MTP) on the R9700 — default llm-router lane";
    documentation = [
      "https://radiance.stilldeadco.de"
      "https://codeberg.org/StillDeadcode/radiance"
      "https://huggingface.co/chleba/breadchonk-nano-95b"
      "https://huggingface.co/eumesmobernas/Breadchonk-Nano-95B-v3-DownBoost-37G-Radiance"
    ];

    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # Packed weights present (scripts/fetch-breadchonk-nano.sh) or stay
    # inactive — the default lane must never wedge a switch on a missing pack.
    # unitConfig, not serviceConfig: Conditions belong in [Unit].
    unitConfig.ConditionPathExists = [ "${modelDir}/${pack}" ];
    # No wantedBy: the R9700 is a lease. Nothing starts this at boot or during
    # a switch; llm-router or `systemctl start breadchonk-nano` brings it up.
    wantedBy = [ ];

    serviceConfig = {
      Type = "simple";

      # Same lease rule as every other swap engine: never load 30+ GiB of
      # weights next to sd-server. In llm mode sd-server is already stopped,
      # so this is a no-op there.
      ExecStartPre = [
        "${pkgs.systemd}/bin/systemctl stop sd-server"
        pullImage
      ];

      # Rootful podman (the systemd unit runs as root, so this is root's image
      # store, not the user's) with the flags Radiance needs: /dev/kfd +
      # /dev/dri for the amdgpu device nodes, unlimited memlock for the pinned
      # expert pool, and no seccomp filter on the AQL ioctls. `--network host`
      # because the server binds 127.0.0.1 and the shim talks to it on loopback.
      ExecStart = "${pkgs.podman}/bin/podman run --rm --name breadchonk-nano --network host --device /dev/kfd --device /dev/dri --ulimit memlock=-1 --security-opt seccomp=unconfined -v ${modelDir}:/models:ro -v ${configFile}:/etc/radiance/radiance.yaml:ro ${image} --config /etc/radiance/radiance.yaml";

      Restart = "on-failure";
      RestartSec = "10s";

      # Radiance pins the host expert pool with mlock2; without this it warns
      # "the pinned range ... could not be locked against swap (RLIMIT_MEMLOCK
      # is 8.00 MiB)" and the pool stays swappable.
      LimitMEMLOCK = "infinity";

      # Cold load reads the 37 GiB container plus kernel JIT; same headroom as
      # the current Radiance lane (which measured 7.6 s for 34.3 GiB).
      TimeoutStartSec = "3min";
      TimeoutStopSec = "120s";
    };
  };

  # NOTE: this unit is already in `ai.strataEngineUnits` — ./strata.nix builds
  # that list from the swap table, so `gpu-mode sd|game|off` stops it without
  # naming it here again.

  services.nginx.virtualHosts = {
    # ---- IP vhost (192.168.49.50): API-only prefix, like /radiance-nano/. ----
    # Scripts on the LAN: http://192.168.49.50/breadchonk-nano/v1/chat/completions
    # No subdomain for a trial lane; the engine's dashboard is reachable at
    # http://192.168.49.50:8105/ directly on the LAN (its pages fetch absolute
    # paths, so a proxied prefix cannot serve the UI).
    "192.168.49.50".locations = {
      "/breadchonk-nano/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        recommendedProxySettings = true;
        extraConfig = ''
          rewrite ^/breadchonk-nano/?(.*)$ /$1 break;
          proxy_read_timeout 600s;
          proxy_send_timeout 600s;
          proxy_buffering off;
          client_max_body_size 32m;
        '';
      };
    };
  };
}
