# Project Maya's DeepSeek-V4.1-Flash engine (`maya-ds4` v1.2.17, HIP/gfx1201).
#
# WHY THIS REPLACES ./strata-dsv41-package.nix.  The retired `strata-dsv41`
# 0.1.59 binary IS `maya-ds4` — Strata's own attribution in
# engine/src/inkling2/ink_gguf_loader.h says "Based on Project Maya" and the
# binary self-identifies as `maya-ds4`.  Building v1.2.17 from the upstream
# source gives us:
#
#   - DeepSeek-V4.1-Flash-1214 support (the Dec-14 checkpoint, same arch key)
#   - +5% faster default decode vs 0.1.59 (v1.2.12 CPU-lane + BF16 paths)
#   - Active AMD/HIP maintenance (gfx1201 explicitly targeted)
#   - --ssd-cache improvements, DSpark drafter enhancements
#   - No dependency on the retired v0.2.13 release assets (orphaned)
#
# BUILD: CMake + HIP, same ROCm dependencies as ./strata-package.nix. The
# `MAYA_PREFILL_MMQ=ON` is REQUIRED for any HIP build (the CMakeLists enforces
# it: "A HIP build needs -DMAYA_PREFILL_MMQ=ON: the GLM prompt path multiplies
# its experts with MMQ").  Target: `maya-ds4` only (not `maya`, `maya-hy4`,
# `maya-ik2`, `maya-qwen4moe`).
#
# SERVE: the existing 0.2.13 `strata-server-dsv41` Python serve from the retired
# Strata control tarball speaks the same `GEN`/`T` pipe protocol (the interface
# is stable across maya-ds4 versions — it is the binary that evolved, not the
# protocol).  ./deepseek.nix spawns `strata-server-dsv41 --engine strata` which
# runs `<exe> --serve` and pipes token ids.  We point `exe` at this binary.
#
# The serve layer itself lives in the separate `strata-dsv41` package (which
# only fetches the 95 MB control tarball — no compilation needed for Python).
# So this package builds ONLY the engine binary, and the deepseek.nix run config
# uses maya-ds4 as the exe and strata-server-dsv41 as the serve wrapper.
{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  pkg-config,
  makeWrapper,
  rocmPackages,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "maya-ds4";
  version = "1.2.26";

  src = fetchFromGitHub {
    owner = "mw00";
    repo = "project-maya";
    rev = "refs/tags/v1.2.26";
    hash = "sha256-IWBqrVvVMyLruFqeMry9Z4nZ2QHqWuHsi1lXbo+V8cQ=";
  };

  # The CMakeLists FetchContent_Declare pulls ggml-org/llama.cpp@3cf03257f for
  # its ggml/ subdirectory (the tensor/dequant library the engine links). In the
  # Nix sandbox there is no git and no network, so pass MAYA_GGML_DIR to point
  # CMake at a pre-fetched copy: `if(MAYA_GGML_DIR)
  #   add_subdirectory(${MAYA_GGML_DIR}/ggml ...)` skips the FetchContent branch.
  strataLlamaCpp = fetchFromGitHub {
    owner = "ggml-org";
    repo = "llama.cpp";
    rev = "3cf03257f219afbe7334045ff7c6a06ac68c627d";
    hash = "sha256-SRGoXa+4ACBCB3eaG9XFYhMN1i0FyPEy9Rrer+dFGYI=";
  };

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
    rocmPackages.rocwmma
  ];

  cmakeFlags = [
    "-DMAYA_ENABLE_CUDA=OFF"
    "-DMAYA_ENABLE_HIP=ON"
    "-DMAYA_PREFILL_MMQ=ON"
    "-DMAYA_BUILD_TESTS=OFF"
    "-DMAYA_GGML_DIR=${finalAttrs.strataLlamaCpp}"
    "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
    "-DCMAKE_HIP_ARCHITECTURES=gfx1201"
    # hipcc does not pick up CPLUS_INCLUDE_PATH from stdenv's buildInputs, so
    # pass the rocwmma header location explicitly (glm_batch.cu #includes it).
    "-DCMAKE_HIP_FLAGS=-I${rocmPackages.rocwmma}/include"
    "-DCMAKE_PREFIX_PATH=${
      lib.makeSearchPath "lib/cmake" [
        rocmPackages.clr
        rocmPackages.hipblas
        rocmPackages.rocblas
        rocmPackages.hipblaslt
        rocmPackages.rocwmma
      ]
    }"
  ];

  # Build ONLY the maya-ds4 target (not maya, maya-hy4, maya-ik2, maya-qwen4moe).
  buildPhase = ''
    runHook preBuild
    cmake --build . --target maya-ds4 --parallel $NIX_BUILD_CORES
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    cp maya-ds4 $out/bin/maya-ds4
    chmod +x $out/bin/maya-ds4
    runHook postInstall
  '';

  # Smoke: --version prints without opening a GPU (same pattern as
  # strata-dsv41's postInstall check).  If the binary is linked wrong, this
  # fails at build time, not at swap time.
  postInstall = ''
    $out/bin/maya-ds4 --version | grep -qi 'maya-ds4'
  '';

  meta = {
    description = "Project Maya maya-ds4 v1.2.17 (DeepSeek-V4.1-Flash, HIP/gfx1201) — the active upstream of the retired strata-dsv41";
    homepage = "https://github.com/mw00/project-maya";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "maya-ds4";
  };
})
