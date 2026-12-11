# qwen4-vk — the max-speed Qwen4-35B-A3B engine for THIS exact card.
#
# harsha-gouru/qwen4-vk (MIT) is a from-scratch C++17 + Vulkan 1.3 engine
# (45 GLSL compute shaders, RDNA4 Wave64 subgroups + VK_KHR_cooperative_matrix
# WMMA) measured on an R9700 gfx1201: NVFP4-packed routed MoE + per-row FP8
# dense, the 20B Engram CPU-mmapped (0 GiB VRAM), RadixArk DFlash2 K=4
# (the binary's `--spec-k` default) — at the `5300c0d` pin upstream measures
# **130.1 tok/s B=1 / 173.9 tok/s with DFlash2 at 26.52 GiB VRAM / 262K
# lossless FP16 KV**, ~1.7× our Strata #7774 lane. Zero ROCm, zero GGUF: it
# packs the official Qwen/Qwen4-35B-A3B-FP8 safetensors directly.
#
# Built at the pinned main commit (the repo is days old and moving; the
# benchmark numbers in ./qwen4-vk.nix are from this tree). `nix build
# .#qwen4-vk` — no HIP, no rocm10-runtime, just g++ + glslc + vulkan-loader.
# The weights are NOT in the derivation: scripts/fetch-qwen4-vk.sh +
# scripts/pack-qwen4-vk.sh build the runtime pack on /models-nvme.
#
# One upstream wart is patched here: repack_dense_fp8.py and pack_mtp.py
# hardcode the author's /home/sri/... model root; the patch makes it read
# $QWEN4_VK_MODELS (defaults unchanged), which is how ./qwen4-vk.nix and the
# pack script point them at /models-nvme.
{
  lib,
  stdenv,
  fetchFromGitHub,
  shaderc, # glslc
  vulkan-headers,
  vulkan-loader,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "qwen4-vk";
  version = "0-unstable-2026-12-05";

  src = fetchFromGitHub {
    owner = "harsha-gouru";
    repo = "qwen4-vk";
    rev = "5300c0d82d9fc2fe8c7b43933045b1d51aba5a90";
    hash = "sha256-UhnYwMbbuji1u8qLSzwMj0Ux4LlHJlfkrNj0PzEIn/c=";
  };

  nativeBuildInputs = [
    shaderc # Makefile: GLSLC := glslc
    stdenv.cc
  ];
  buildInputs = [
    vulkan-headers # <vulkan/vulkan.h>
    vulkan-loader # -lvulkan
  ];

  postPatch = ''
    substituteInPlace repack_dense_fp8.py \
      --replace-fail 'import json, time' 'import json, os, time' \
      --replace-fail 'Path("/home/sri/Projects/qwen4-vk/models/qwen4-nvfp4-bf16")' \
        'Path(os.environ.get("QWEN4_VK_MODELS", os.path.expanduser("~/Projects/qwen4-vk/models")) + "/qwen4-nvfp4-bf16")'
    substituteInPlace pack_mtp.py \
      --replace-fail 'import json, time' 'import json, os, time' \
      --replace-fail 'Path("/home/sri/Projects/qwen4-vk/models/Qwen4-35B-A3B-FP8")' \
        'Path(os.environ.get("QWEN4_VK_MODELS", os.path.expanduser("~/Projects/qwen4-vk/models")) + "/Qwen4-35B-A3B-FP8")' \
      --replace-fail 'Path("/home/sri/Projects/qwen4-vk/models/qwen4-nvfp4-bf16")' \
        'Path(os.environ.get("QWEN4_VK_MODELS", os.path.expanduser("~/Projects/qwen4-vk/models")) + "/qwen4-nvfp4-bf16")'
  '';

  # The Makefile's qwen4_vk target depends on vk_abi.h but doesn't declare it;
  # a single `make all` builds all 45 SPIR-V shaders + the binary anyway.
  makeFlags = [ "CXX=${stdenv.cc.targetPrefix}c++" ];

  installPhase = ''
    runHook preInstall

    # server.py resolves its engine binary as ROOT/qwen4_vk (ROOT = the
    # script's own directory), so the binary, the compiled shaders and the
    # python scripts must share one directory — that is $out/share/qwen4-vk.
    install -Dm755 qwen4_vk $out/share/qwen4-vk/qwen4_vk
    install -Dm644 -t $out/share/qwen4-vk/shaders shaders/*.spv
    install -Dm644 -t $out/share/qwen4-vk *.py

    mkdir -p $out/bin
    ln -s ../share/qwen4-vk/qwen4_vk $out/bin/qwen4_vk

    runHook postInstall
  '';

  meta = {
    description = "Pure-Vulkan Qwen4-35B-A3B engine (NVFP4 MoE + FP8 dense + DFlash2), measured 130 tok/s B=1 / 174 tok/s with DFlash2 on an R9700";
    homepage = "https://github.com/harsha-gouru/qwen4-vk";
    license = lib.licenses.mit;
    mainProgram = "qwen4_vk";
  };
})
