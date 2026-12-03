# Strata LOOPED Qwen3.8-Flash-Next (https://github.com/alesha-pro/Strata,
# branch feat/looped-qwen4exp) for the R9700 (gfx1201) — the looped lane
# (./strata.nix models.qwen38-looped, strata-looped.service, :8100).
#
# WHAT THIS IS. The same 0.1.70 qwen engine as the main lane (./strata-package.nix),
# plus an opt-in recurrent-depth adapter path: `--loop-adapter FILE` loads a
# 268 MB FP32 overlay (70.2M params, 0.056 % of the base) that re-runs the core
# layers [16,32) T times per token (`--loop-passes`, 2..8, default 2) with
# per-pass isolated GDN (+12/passe) and QSA (+4/passe) state slots, a
# WorkspaceEntry + CrossPassMixer between passes, per-pass LoRAs on the core
# and coda projections, and optional LoopCD-Hidden extrapolation
# (`--loop-cd-omega`, default 0). Base weights are 100 % frozen: the quantized
# dense weights, VRAM expert cache and RAM-offloaded MoE experts are shared by
# every pass. Without --loop-adapter the run line is the stock 48-layer path.
# Upstream: alesha-pro/Looped-Qwen3.8-Flash-Next (MIT) on jasontitus/loopedqwen;
# the fork's docs/LOOPED_ADAPTER.md is the run-line reference.
#
# WHY A FORK AND NOT UPSTREAM. PR Niko1221/Strata#7673 upstreams this onto main
# (with per-request loop_passes overrides, --loop-direct-t1 and think-gated
# LoopCD on top — none of which the bare fork has) and is still draft as of
# 2026-12-03. The fork branch is the only live path. Track #7673: when it
# merges into a release, this package becomes a flag in ./strata-package.nix
# and this file goes away.
#
# BASE. aebf1cfa (2026-12-01) = upstream main 8db8753d + six loop/docs commits
# (a264c208 engine loop core, 0ae912ba cuBLAS prefill hooks, 3c6d9b69 cyclic
# multi-GPU split, + docs/plugin bundling). main is 10 commits AHEAD of our
# v0.2.23 tag, but per ./strata-package.nix those ten are inkling2/CUDA,
# Windows console and settings-register work — the Linux qwen engine is 0.1.70
# on both — so this build sits on the same engine the main lane runs, and the
# two lanes differ by exactly the loop commits (+ 4 lines of doctor.py/
# user_args.py whitelist + the settings-register regeneration).
#
# HIP. The loop kernel (engine/src/kernels/cuda/loop_adapter.cu, 1380 lines)
# lives in the shared kernel library the HIP build compiles like every other
# .cu — verified compiling and running on gfx1151 (Strix Halo, 2026-12-03,
# engine 0.1.70, same UD-IQ4_XS base, DFlash2 drafting, 47-51 tok/s at T=2).
# gfx1201 uses this tree's established HIP path; the sm120-only inkling2
# additions in the base commits are not in the `strata` target.
#
# SERVE PAIRING. The fork's serve layer is REQUIRED, not optional: the loop
# flags reach the engine through strata_control/user_args.py's whitelist, which
# upstream does not have yet. installPhase below therefore installs the FORK's
# terminal/serve + strata_control (identical to v0.2.23's except the whitelist
# line, the doctor.py line and the settings register — verified against the
# v0.2.23...aebf1cf file diff: terminal/serve/** untouched).
#
# ADAPTER. /models-nvme/looped-flash-next/ (scripts/fetch-looped-flash-next.sh,
# pinned commits + sha256): sliderforthewin's merged v3.1 ckpt live (measured
# faster than the original on the Halo box, 51.3 vs 48.2 tok/s), alesha-pro's
# original beside it for adapter A/B. The engine reads the sibling .json for
# core_start/core_end/t_max/lora_alpha — nothing to configure here beyond the
# path in ./strata.nix.

# The two fp16-overflow clamps and the retryable-guard rewrite are carried from
# ./strata-package.nix VERBATIM: none of the four patched files (kv_q8.cu,
# prefill/kernels.cu, the installed serve/server.py) appear in the
# v0.2.23...aebf1cf diff, so every anchor still matches, and --replace-fail
# fails the build loudly if that ever stops being true.
{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  pkg-config,
  makeWrapper,
  python3,
  rocmPackages,
}:

let
  # Same set as ./strata-package.nix (the serve tree is v0.2.23's + one
  # whitelist line, so the module-level third-party set is unchanged).
  serverPython = python3.withPackages (
    ps: with ps; [
      jinja2
      regex
      pillow
      psutil
      numpy
    ]
  );
