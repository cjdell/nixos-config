# Strata Qwen4-35B-A3B (q4_lite) — official upstream tag v0.2.29
# (Niko1221/Strata @ 3f72fa2) for the R9700 (HIP/gfx1201) — the q4 lane
# (./strata.nix models.qwen4-35b-a3b, strata-qwen4-35b-a3b.service, :8101).
# Qwen4 intake merged into main in v0.2.26; the AMD HIP engine reached 0.1.74.1
# (long-chat crash fix #7884) then 0.1.75.1/0.1.76 (Qwen4 reads long prompts
# 1.5-4x faster, incl. a Radeon RX 9000 prompt-reading fix). v0.2.29 adopts
# Qwen's updated MTP draft layer (republished 2026-12-07; upstream measured
# +7-10 % decode on an R9700). DFlash2 in Strata is NVIDIA-only as of 0.2.29;
# open PRs #9165 (gfx12 ROUTE_WIN/Q8_PACKED + parallel_stack_table, +39-49 %
# at c=6) and #9169 (gfx12 DFlash2 defaults) are the ones to re-check when
# they merge. Revert = this file's git history (the #7774 PR pin ran 12-04 to
# 12-11).
#
# WHAT THIS IS. Qwen4-35B-A3B (released 2026-12-03, Apache-2.0) is the first
# public model on the `qwen4exp` architecture at the `q4_lite` SHAPE: the same
# hybrid family as Qwen3.8-Flash-Next (Gated DeltaNet + Qwen Sparse Attention
# + 256-expert MoE + hyper-connections + PLE n-gram table + MTP), but at
# hidden 2048 / 40 trunk layers / 16:2 heads / 30 GDN + 10 QSA / ff 512 /
# HC rank 256 instead of Flash-Next's 48-layer q4_deep trunk. The engine
# already had the shape (engine/include/strata/core/geometries/q4_lite.hpp);
# what #7774 adds is the zero-day intake:
#   * the artifact guard took `block_count` at face value and refused the
#     published file (41 blocks = 40 trunk + blk.40, the in-file MTP tail);
#     read_geometry now derives the trunk via `nextn_predict_layers`.
#   * llama.cpp's MERGED tensors (attn_qkv_gate, ssm_beta_alpha,
#     hc_*_down_inject) are split at row boundaries by tools/qwen4_split_gguf.py
#     into a 40-block trunk-view GGUF (quantized rows are self-contained, so
#     the parts are byte-exact slices — no re-quantization).
#   * the `qwen4` pre-tokenizer (same vocab/merges as qwen35 + ignore_merges).
#   * qsa_pattn compiled for the 2:16 G ratio (was pinned to 12 for q4_deep).
#   * tools/mtp_qwen4_rt.py converts the published MTP/mtp-Qwen4-35B-A3B-Q8_0
#     sidecar (41-block nextn.hc_* layout) into the core/mtp.cpp drafter
#     runtime the engine already speaks — no engine-side MTP format change.
#
# WHY A SEPARATE PACKAGE (and not a bump of ./strata-package.nix). The build
# pins ONE geometry: -DSTRATA_GEOMETRY=q4_lite compiles the 40-layer trunk
# kernels; the main lane's 48-layer q4_deep qwen4exp run line lives on
# 0.2.13.1/engine 0.1.59.1 (./strata-package.nix), and the looped lane on the
# 0.1.70 fork. One unit, one binary: this build cannot move a Qwen3.8 answer
# by one token, exactly the isolation rule from ./strata-q36-package.nix.
#
# WHY THE TAG. #7774 merged and upstream shipped Qwen4 in v0.2.26; v0.2.29 is
# the latest tag (Dec 8). Note #8641: RX 7900 XTX (gfx1100) Compact/Ultra HIP
# launch failures in 0.2.28-0.2.29 — gfx1100-specific; the R9700 passed the
# 36/36 prompt quality gate from 0.2.26 on. The engine's q4_lite shape now
# also carries upstream's q4_opt.hpp decode/prefill speed-ups (ported from
# alesha-pro/Strata qwen4-opt) and the Loop add-on (off by default here).
#
# WHAT THIS PACKAGE SKIPS vs ./strata-package.nix: the #879 kernel-audit
# diff (Qwen3.8 grouped-expert files; STRATA_KERNEL_AUDIT=1 from ./strata.nix
# is simply unread here) and strata-vision — the lane started text-only, and
# pictures (ON since 2026-12-05 in ./strata.nix) come from the MAIN lane's
# strata-vision via `visionPackage` rather than a third encoder build. The
# Qwen4 mmproj-BF16 is the same qwen4exp ViT family as Flash-Next's, so the
# main lane's reader reads it unchanged.
#
# The two fp16-overflow clamps and the retryable-guard rewrite are carried
# from ./strata-package.nix VERBATIM (as in ./strata-looped-package.nix):
# neither kv_q8.cu nor prefill/kernels.cu nor serve/server.py appears in the
# 7774 file list, so every anchor still matches, and --replace-fail fails the
# build loudly if that ever stops being true.
#
# Build standalone: nix build .#strata-q4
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
  # Same serve deps as the other 0.2.16+-era lane packages.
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
  version = "0.2.29-q4";

  # Official q4_lite engine, tag v0.2.29 (AMD HIP engine generation 0.1.75/0.1.76).
  src = fetchFromGitHub {
    owner = "Niko1221";
    repo = "Strata";
    rev = "3f72fa282604d2405e00a73c928c5076bc0c0df0";
    hash = "sha256-R6x4TS2vj+8aZYD5hf2Jh5QJ5G9BGKelgNyRwxhM6f0=";
  };

  # The cmake hook cd's into build/ first, so this is relative to build/.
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
    # The q4_lite shape (40-layer trunk, hidden 2048, 16:2 heads): the
    # geometry the PR's docs/QWEN4_35B.md build line names. This is WHY the
    # lane needs its own binary — the main lane's q4_deep kernels are a
    # different shape constant.
    "-DSTRATA_GEOMETRY=q4_lite"
    # Native (IQ/K) expert support through the vendored ggml-cpu: the PR's
    # build line sets it, and it is what reads the UD-Q4_K_XL expert types.
    "-DSTRATA_NATIVE_EXPERTS=ON"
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

  # Only the q4 `strata` binary (+ its link deps). The default buildPhase
  # would also compile tests and the other engine targets for nothing.
  buildPhase = ''
    runHook preBuild
    cmake --build . --target strata --parallel $NIX_BUILD_CORES
    runHook postBuild
  '';

  postPatch = ''
    # (1) the int8 KV cache block scale, decode path (--kv int8) — see
    # ./strata-package.nix for the full why. Upstream now branches the divisor
    # on --kv fp8 (STRATA_KVF8_IS) but still does not saturate the fp16 scale;
    # amax is already an absolute value, so fminf is the clamp. Matches BOTH
    # occurrences (HIP and CUDA bodies).
    substituteInPlace engine/src/kernels/cuda/kv_q8.cu \
      --replace-fail 'const uint16_t sbits = f16_from_f32(amax / (STRATA_KVF8_IS(fp8) ? kKvFp8Max : 127.0f));' \
                     'const uint16_t sbits = f16_from_f32(fminf(amax / (STRATA_KVF8_IS(fp8) ? kKvFp8Max : 127.0f), 65504.0f));'

    # (2) the prompt path's int8 KV append (kv_append_kernel); hf_sat is
    # defined upstream in this same file (HIP branch).
    substituteInPlace engine/src/prefill/kernels.cu \
      --replace-fail 'const uint16_t sb = hf(amax / (STRATA_KVF8_IS(fp8) ? strata::kernels::kKvFp8Max : 127.0f));' \
                     'const uint16_t sb = hf_sat(amax / (STRATA_KVF8_IS(fp8) ? strata::kernels::kKvFp8Max : 127.0f));'
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin $out/share/strata
    strata_bin=strata; [ -x "$strata_bin" ] || strata_bin=build/strata
    [ -x "$strata_bin" ] || strata_bin=$(find . -type f -name strata -perm -u+x | head -1)
    install -Dm755 "$strata_bin" $out/bin/strata

    # The serve layer + tools from the PR tree: the packer/splitter/MTP
    # converter (qwen4_split_gguf.py, iq_pack.py, make_profile.py --n-layer,
    # mtp_qwen4_rt.py) live in terminal/tools and are what
    # scripts/repack-strata-qwen4-35b-a3b.sh runs, and the strata_control
    # half is the PR's reworked drafting.py — engine and serve pair by
    # construction, same rule as every other lane package.
    cp -r ../terminal/serve ../terminal/tools \
          ../terminal/data ../terminal/strata_control \
          ../terminal/strata_cli $out/share/strata/

    # Retryable-guard rewrite (identical to ./strata-package.nix; the anchor
    # is untouched by #7774's file list).
    substituteInPlace $out/share/strata/serve/server.py \
      --replace-fail '            error = {"type": kind, **({"code": code} if code else {}), "message": message}' \
                     '            error = {"type": kind, **({"code": code} if code else {}), "message": message if str(message).startswith("server error") else "server error: " + str(message)}'

    makeWrapper ${serverPython}/bin/python3 $out/bin/strata-server \
      --add-flags "-m serve.server" \
      --set PYTHONPATH "$out/share/strata"
    runHook postInstall
  '';

  meta = {
    description = "Strata 0.2.25+qwen4 q4_lite engine (Qwen4-35B-A3B via PR #7774, HIP/gfx1201) + serve layer + qwen4_split_gguf/mtp_qwen4_rt tools";
    homepage = "https://github.com/Niko1221/Strata/pull/7774";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "strata-server";
  };
})
