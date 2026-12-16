{ pkgs, ... }:

# kabylakeitx-nixos — Qwen4-35B-A3B on the 6 GiB RTX 2060 (Turing, sm_75).
#
# The 2026-12-15/16 experiment (full backstory + measured numbers:
# docs/ik-llama-cuda-build.md): mainline ik_llama.cpp serves Qwen4-35B-A3B
# UD-IQ2_XS on a 6 GiB Turing card — 65K context + vision + --jinja tools,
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
  ik-llama-cuda = pkgs.callPackage (ik-src + /.devops/nix/package.nix) {
    useCuda = true;
    llamaVersion = "0.0.0";
  };

  # The validated benchmark run line (RESULTS.md): 65K + vision fits
  # with ~250 MiB to spare (5493/5751 MiB measured); 131K text-only
  # fits at 5401 MiB but is the marginal envelope — treat 65K+vision
  # as the reliable default.
  serve = pkgs.writeShellScript "llama-qwen4-run" ''
    exec ${ik-llama-cuda}/bin/llama-server \
      -m /home/cjdell/models/qwen4/Qwen4-35B-A3B-UD-IQ2_XS-00001-of-00002.gguf \
      --mmproj /home/cjdell/models/qwen4/mmproj-F16.gguf \
      -ngl 99 -ncmoe 40 -c 65536 \
      -ctk q8_0 -ctv q4_0 -fa 1 \
      --moe-cache-mib 768 \
      --jinja --host 0.0.0.0 --port 8181 \
      --temp 0.6 --presence-penalty 1.0 \
      --metrics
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
    description = "Qwen4-35B-A3B (ik_llama.cpp UD-IQ2_XS, 65K+vision) on the RTX 2060";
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