in
stdenv.mkDerivation (finalAttrs: {
  pname = "strata";
  version = "0.2.23-looped-aebf1cf";

  src = fetchFromGitHub {
    owner = "alesha-pro";
    repo = "Strata";
    rev = "aebf1cfa9b408e11e967a2c99fe2da5440665908";
    hash = "sha256-NXpgq1jwYnBvYq4tAobyVBXabpTszrvxJCG/Fd/Qpps=";
  };

  cmakeDir = "../engine";

  nativeBuildInputs = [
    cmake
    pkg-config
    makeWrapper
  ];

  # Build-time ROCm only; at runtime the engine maps ./rocm10-runtime.nix via
  # the config's lib_dirs (see ./strata.nix) — same story as every other lane.
  buildInputs = [
    rocmPackages.clr
    rocmPackages.hipblas
    rocmPackages.rocblas
    rocmPackages.hipblaslt
  ];

  cmakeFlags = [
    "-DSTRATA_ENABLE_CUDA=OFF"
    "-DSTRATA_ENABLE_HIP=ON"
    "-DSTRATA_BUILD_TESTS=OFF"
    "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
    "-DCMAKE_HIP_ARCHITECTURES=gfx1201"
    "-DCMAKE_PREFIX_PATH=${
      lib.makeSearchPath "lib/cmake" [
        rocmPackages.clr
        rocmPackages.hipblas
        rocmPackages.rocblas
        rocmPackages.hipblaslt
      ]
    }"
  ];

  # Only the qwen `strata` binary (+ its link deps), as in ./strata-package.nix.
  buildPhase = ''
    runHook preBuild
    cmake --build . --target strata --parallel $NIX_BUILD_CORES
    runHook postBuild
  '';

  postPatch = ''
    # (1) the int8 KV cache block scale, decode path (--kv int8) — see
    # ./strata-package.nix for the full why.
    substituteInPlace engine/src/kernels/cuda/kv_q8.cu \
      --replace-fail 'const uint16_t sbits = f16_from_f32(amax / 127.0f);' \
                     'const uint16_t sbits = f16_from_f32(fabsf(amax / 127.0f) > 65504.0f ? (amax < 0.0f ? -65504.0f : 65504.0f) : amax / 127.0f);'

    # (2) the prompt path's int8 KV append (kv_append_kernel).
    substituteInPlace engine/src/prefill/kernels.cu \
      --replace-fail 'const uint16_t sb = hf(amax / 127.0f);' \
                     'const uint16_t sb = hf_sat(amax / 127.0f);'
  '';

  # strata-vision: same CPU encoder as the main lane (terminal/tools/vision is
  # untouched by the fork), same PORTABLE=ON reasoning as ./strata-package.nix.
  postBuild = ''
    cmake -S ${finalAttrs.src}/terminal/tools/vision -B build-vision \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_COMPILER=$CC -DCMAKE_CXX_COMPILER=$CXX \
      -DSTRATA_VISION_CUDA=OFF \
      -DSTRATA_PORTABLE=ON
    cmake --build build-vision --target strata-vision --parallel $NIX_BUILD_CORES
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin $out/share/strata
    strata_bin=strata; [ -x "$strata_bin" ] || strata_bin=build/strata
    install -Dm755 "$strata_bin" $out/bin/strata
    install -Dm755 build-vision/bin/strata-vision $out/bin/strata-vision

    # The FORK's serve layer (see SERVE PAIRING in the header): the loop flags
    # are whitelisted by its strata_control/user_args.py, which upstream 0.2.23
    # lacks — pairing serve and engine from this src is load-bearing.
    cp -r ${finalAttrs.src}/terminal/serve ${finalAttrs.src}/terminal/tools \
          ${finalAttrs.src}/terminal/data ${finalAttrs.src}/terminal/strata_control \
          ${finalAttrs.src}/terminal/strata_cli $out/share/strata/

    # Retryable-guard rewrite (identical to ./strata-package.nix; the anchor
    # verified unique on the fork's server.py, which equals v0.2.23's).
    substituteInPlace $out/share/strata/serve/server.py \
      --replace-fail '            error = {"type": kind, **({"code": code} if code else {}), "message": message}' \
                     '            error = {"type": kind, **({"code": code} if code else {}), "message": message if str(message).startswith("server error") else "server error: " + str(message)}'

    makeWrapper ${serverPython}/bin/python3 $out/bin/strata-server \
      --add-flags "-m serve.server" \
      --set PYTHONPATH "$out/share/strata"
    runHook postInstall
  '';

  meta = {
    description = "Strata 0.2.23+looped qwen engine (Looped Qwen3.8-Flash-Next: recurrent-depth --loop-adapter, HIP/gfx1201) + fork serve layer + strata-vision";
    homepage = "https://github.com/alesha-pro/Strata/tree/feat/looped-qwen4exp";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "strata-server";
  };
})
