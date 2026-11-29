# Strata (https://github.com/Niko1221/Strata) for the R9700 (gfx1201) - the
# MAIN lane: Qwen3.8-Flash-Next on engine 0.1.70 (/v1/status value verified
# live on 2026-11-29: "engine": "0.1.70" - the release manifest's 0.1.69 for
# the Linux Qwen engine was re-bumped in the same 0.2.23 cut).
#
# ⚠️ BLEEDING-EDGE RE-TEST (2026-11-29). This pin was DELIBERATELY held at
# 0.2.13.1 / engine 0.1.59.1 for nine days because engines 0.2.15 (0.1.61) and
# 0.2.17 (0.1.63) reproduced upstream issue #6420 here - the layers 18-22
# prompt-read spin that trips the engine's own #29 watchdog (`exit -6`,
# `done: 0 tokens … (error)`) on long real-text re-reads, ~50 % of big reads on
# 2026-11-20 (docs/strata-prefill-stall-2026-11-20.md). #6420 was closed
# 2026-11-26 by the FORMAT bot as HOUSEKEEPING, NOT as fixed: nothing in the
# 0.2.18..0.2.23 notes touches that class, and the ten commits between the
# v0.2.23 tag and main HEAD 8db8753d are all inkling2/CUDA, Windows console and
# settings-register work - none touch the qwen engine, whose Linux version is
# 0.1.70 on both. So this bump RE-EXPOSES the live Flash-Next lane to #6420 on
# purpose, as the "re-test Flash-Next on 0.1.6x/0.1.70 before unpinning the main
# lane" that docs/strata-prefill-stall-2026-11-20.md and strata-inkling-package.nix
# both ask for. ONE-LINE REVERT to the known-good pin: `git revert` this commit
# back to 3e3ec20's strata-package.nix (0.2.13.1+main-13eedf55). After deploy,
# watch `journalctl -u strata | grep -c 'no progress for'` and the layers 18-22
# stall report; the safety net is `STRATA_WATCHDOG_S` and, if a stall bites, the
# documented remedy `drafting = "mtp"` in ./strata.nix (the one line upstream
# recommends for gfx1201 prompt stalls, which we have never actually tested).
#
# Strata is NOT a llama.cpp wrapper: it is its own ggml-based engine. The
# hottest MoE experts of Qwen3.8-Flash-Next stay on the GPU, all of them live
# in system RAM, cold ones are computed on the CPU, and a drafter (DFlash2 here,
# see ./strata.nix) "guesses" tokens the big model then verifies in one pass.
# That is what makes the ~94 GB UD-IQ4_XS-v31 model usable on a 32 GiB card
# (measured ~45-62 tok/s on an R9700; see upstream docs/AMD_HIP.md, "RDNA4").
#
# This builds the qwen `strata` engine for HIP/gfx1201 and bundles the Python
# serve layer, plus `strata-vision` (the image encoder of the multimodal path,
# see the postBuild note below). Model data (GGUF, pack, expert-profile, DFlash2
# pack, mmproj) is NOT in the store except the profiles under data/: it is
# prepared once by hand and named by a JSON run config (see ./strata.nix).

