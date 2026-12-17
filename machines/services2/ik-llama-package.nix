# ik_llama.cpp (CUDA/sm_86): a second engine for services2's RTX 3060, built only for
# this box and only for the expert-offload path. It is not a replacement for Strata.
#
# ## Why this build, and not upstream's package
#
# `ik_llama.cpp` ships a nix package in `.devops/nix/package.nix`, but its CUDA branch
# takes `cudaCapabilities` from `cudaPackages.flags`, and nixpkgs defaults that to
# every major architecture. On this box that builds seven `cicc` passes instead of one
# and costs build time and RAM for cards the box does not have. This file pins the
# architecture to `86` through the package's own flags set, and adds the two linker
# flags CUDA 13 needs on this toolchain. Both changes are build-side only.
#
# ## The linker flag is not cosmetic
#
# CUDA 13.4 links a static `libcudart` into a binary with 636 translation units.
# Without `-z noseparate-code` the link can exceed the PC32 ±2 GiB range and fail.
# The flag is set for executable and shared links, the two places the overflow appears.
#
# ## The engine is pinned, not floating
#
# The flake input is pinned to a revision because Qwen4 support in this fork is recent
# and a moving branch would change a pack that was measured. The model format and the
# flags are the reason for the pin. Re-verify the revision still has `qwen4exp` in the
# tree:
#   curl -s "https://api.github.com/repos/ikawrakow/ik_llama.cpp/git/trees/<rev>?recursive=1" \
#     | tr ',' '\n' | grep -c qwen4exp
{
  lib,
  pkgs,
  src,
  cudaPackages,
  cudaArch ? "86",
}: let
  # `flags.cudaCapabilities` is what package.nix reads for CMAKE_CUDA_ARCHITECTURES.
  # The rest of the package set stays as nixpkgs built it.
  cappedCudaPackages =
    cudaPackages
    // {
      flags =
        cudaPackages.flags
        // {
          cudaCapabilities = ["8.6"];
        };
    };

  base = pkgs.callPackage "${src}/.devops/nix/package.nix" {
    useCuda = true;
    llamaVersion = "unstable";
    cudaPackages = cappedCudaPackages;
  };
in
  base.overrideAttrs (final: prev: {
    # CUDA 13 static libcudart and the PC32 range (see the header).
    cmakeFlags =
      (prev.cmakeFlags or [])
      ++ [
        "-DCMAKE_EXE_LINKER_FLAGS=-Wl,-z,noseparate-code"
        "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,noseparate-code"
      ];

    passthru =
      (prev.passthru or {})
      // {
        inherit cudaArch;
      };

    meta =
      (prev.meta or {})
      // {
        description = "ik_llama.cpp: llama.cpp fork with SOTA quants and CPU/GPU expert offload (CUDA/${cudaArch})";
        platforms = ["x86_64-linux"];
      };
  })
