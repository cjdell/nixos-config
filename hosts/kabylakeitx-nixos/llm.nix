{ pkgs, ... }:

# kabylakeitx-nixos — Qwen4-35B-A3B on the 6 GiB RTX 2060 (Turing, sm_75).
#
# The 2026-12-15/16 experiment (full backstory + measured numbers:
# docs/ik-llama-cuda-build.md): mainline ik_llama.cpp serves Qwen4-35B-A3B
# UD-IQ2_XS on a 6 GiB Turing card — 131K context + --jinja tools (text-only
# since 2026-12-20: dropping --mmproj frees the ~0.9 GB vision encoder, and
# with q4_0 KV the measured 131K envelope (5401 MiB *with* vision) leaves
# room for the load-bearing 768 MiB expert cache — 512 is the cliff: 3.21 %
# expert-cache hit rate and 22.9 t/s sustained, vs 29.9 t/s at 768).
# 30 t/s sustained decode, needle recall correct. The GPU is a LEASE, zen3
# style, but with the fleet's other tenant: `gpu-mode llm` takes the card
# for llama-server (./gpu-mode.nix + ./gpu-mode.sh), `gpu-mode dory` selects
# the alternate Dory2 lane, and `gpu-mode fah` gives the card back to folding@home.
# Neither model unit has wantedBy — the box boots idle
# and folding resumes on demand, so a reboot never double-books the VRAM.
#
# The package: upstream rev pinned, plus ./sm75-arch.patch hardcoding
# -DCMAKE_CUDA_ARCHITECTURES=75. Without that patch nixpkgs' cudaPackages
# default ('all-major') compiles all 636 mmq/fattn template TUs for
# 75;80;86;89;90;120 — 7x the cicc time, and 3-4 GB/TU peaks that
# OOM-killed zen3 (exit 9) and hard-froze this box back when it had no
# swap (the 'building ... ssh-ng' lines doubling was the retry/fallback
# loop; AGENTS.md, "nixpkgs cudaPackages compiles every CUDA arch").
let
  # Pin bumped 2026-12-21 to the merge of upstream PR 3215 (`lcp` context
  # checkpoint eviction), which is the conversation-parking feature the run line
  # below uses. Verified: ./sm75-arch.patch still applies cleanly to this rev
  # (`patch -p1 --dry-run`). Measured result: the `lcp` eviction strategy itself
  # is a regression on this box (see the comment on -ctx-ckpt-e below), so the
  # bump is kept for the park/checkpoint code it carries, not for `lcp`.
  ik-src = pkgs.fetchFromGitHub {
    owner = "ikawrakow";
    repo = "ik_llama.cpp";
    rev = "cd09dcac742026a700039dbb2004c83ad279fe36";
    sha256 = "sha256-+H0ji/TjeB5XgYaP2SoGbc+08WBDfjK9uPlQlEOlagk=";
  };
  # Upstream's .devops/nix/package.nix defaults useCuda from `config`
  # (the flake's nixpkgs config) — callPackage injects pkgs.config
  # instead, which has no cudaSupport option, so pass it explicitly.
  # NOTE (2026-12-16, learned twice): this MUST apply ./sm75-arch.patch — a
  # committed-but-unreferenced patch file is dead code: two switches built
  # the bare all-major CUDA 13.4 tree (identical failed drv hash 5jqjf7…,
  # and no -Wl,-z,noseparate-code on the link line). Verify before launch:
  # `nix derivation show <drv> | grep -o 'CMAKE_CUDA_ARCHITECTURES=[^ ]*'`.
  ik-llama-cuda =
    pkgs.callPackage
      (
        pkgs.applyPatches {
          src = ik-src;
          patches = [ ./sm75-arch.patch ];
        }
        + /.devops/nix/package.nix
      )
      {
        useCuda = true;
        llamaVersion = "0.0.0";
      };

  # The measured envelope on this card, 2026-12-21 (scripts/qwen4-cache-sweep.sh;
  # full table in docs/ik-llama-cuda-build.md). llama reports 5751 MiB usable of
  # the nominal 6144, and at 131K context the KV self size is 721 MiB (K q4_0 361
  # + V q4_0 360) on top of the 1894 MiB model.
  #
  # --moe-cache-mib 1536 + --moe-cache-policy classlru
  #   Of the 9712 MiB host-resident expert set (-ncmoe 40), 1536 MiB is kept hot on
  #   the card and sustained decode rides that hit rate. Measured at 122K-token
  #   depth: 1536 MiB peaks at 5516 MiB and survives; 1664 MiB also fits (5644 MiB,
  #   decode identical) but has nothing to spare; 1792 MiB peaks at 5750 MiB and
  #   dies on the FIRST ubatch with `CUDA error: out of memory` — the sparse-FA
  #   compute buffers need the remaining ~250 MiB; 2048 MiB does not even load.
  #   classlru (ik PR 2861) tracks expert-class usage instead of plain LRU: same
  #   VRAM, 33.26 t/s vs 30.96 t/s sustained decode at 122K depth.
  #
  # -cuda offload-batch-size=16
  #   ik_llama.cpp (PR 520, discussion #1812) computes a CPU-resident expert matmul
  #   on the GPU when `ubatch * active_experts >= N * total_experts`. The default
  #   N=32 is a 1024-token threshold for Qwen4 (256 experts, 8 active) and this line
  #   runs the default `-ub 512`, so every prefill batch computed the routed experts
  #   on the i7-7700 (capped at 2.4 GHz) — that is why prefill sat at ~62 t/s and
  #   did not care about cache size. N=16 puts the threshold at exactly 512 and
  #   prefill becomes ~450 t/s at 122K depth (6-7x). ikawrakow's own optimum is
  #   q * F_cpu / S_pcie ≈ 0.29 * 0.3 TFLOPS / 15.75 GB/s ≈ 6-16, i.e. 32 is simply
  #   wrong for this box. Decode is untouched by the threshold (a 1-token batch
  #   never crosses it) and peak VRAM moves by ~4 MiB, because the expert upload
  #   goes through the compute buffers rather than a new allocation.
  #
  # Do NOT add `-ub 1024`: at 30K tokens it is 30 % faster prefill (597 t/s) and
  # peak VRAM only rises because the attention buffers grow, but at real depth
  # cache 1280 + `-ub 1024` hits 5750 MiB and OOMs the same way 1792 MiB does.
  #
  # History of the cache number, so the old cliff numbers are not reused by
  # mistake: 768 MiB was the validated floor on the *vision + q8_0 K* line
  # (5493/5751 MiB, 29.9 t/s sustained); the line has been text-only with q4_0 K
  # since 2026-12-20, which is what freed the headroom measured above.
  # Headless since 2026-12-16 (no SDDM/Plasma in default.nix), so no display
  # server is competing for the card. Verified 2026-12-21: the only compositor
  # still on the card was a 5-day-old zombie Plasma session (kwin_wayland +
  # Xwayland + xdg-desktop-portal-kde, 11 MiB) left running from the pre-
  # headless system because the box has not rebooted since 2026-12-15. Its
  # user units are gone from /etc/systemd/user and home-manager's Plasma
  # config is switched off by users/cjdell/default.nix (plasma6.enable is
  # false here), so no login or boot can bring it back.
  # Conversation parking — a conversation's state is parked in HOST RAM so a
  # conversation switch does not re-prefill. Two cooperating mechanisms in
  # ik_llama.cpp, both host RAM and never VRAM:
  #   -cram N      the parked-conversation cache. When the single slot is about
  #                to lose a conversation (f_keep < -crs, default 0.5) the whole
  #                seq state — KV cells *and* the Gated DeltaNet conv/recurrent
  #                state, which cannot be rewound — is copied into a RAM cache;
  #                a later request matching a parked entry is hot-swapped in with
  #                llama_state_seq_set_data instead of being prefilled.
  #                Default 8192 MiB; capped at 3072 here because this box has 31
  #                GiB total and ~24.5 GiB of the model lives in the page cache
  #                the CPU-resident experts read on every prefill: an unbounded
  #                park evicts that page cache and prefill collapses. Measured
  #                cost of one parked conversation: 898 MiB at 41,333 tokens
  #                (8 checkpoints x 63 MiB + the KV state), so 3072 MiB holds
  #                ~3 conversations.
  #   -ctx-ckpt    per-slot context checkpoints: a state snapshot at a position,
  #                so a continuation re-prefills only from the deepest VALID one.
  #
  # -ctx-ckpt 8 (default 32): measured, cap 8 and cap 16 re-prefill exactly the
  # same tokens on the 41K-token replay, but cap 16 holds 1404 MiB of checkpoints
  # per parked conversation instead of 898 MiB and pushed peak RSS to 26,071 MiB
  # (vs 23,932 MiB) on a 31 GiB box. 8 is the point where more snapshots stop
  # buying anything.
  #
  # -ctx-ckpt-e lcp is deliberately NOT used, despite being the reason the pin
  # was bumped (upstream PR 3215, merged 2026-12-21). Measured with
  # scripts/qwen4-park-ab.sh on this box, same replay, 41K-token conversation,
  # cap 8:
  #   variance: 76,467 tokens re-prefilled / 246.9 s   (A-back = 5 tokens)
  #   lcp:      148,531 tokens re-prefilled / 431.6 s  (A-back = 17,001 tokens)
  # `lcp` pins the slots on the longest-common-prefix root and then updates only
  # that root, so the tail stops advancing: from turn 9 on every turn re-reads
  # from 24,324 (6,798 -> 10,199 -> 13,600 -> 17,001 tokens), and the full parked
  # restore that `variance` gets (5 tokens) never fires. At cap 4 — upstream's
  # recommendation — it is worse still (62,879 tokens on the short replay: a
  # subagent fork off the shared prefix re-reads all 3,931 prefix tokens instead
  # of landing on the 2,048 checkpoint). Upstream's 127.3 s -> 6.92 ms result does
  # not reproduce on this engine path/context size. Re-test if a future release
  # changes the eviction code.
  #
  # -cram-n-min 2048: title/probe one-shot requests must not evict a parked
  # conversation.
  # -ctx-ckpt-i 2048 (default 512): ik_llama.cpp stamps context checkpoints
  # from llama_kv_cache_seq_pos_max, which lags on this recurrent-hybrid
  # (Gated DeltaNet) path, so at interval 512 the entries come out
  # zero-width (pos_min == pos_max) and the validity rule
  # (pos_min < pos_next - n_swa) drops every one near the prompt end —
  # measured 28 'forcing full prompt re-processing' resets in 20 min of
  # live play, each re-prefilling the whole prompt (an 11.7K turn cost ~2
  # min at the old 62 t/s; the offload threshold below makes the same reset
  # ~26 s, so checkpoints still matter, just less). With interval 2048 the
  # surviving older checkpoint clears the threshold and restores in ~1 ms.
  # Do NOT set <=0 to 'disable' it: apply_checkpoint is called unconditionally at
  # server-context.cpp:4475, an empty checkpoint list hits the same
  # do_reset branch, and EVERY partial-cache reuse would re-prefill —
  # strictly worse.
  serve = pkgs.writeShellScript "llama-qwen4-run" ''
    exec ${ik-llama-cuda}/bin/llama-server \
      -m /home/cjdell/models/qwen4/Qwen4-35B-A3B-UD-IQ2_XS-00001-of-00002.gguf \
      -ngl 99 -ncmoe 40 -c 131072 \
      -ctk q4_0 -ctv q4_0 -fa 1 \
      --moe-cache-mib 1536 --moe-cache-policy classlru \
      -cuda offload-batch-size=16 \
      --jinja --alias qwen4-35b-a3b --host 0.0.0.0 --port 8181 \
      --temp 0.6 --presence-penalty 1.0 \
      --metrics \
      -ctx-ckpt 8 -ctx-ckpt-i 2048 \
      -cram 3072 -cram-n-min 2048
  '';
