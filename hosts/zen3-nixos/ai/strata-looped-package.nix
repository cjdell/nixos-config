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
# WHY A FORK AND NOT UPSTREAM. PR Niko1221/Strata#7673 upstreamed the loop
# add-on onto main on 2026-12-04 (first shipped in v0.2.26, with per-request
# loop_passes overrides, --loop-direct-t1 and think-gated LoopCD), so the
# retirement path is OPEN — but not yet takeable: the fork then merged four
# community fixes on 2026-12-07 (d16b9bb), and the two that decide OUTPUT
# QUALITY are not in upstream v0.2.30 — verified: its loop_adapter.cu has no
# vhead_reorder/ck_sgemm and its prefill.cpp:5720 still passes the shadowed
# `(int) C` to loop_lora_add. Retiring to ./strata-package.nix + 3 flags today
# would reintroduce both. Track the fork->upstream back-merge; when it lands,
# this package becomes a flag in ./strata-package.nix and this file goes away.
#
# BASE. d16b9bb (2026-12-07) = aebf1cfa (2026-12-01, upstream main 8db8753d +
# six loop/docs commits) + the four 12-07 fixes, two of which are correctness
# in the looped path itself: PR #16 uploads the GDN LoRAs in the GGUF's TILED
# value-head order (the HF order paired value head v with the wrong key head,
# so 46 of 48 value heads in EVERY looped GDN layer carried another head's
# weights; the load line now reads vheads=tiled, STRATA_LOOP_VHEAD_ORDER=asis
# A/Bs the old order, tools/loop_vhead_check.py proves the permutation);
# 32e7cef passes ssm_conv_channels as the kGdnQkv LoRA row stride in
# Prefill::run_impl (a local chunk C shadowed the file-scope constexpr, so
# cublasSgemm got a bad lda, returned INVALID_VALUE — unchecked then — and the
# GDN qkv LoRA delta was SILENTLY SKIPPED on the prompt path; all nine SGEMMs
# now go through ck_sgemm and report lda/ldb/ldc), PR #9 clamps
# --lookup-max-t to kVerifyMaxT with --loop-adapter (this one IS upstream) and
# PR #5 captures _mtp_hidden_buffer for the MTP drafter (1.4% -> 64.4%
# acceptance — but in vllm_looped_qwen38's python only, NOT this engine, so
# our DFlash2 numbers stand). The branch base is still main 8db8753d, so the
# Linux qwen engine stays 0.1.70 — the same one the main lane runs.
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
# v0.2.23...d16b9bb file diff: terminal/serve/** untouched).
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
# v0.2.23...d16b9bb diff (the 12-07 commits touched loop_adapter.cu,
# prefill.cpp, generate.cpp, docs and the plugin), so every anchor still
# matches, and --replace-fail fails the build loudly if that ever stops being
# true.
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
  version = "0.2.23-looped-d16b9bb";

  src = fetchFromGitHub {
    owner = "alesha-pro";
    repo = "Strata";
    rev = "d16b9bb920a648328437424c3fd496b28634b715";
    hash = "sha256-Wrp2HisgIQeosjGEi0IVyyiI65yCLBeht1Albeuw73k=";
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
