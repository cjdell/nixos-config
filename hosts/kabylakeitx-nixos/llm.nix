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
# for llama-server (./gpu-mode.nix + ./gpu-mode.sh), `gpu-mode fah` gives
# it back to folding@home. Neither unit has wantedBy — the box boots idle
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
  ik-src = pkgs.fetchFromGitHub {
    owner = "ikawrakow";
    repo = "ik_llama.cpp";
    rev = "294604fa5941a2512d2cde14d8374103b9104eea";
    sha256 = "sha256-TwoEQpE42Z1J24keu2o9gwPhqhjwMkycpRluidGNQOE=";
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

  # The validated benchmark run line (RESULTS.md, 768 MiB cache: 5493/5751
  # MiB measured). 2026-12-17 OOM pass back to the validated numbers:
  # `-ctk q8_0` + `--moe-cache-mib 896` died with `CUDA error: out of
  # memory` in ggml_cuda_flash_attn_ext_mma_new_sparse (cuMemCreate,
  # ggml-cuda.cu:529) mid-prefill at n_past=39462 of the 65K — the K cache
  # at depth plus the near-razor-edge expert cache left the FA path no
  # reserve. So `-ctk q4_0` (halves the K-cache bytes, like the live
  # `-ctv q4_0`) and `--moe-cache-mib 768` (the measured-safe 5493/5751;
  # 896 sat ~5621/5751 and 1024 would sit at 5749/5751 — do not). A
  # larger cache raises the hot-expert hit rate, and the sustained-decode
  # number rides that rate (at 512 MiB the measured unique_key_hit_rate
  # was 3.21 % — nearly every token's experts streamed over PCIe 3.0), so
  # 768 is the floor that still beats 512. nvidia-smi's 6144-5533=611
  # 'free' is optimistic — llama reports 5751 usable.
  # Headless since 2026-12-16 (no SDDM/Plasma in default.nix), so no display
  # server is competing for the card.
  # -ctx-ckpt-i 2048 (default 512): ik_llama.cpp stamps context checkpoints
  # from llama_kv_cache_seq_pos_max, which lags on this recurrent-hybrid
  # (Gated DeltaNet) path, so at interval 512 the entries come out
  # zero-width (pos_min == pos_max) and the validity rule
  # (pos_min < pos_next - n_swa) drops every one near the prompt end —
  # measured 28 'forcing full prompt re-processing' resets in 20 min of
  # live play, each re-prefilling the whole prompt at ~100 t/s (an 11.7K
  # turn cost ~2 min). With interval 2048 the surviving older checkpoint
  # clears the threshold and restores in ~1 ms. Do NOT set <=0 to
  # 'disable' it: apply_checkpoint is called unconditionally at
  # server-context.cpp:4475, an empty checkpoint list hits the same
  # do_reset branch, and EVERY partial-cache reuse would re-prefill —
  # strictly worse.
  serve = pkgs.writeShellScript "llama-qwen4-run" ''
    exec ${ik-llama-cuda}/bin/llama-server \
      -m /home/cjdell/models/qwen4/Qwen4-35B-A3B-UD-IQ2_XS-00001-of-00002.gguf \
      -ngl 99 -ncmoe 40 -c 131072 \
      -ctk q4_0 -ctv q4_0 -fa 1 \
      --moe-cache-mib 768 \
      --jinja --alias qwen4-35b-a3b --host 0.0.0.0 --port 8181 \
      --temp 0.6 --presence-penalty 1.0 \
      --metrics \
      -ctx-ckpt-i 2048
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
