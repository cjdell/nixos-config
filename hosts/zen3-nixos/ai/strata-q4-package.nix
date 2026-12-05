# Strata Qwen4-35B-A3B (q4_lite) — PR Niko1221/Strata#7774 (saatvik-viniak:
# qwen4-35b-a3b @ ac85058cad20, base main 781d7d55 = the v0.2.25 tree,
# engine 0.1.73) for the R9700 (HIP/gfx1201) — the q4 lane
# (./strata.nix models.qwen4-35b-a3b, strata-qwen4-35b-a3b.service, :8101).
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
# WHY THE PR BRANCH AND NOT A RELEASE. As of 2026-12-04 #7774 is still OPEN
# (v0.2.25 predates the model by hours; the follow-up PRs #7782/#7783/#7784
# are the serve-template / --n-layer / intake polish landing on main around
# it). This pin is the documented, benchmarked branch (docs/QWEN4_35B.md in
# the tree: 100.6-104.3 tok/s chat decode, 2,550-4,756 tok/s prefill on
# V100s, 1M-context needle correct, MTP sidecar +15 % chat / +27 % agent).
# Revert/retire: when upstream ships q4_lite in a tag, this file becomes the
# same fetchFromGitHub at refs/tags/v0.2.26 (or whatever carries it) and the
# PR-branch comment block goes away — same path the inkling/looped lanes
# took. Track #7773/#7774.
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
  version = "0.2.25-q4-pr7774";

  # saatvik-viniak:qwen4-35b-a3b, PR #7774 head, on main 781d7d55 (v0.2.25).
  src = fetchFromGitHub {
    owner = "saatvik-viniak";
    repo = "Strata";
    rev = "ac85058cad203cbd5aa2ea726fe2156a162eb0ef";
    hash = "sha256-VuzC71cRxHVhtdwGKqOX70DdnkjyOgnUnTvj86hCraM=";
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
    # ./strata-package.nix for the full why.
    substituteInPlace engine/src/kernels/cuda/kv_q8.cu \
      --replace-fail 'const uint16_t sbits = f16_from_f32(amax / 127.0f);' \
                     'const uint16_t sbits = f16_from_f32(fabsf(amax / 127.0f) > 65504.0f ? (amax < 0.0f ? -65504.0f : 65504.0f) : amax / 127.0f);'

    # (2) the prompt path's int8 KV append (kv_append_kernel).
    substituteInPlace engine/src/prefill/kernels.cu \
      --replace-fail 'const uint16_t sb = hf(amax / 127.0f);' \
                     'const uint16_t sb = hf_sat(amax / 127.0f);'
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