in
{
  environment.systemPackages = [
    # The package built bare, so `nix build .#packages.x86_64-linux.…`
    # style exploration stays possible.
    ik-llama-cuda

    # Web UI + OpenAI API on the LAN (the benchmark URL).
    (pkgs.writeShellScriptBin "llama-qwen4-url" ''
      echo "http://192.168.49.55:8181/"
    '')
  ];

  # Lease-managed: no wantedBy — only gpu-mode starts it (like zen3's
  # engine units, ./gpu-mode.nix). Cold start is 3-8 min (24.5 GB model
  # through DDR4-2400 + mmproj graph warmup), so the start timeout is
  # generous and gpu-mode waits on /health before declaring ready.
  systemd.services.llama-qwen4 = {
    description = "Qwen4-35B-A3B (ik_llama.cpp UD-IQ2_XS, 131K text) on the RTX 2060";
    serviceConfig = {
      User = "cjdell";
      Group = "users";
      ExecStart = "${serve}";
      Restart = "on-failure";
      TimeoutStartSec = 1200;
      # 24.5 GB of CPU-resident experts get pinned; the box has 32 GiB
      # and 8 GiB of swap (hardware-configuration.nix) as the cushion.
      MemoryMax = "30G";
    };
  };

  imports = [ ./gpu-mode.nix ];
}
