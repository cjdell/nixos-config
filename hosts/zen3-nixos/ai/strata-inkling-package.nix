# Strata 0.2.23, INKLING-ONLY build: the `strata-inkling` shape engine + its
# serve layer, for the Inkling-2-Mini swap lane (./inkling.nix).
#
# WHY A SECOND STRATA PACKAGE (and why 0.2.23, not "bump everything").
# Inkling 2 Mini support landed in Strata 0.2.19 (2026-11-22) as its own shape
# engine, `strata-inkling` (engine/src/inkling2, component `inkling2`, CMake
# target ON by default), with a dedicated HIP backend for RDNA4
# (src/inkling2/hip, gfx1200/gfx1201 in its arch list). 0.2.23 (2026-11-27,
# inkling engine 0.1.70) is THE R9700 release: upstream's own table puts
# SQ-20 decode at 72.6-72.9 -> 136.7-150.2 tok/s on this exact card, DFlash 2
# drafting on by default for RDNA2/3/4 + R9700, fast mode on by default for
# the R9700, the re-laid-out 16 KiB "v2" model files, "#7226: with
# --parallel 2, two long Inkling chats keep their slots", and the engine no
# longer hanging at shutdown (our swap lifecycle stops/starts this unit
# between lanes). The 0.1.71 multi-user/determinism gains are NVIDIA-only.
#
# The MAIN lane (strata.service, Qwen3.8-Flash-Next) stays pinned at
# 0.2.13.1+engine 0.1.59.1: our upstream issue #6420 (the layers 18-22
# prefill spin that killed 0.2.15/0.2.17; docs/strata-prefill-stall-2026-11-20.md)
# was closed 2026-11-26 by the FORMAT bot as housekeeping, NOT as fixed -
# no engine work has landed for it (nothing in the 0.2.18..0.2.23 notes).
# Re-test Flash-Next on 0.1.6x/0.1.70 before unpinning the main lane; the
# 0.2.20 HIP rework (unified Wave32 WMMA prefill, the #879 65,535
# grid-dimension fix) is exactly where such a spin would have moved or died.
#
# WHAT THIS PACKAGE SKIPS vs strata-package.nix (0.2.13.1):
#   * the `strata` qwen-engine binary - buildPhase builds ONLY the
#     `strata-inkling` target (no llama fetch either: tools/vision stays
#     unbuilt, because strata-inkling reads images IN-PROCESS from
#     Inkling-2-Mini-Vision-v2.strata, not via the strata-vision helper);
#   * strata-kernel-audit.diff (audits the qwen grouped-expert kernels only);
#   * the kv_q8.cu / prefill/kernels.cu int8-KV clamps (qwen-engine files;
#     inkling's KV is fp16/fp8, and those paths are not in the strata-inkling
#     target);
#   * -DSTRATA_PREFILL_MMQ (gone from the engine since the 0.2.16 re-layout -
#     see the port that proved this build shape in git: c905142).
#
# NO C++ PATCHES ANY MORE (was: inkling-conversation-park.diff, deleted in
# the v0.2.23 bump, last present at c3befbcf). It taught the engine to park
# an IDLE slot's K/V in pinned host RAM; the lane now runs parallel = 1,
# where that code never fired (the file's own measurements: zero
# "[ink-ckpt] parked slot" lines even with two slots), and 0.2.23 adds
# upstream's own --parallel 2 slot-keeping (#7226). Porting it to 0.1.70
# needed 3 rewritten C++ hunks to re-enable a no-op - the one-line re-enable
# is to restore the diff from c3befbcf (it applied 9/12 clean on 0.2.23 and
# the 3 rejects sit in the serve/park plumbing, not the kernels).
#
# RUNTIME ROCm is the same story as the main lane (rocm10-runtime.nix via
# lib_dirs in ./inkling.nix's run config): nixpkgs' clr is link/header-only
# at build time; at runtime child_env() prepends the ROCm 10.0.0 libs. The
# 9070 XT community bench inside this very tree
# (docs/bench-results/2026-11-22-community-rx-9070-xt/) ran strata-inkling
# 0.1.66 happily on gfx1201 Linux.
#
# Build standalone: nix build .#strata-inkling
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
  # serve/server.py imports jinja2 + regex at module scope and treats
  # pillow/psutil/numpy as optional; verified by an AST scan of every module
  # serve reaches in 0.2.21 and re-checked against 0.2.23's serve tree (the
  # module-level third-party set is identical - serve/server_parts/anthropic_api.py
  # and the whole inkling_kind/inkling_family/inkling_fit chain stay
  # stdlib-only; `anthropic`, `zstandard`, `rich`, `textual` appear only in
  # function bodies or Terminal-only files). Same set as ./strata-package.nix.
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
  pname = "strata-inkling";
  version = "0.2.23";

  # v0.2.23 (2026-11-27, tag 4560d03) - app/Terminal 0.2.23, Control and the
  # Inkling engines 0.1.70 (NVIDIA's inkling engine went to 0.1.71 on the
  # 28th; AMD/Intel/Mac stay 0.1.70). The Linux Qwen engine is 0.1.69 here -
  # NOT built for this package (see the header).
  src = fetchFromGitHub {
    owner = "Niko1221";
    repo = "Strata";
    rev = "refs/tags/v0.2.23";
    hash = "sha256-s6Kuz3JIDdygNCMpvCtJZlkpjpyK6bwUKFVcTfQQXp8=";
  };

  # 0.2.16 moved the tree into engine/ app/ terminal/ tools/; the cmake hook
  # cd's into build/ first, so the path is relative to build/ (port proven on
  # 0.2.17 in git: c905142).
  cmakeDir = "../engine";

  nativeBuildInputs = [
    cmake
    pkg-config
    makeWrapper
  ];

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
    # Only the inkling shape engine is wanted (both default ON; naming them
    # keeps the intent legible and the qwen-engine compile off the critical
    # path - the binary itself is never installed). 0.2.23 also adds
    # STRATA_BUILD_SPLIT (sFNX, multi-card): default OFF, untouched.
    "-DSTRATA_BUILD_INKLING=ON"
    "-DSTRATA_BUILD_INKLING2=ON"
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

  # Build ONLY strata-inkling (add_subdirectory(src/inkling2) -> target in
  # src/inkling2/). The default buildPhase would compile the whole qwen
  # engine first for nothing.
  buildPhase = ''
    runHook preBuild
    cmake --build . --target strata-inkling --parallel $NIX_BUILD_CORES
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin $out/share/strata

    ink_bin=src/inkling2/strata-inkling
    [ -x "$ink_bin" ] || ink_bin=build/src/inkling2/strata-inkling
    [ -x "$ink_bin" ] || { echo "strata-inkling binary not found"; exit 1; }
    install -Dm755 "$ink_bin" $out/bin/strata-inkling

    # The serve layer (python -m serve.server) imports the Terminal's
    # strata_control + strata_cli at module scope; tools/ holds
    # inkling_tokenizer.py (reachable via server.py's sys.path insert of
    # ROOT/tools; ./inkling.nix's tokenizer oneshot uses it too).
    #
    # Relative to the build dir, NOT ${finalAttrs.src}: `patches` would be
    # applied to the unpacked tree, so ${finalAttrs.src}/terminal/... would
    # install the PRISTINE Python (the C++ half compiles from the build dir,
    # so a mixed build compiled engine patches and shipped the unpatched
    # serve). There are no `patches` here any more; the serve-level fixes
    # live in ./strata-inkling-serve.nix and must keep reading THIS tree.
    cp -r ../terminal/serve ../terminal/tools \
          ../terminal/data ../terminal/strata_control \
          ../terminal/strata_cli $out/share/strata/

    # Pi's agent-level retry classifies from the error TEXT; prefix
    # post-stream failures with "server error" so a dead/restarted engine
    # reads as retryable (same local tweak as ./strata-package.nix; the
    # single _chat_failed funnel anchor re-checked UNIQUE on v0.2.23 -
    # serve/server.py:8538, inside def _chat_failed).
    substituteInPlace $out/share/strata/serve/server.py \
      --replace-fail '            error = {"type": kind, **({"code": code} if code else {}), "message": message}' \
                       '            error = {"type": kind, **({"code": code} if code else {}), "message": message if str(message).startswith("server error") else "server error: " + str(message)}'

    makeWrapper ${serverPython}/bin/python3 $out/bin/strata-server \
      --add-flags "-m serve.server" \
      --set PYTHONPATH "$out/share/strata"
    runHook postInstall
  '';

  meta = {
    description = "Strata 0.2.23 strata-inkling shape engine (Inkling-2-Mini, HIP/gfx1201, engine 0.1.70) + serve layer";
    homepage = "https://github.com/Niko1221/Strata";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "strata-server";
  };
})