# WHY 0.2.23 IS THE "BLEEDING EDGE" HERE (not main HEAD). v0.2.23 (4560d037,
# 2026-11-27) is the newest tag and the exact tree ./strata-inkling-package.nix
# and ./strata-q36-package.nix already build from, so the source is one shared
# copy in the store (identical fetchFromGitHub hash). AGENTS.md itself names
# 0.2.23 "the bleeding edge" (what the inkling lane was bumped to on 2026-11-28).
# main HEAD (8db8753d) is 10 commits newer but for Flash-Next it is the SAME
# qwen engine 0.1.70 (its commits are inkling2/CUDA + Windows + settings-register
# regeneration), so the clean reproducible tag is the right target, exactly as
# the "0.2.10 (bleeding edge, tag == main)" precedent did when tag and main
# agreed.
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
  # serve/server.py needs jinja2 (chat template) and regex (tokenizer);
  # pillow (WebP image parts) and psutil (Monitor) are optional; numpy is
  # only used by the one-time pack tools, bundled for convenience. Re-checked
  # against the 0.2.23 serve tree: the module-level third-party set is identical
  # to 0.2.13.1's (the same set as ./strata-inkling-package.nix and
  # ./strata-q36-package.nix, which run the same serve layer off this same tree)
  # - serve/server_parts/anthropic_api.py and the whole inkling_kind/
  # inkling_family/inkling_fit chain stay stdlib-only, `anthropic`/`zstandard`/
  # `rich`/`textual` appear only in function bodies or Terminal-only files, and
  # jsonschema/referencing stay a lazy optional import in serve/structured.py
  # (absent -> "one JSON object" only; the live /v1/status reports json_schema
  # anyway - serve has its own validator). So serverPython is unchanged.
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
  version = "0.2.23";

  # v0.2.23 (2026-11-27, tag 4560d037) - app/Terminal 0.2.23, Control and the
  # inkling engines 0.1.70, Linux Qwen engine 0.1.69 per the release manifest -
  # but the binary built from this tag reports "engine": "0.1.70" on
  # /v1/status (verified live 2026-11-29 18:23), which is the number to trust.
  # Hash identical to ./strata-inkling-package.nix (same fetch), so no new
  # download once that lane has been built on this box.
  src = fetchFromGitHub {
    owner = "Niko1221";
    repo = "Strata";
    rev = "refs/tags/v0.2.23";
    hash = "sha256-s6Kuz3JIDdygNCMpvCtJZlkpjpyK6bwUKFVcTfQQXp8=";
  };

  # THE 0.2.16 TREE RE-LAYOUT is why this is a port, not a rev bump: the engine
  # moved from the top level into engine/, and app/Terminal/serve into terminal/
  # (+ app/). The nixpkgs cmake hook cd's into build/ before configuring, so the
  # source dir is RELATIVE to build/ (it defaults to ".." for exactly that
  # reason). Port proven on 0.2.17 in git c905142, carried to 0.2.23 unchanged.
  cmakeDir = "../engine";

  nativeBuildInputs = [
    cmake
    pkg-config
    makeWrapper
  ];

  # The default rocmPackages scope (all gfx targets, incl. gfx1201) so those
  # derivations hit the binary cache; our own code is compiled for gfx1201 alone
  # below. Build-time only: the version nixpkgs carries moves and does not matter
  # at runtime - the engine maps libamdhip64/rocblas/hipblaslt from
  # ./rocm10-runtime.nix via lib_dirs, and `cat /proc/<engine>/maps | grep -c
  # rocm10-runtime` is the proof (0 mapped files from nixpkgs' ROCm).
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
    # -DSTRATA_PREFILL_MMQ is GONE since the 0.2.16 re-layout: the engine no
    # longer carries ggml's MMQ prompt library (upstream ships
    # tools/check_no_mmq.py), and passing an option CMake does not declare is at
    # best a warning, so the flag is dropped (same finding as
    # ./strata-inkling-package.nix / ./strata-q36-package.nix, proven in c905142).
    # No -DSTRATA_GGML_DIR either (gone since 0.2.13): the engine builds the ggml
    # vendored in engine/third_party/strata-ggml.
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

  # build ONLY the qwen `strata` binary + its link deps (engine/cmake/
  # strata_gpu_engine.cmake: `add_executable(strata src/program/generate.cpp)`,
  # links strata_qwen35 for the family switch). The default buildPhase would also
  # compile strata-q36 / strata-inkling executables this lane never installs -
  # same scoping as the inkling/q36 packages, pointed the other way.
  buildPhase = ''
    runHook preBuild
    cmake --build . --target strata --parallel $NIX_BUILD_CORES
    runHook postBuild
  '';

  # NO KERNEL AUDIT PATCH on the bleeding edge. strata-kernel-audit.diff is the
  # #879 grouped-expert instrumentation we carry, re-based onto every 0.2.x pin
  # through 0.2.13.1 / main-13eedf55. It is written against the OLD top-level
  # src/ tree and must be re-based onto engine/src/... to land on 0.2.18+ - not
  # done for this experiment. It is AUDIT ONLY (every hunk behind
  # STRATA_KERNEL_AUDIT, and the STRATA_KERNEL_AUDIT=1 the ./strata.nix env still
  # sets is simply unread without it), so the engine is valid without it: it is
  # diagnostic, NOT a guard. The guard for the repeated-token degeneration is
  # UPSTREAM'S (#1892, on by default, STRATA_NAN_GUARD=0 off): the poisoned window
  # emits nothing, every cached state is dropped so the next request re-reads the
  # prompt from token 0, and serve/server.py retries once. 0.1.43 shipped that;
  # our own guard was removed then and is NOT re-added. Re-base the audit before
  # the next #879 capture; the last rebased file lives at 3e3ec20 (0.2.13.1 pin)
  # and strata-kernel-audit.diff stays in this dir untouched in the meantime.
  # patches = [ ./strata-kernel-audit.diff ];

  # Activation quantizers must keep their fp16 scale and sum finite: a value past
  # fp16's 65504 rounds to +inf, the dequantised dot product then reads inf * 0 =
  # NaN, and a NaN in the residual makes the model answer one token forever -- the
  # degeneracy upstream's guard in serve/server.py exists to end (upstream #606;
  # ggml-org/llama.cpp#23606 is the same defect). Two q8_1/int8 emit sites are
  # STILL unclamped upstream and clamped here: the int8 KV cache block scale,
  # decode (kv_q8.cu) and prompt (prefill/kernels.cu). Never covered by #606 nor
  # by #1448, and the prompt site is the one our incident-2 132,947-token prompt
  # was fixed by. STILL LIVE: we run --kv int8 (./strata.nix engineArgs).
  #
  # VERIFIED AGAINST THE REAL v0.2.23 SOURCE (raw v0.2.23 files, not the
  # changelog), because the 0.2.20 AMD HIP prefill rework was the change most
  # likely to move them: both --replace-fail targets are still UNIQUE and still
  # unclamped. kv_q8.cu's `const uint16_t sbits = f16_from_f32(amax / 127.0f);` is
  # at :55 (exactly once; the file still has no "65504" anywhere). prefill/
  # kernels.cu's `const uint16_t sb = hf(amax / 127.0f);` moved 2558 -> 2624 with
  # the prefill re-layout but is still exactly once, and this file's saturating
  # helper hf_sat is still defined above it (:73, the SwiGLU funnel). The paths
  # are engine/src/... because the whole tree moved under engine/ in 0.2.16.
  postPatch = ''
    # (1) the int8 KV cache block scale, decode path (--kv int8): a 64-value
    # group's amax / 127 is stored fp16, so it saturates to inf past amax = 8.3M
    # and the gather's q * inf = NaN poisons attention for every later token.
    # Clamp to the largest finite half: a block that was finite before is stored
    # bit-for-bit as before (values in (65504, 65520) round to 65504 anyway, and a
    # finite block's |x / d| is at most 127), and a NaN stays NaN so a debug dump
    # still finds it.
    substituteInPlace engine/src/kernels/cuda/kv_q8.cu \
      --replace-fail 'const uint16_t sbits = f16_from_f32(amax / 127.0f);' \
                     'const uint16_t sbits = f16_from_f32(fabsf(amax / 127.0f) > 65504.0f ? (amax < 0.0f ? -65504.0f : 65504.0f) : amax / 127.0f);'

    # (2) the prompt path's int8 KV append (kv_append_kernel), which uses this
    # file's own hf(). hf_sat is the same saturating form already used for the
    # SwiGLU products a few lines above.
    substituteInPlace engine/src/prefill/kernels.cu \
      --replace-fail 'const uint16_t sb = hf(amax / 127.0f);' \
                     'const uint16_t sb = hf_sat(amax / 127.0f);'

    # The retryable-guard rewrite is NOT here: it edits the INSTALLED serve copy
    # (installPhase below), which is taken from the pristine ${finalAttrs.src}, so
    # a rewrite of the build tree's serve/ would never reach the package.
  '';

  # strata-vision: the image encoder for image INPUT (`vision` in the run config;
  # OpenAI image_url parts / Anthropic image blocks -> mtmd -> the engine's GENI
  # prompt path). It is a SEPARATE CMake project under terminal/tools/vision, so
  # the engine build above does not produce it, and upstream's installPhase-less
  # layout means nothing else installs it either. Same shape setup.py uses for an
  # AMD box (build_vision_cpu): CUDA OFF + Release. CUDA OFF is not a shortcut -
  # STRATA_VISION_CUDA is the ONLY GPU backend in that CMakeLists, and
  # docs/AMD_HIP.md is explicit that on HIP images run through the CPU encoder.
  #
  # NO -DLLAMA_DIR since the 0.2.16 layout, CONFIRMED on v0.2.23: the vision
  # CMakeLists defaults LLAMA_DIR to the vendored engine/third_party/strata-llama
  # AND only reads it under STRATA_VISION_ORACLES (the add_subdirectory of llama is
  # behind that gate, OFF here), so strata-vision builds and runs with no
  # llama.cpp fetch at all - unlike the 0.2.13.1 package, which still carried the
  # full llama.cpp checkout for tools/vision. That fetch is now gone.
  #
  # STRATA_PORTABLE=ON (upstream's default, and what the released encoder uses):
  # STRATA_PORTABLE=OFF asks ggml for -march=native, which stdenv's cc wrapper
  # silently DROPS under NIX_ENFORCE_NO_NATIVE, so the "native" build comes out as
  # baseline x86-64 with no AVX2 (measured 80 s to encode one 768-token picture on
  # the 5950X). Portable forces AVX2/FMA/F16C per TU and keeps AVX-512 off, which
  # is docs/DETAILS.md's own "AVX2 (as released)" benchmark row, and stays
  # reproducible. cwd is the engine build dir (the cmake hook cd'd into build/),
  # hence the relative -B and the relative installPhase path; no -G Ninja (no
  # ninja in nativeBuildInputs, so the hook leaves the build on make).
  postBuild = ''
    cmake -S ${finalAttrs.src}/terminal/tools/vision -B build-vision \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_COMPILER=$CC -DCMAKE_CXX_COMPILER=$CXX \
      -DSTRATA_VISION_CUDA=OFF \
      -DSTRATA_PORTABLE=ON
    cmake --build build-vision --target strata-vision --parallel $NIX_BUILD_CORES
  '';

  # Upstream has no install() rules for `strata`; install the binaries and the
  # Python serve layer by hand. `strata-server` is what systemd runs
  # (`python -m serve.server`); the model pack / GGUF / DFlash2 pack / mmproj
  # stay outside the store and are named by --config.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin $out/share/strata
    # Out-of-source build under build/ (cmakeDir = ../engine), so the binary is
    # in build/. Accept both spellings so a future layout tweak fails LOUD at the
    # install instead of silently installing nothing.
    strata_bin=strata; [ -x "$strata_bin" ] || strata_bin=build/strata
    install -Dm755 "$strata_bin" $out/bin/strata
    install -Dm755 build-vision/bin/strata-vision $out/bin/strata-vision

    # 0.2.0 split the repo into app/Terminal/engine, and serve/server.py imports
    # the Terminal's Python packages at module scope (`from strata_control import
    # engine_component, hipblaslt_tuning, vision_reader, draft_layer, user_args`,
    # and strata_control reaches strata_cli) - so they install WITH the engine or
    # `python -m serve.server` dies with ModuleNotFoundError. All stdlib-only on
    # that path (textual/requests/tqdm are monitor/Terminal-only and stay out);
    # strata_tokenizer is tools/strata_tokenizer.py, reachable via server.py's own
    # `sys.path.insert(0, ROOT/"tools")`. 0.2.16 moved all five under terminal/.
    # Verified against 0.2.23: `import serve.server` succeeds against exactly
    # these five dirs + serverPython.
    # NB: the Python layer is copied from the PRISTINE ${finalAttrs.src}, NOT the
    # build dir - the lesson recorded in ./strata-inkling-package.nix (installing
    # the build-tree copy on a PATCHED package ships unpatched serve; here the
    # build tree's serve is not patched, but keep the src path for parity).
    cp -r ${finalAttrs.src}/terminal/serve ${finalAttrs.src}/terminal/tools \
          ${finalAttrs.src}/terminal/data ${finalAttrs.src}/terminal/strata_control \
          ${finalAttrs.src}/terminal/strata_cli $out/share/strata/

    # Make the finiteness guard's mid-stream error RETRYABLE for the coding agent.
    # Pi's agent-level auto-retry (retry.enabled, on by default) decides from the
    # error message TEXT alone: it matches transient patterns such as
    # `server.?error`, and "verify: non-finite logits" matches none of them, so a
    # guard fire ended the session (session 01a1099d-927e-76ba-87c0-9abc71fa1df9,
    # 2026-10-05 12:47) instead of reloading the engine and repeating the turn.
    # 0.2.17+ funnels EVERY post-stream failure (EngineDied, the ValueError ERR,
    # the stream-crash path) through one _chat_failed() call site, so one anchor
    # covers them all - the 0.2.15-era `err = {...}` anchors are gone upstream.
    # Prefixing the message makes Pi classify the failure retryable: the retried
    # request blocks in StrataEngine.restart() until the engine says READY
    # (~30-60 s), then the turn runs again by itself. VERIFIED UNIQUE on the real
    # v0.2.23 server.py (:8538, not already prefixed); the identical substitute is
    # what ./strata-inkling-package.nix / ./strata-q36-package.nix apply to this
    # same installed file. substituteInPlace uses only sed, safe on the store copy.
    substituteInPlace $out/share/strata/serve/server.py \
      --replace-fail '            error = {"type": kind, **({"code": code} if code else {}), "message": message}' \
                     '            error = {"type": kind, **({"code": code} if code else {}), "message": message if str(message).startswith("server error") else "server error: " + str(message)}'

    makeWrapper ${serverPython}/bin/python3 $out/bin/strata-server \
      --add-flags "-m serve.server" \
      --set PYTHONPATH "$out/share/strata"
    runHook postInstall
  '';

  meta = {
    description = "Strata 0.2.23 qwen engine (Qwen3.8-Flash-Next across GPU VRAM, RAM and CPU, HIP/gfx1201) + serve layer + strata-vision";
    homepage = "https://github.com/Niko1221/Strata";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "strata-server";
  };
})
