# The ROCm 10.2 (TheRock) *toolchain* the TensorFold engine builds with, as a
# store path.
#
# Why a toolchain outside nixpkgs at all
# -------------------------------------
# The engine's reference build (jayleaton's recipe, run inside
# rocm/dev-ubuntu-24.04:10.2.0-full) compiles the HIP kernels with the image's
# own clang (HIP 7.17.26434, lib/llvm/bin/clang++). The previous revision of
# ./qwen4-tensorfold-package.nix built the same tree against nixpkgs' ROCm
# 7.2.3 clr instead, and that binary never reached READY on any runtime: the
# reference-built engine goes READY in 30 s on both the 7.17 and the 7.15
# runtime, the nix-built one hangs forever (.agent-logs/qwen4-tensorfold.md,
# runs 8/8b). The build-tool delta is the difference, so this package carries
# the reference toolchain itself. The deployed unit keeps using the 7.15
# runtime from ./rocm10-runtime.nix - nothing here dlopens at run time.
#
# What it is
# ----------
# The one ROCm layer blob of the pinned image that carries /opt/rocm/core-10.2
# (9.3 GB gzip), filtered down to the compiler: bin/, include/, share/,
# lib/llvm and lib/rocm_sysdeps. The layer's own relative symlinks
# amdgcn -> lib/llvm/amdgcn and llvm -> lib/llvm come along. Same two-stage
# split as ./rocm10-runtime.nix: the blob is a fixed-output derivation stored
# verbatim, the filter is an ordinary derivation.
#
# NixOS repair
# ------------
# The layer's ELFs name the distro loader (/lib64/ld-linux-x86-64.so.2) and
# have no rpath that resolves here, so every ELF executable under bin/ and
# lib/llvm/bin/ gets the store glibc interpreter and the four-dir rpath the
# hipcc -> clang++ -> libLLVM chain needs: the glibc runtime, the stdenv gcc's
# lib output (libstdc++/libgcc_s, which libLLVM.so NEEDs), lib/llvm/lib and
# lib/rocm_sysdeps/lib. Shared objects keep their $ORIGIN rpaths - they are
# self-locating, and the .so stubs under bin/ are rccl test fixtures nothing
# in the build touches.
#
# Updating: change `imageDigest` + `layerDigest`/`layerSize` to the new image's
# values
#   skopeo inspect --raw docker://docker.io/rocm/dev-ubuntu-24.04@<digest> \
#     | jq '.layers[] | {size, digest}'
# and re-derive the LAYER digest, not the tag - `10.2.0-full` is mutable, the
# digests are not.
{
  stdenv,
  stdenvNoCC,
  runCommand,
  curl,
  cacert,
  gnused,
  gnutar,
  gzip,
  patchelf,
  glibc,
}:
let
  version = "10.2.0";
  image = "rocm/dev-ubuntu-24.04";
  # The tag this digest was also published as (documentation only - the build
  # resolves the digest and never the tag).
  tag = "10.2.0-full";
  imageDigest = "sha256:21801c0ba1bc4aba31f81ab11fe576c43daa7f2c7f42bac7baaa4d2f75273f86";
  # The ROCm install layer of that image. The other layers are the ubuntu base
  # plus an apt layer, none of which we need - nothing here dlopens the distro.
  layerDigest = "sha256:d4fe43b514152adedb1e300bb23fba2024b70c140944a9311cbb3257fe6e75ae";
  layerSize = 9281866325;
  # Where the toolchain lives inside the layer's rootfs tar: the same
  # opt/rocm/core-<v> layout as ./rocm10-runtime.nix's layer, with the same
  # relative symlinks amdgcn and llvm at its top.
  inside = "opt/rocm/core-10.2";

  rocm10ToolchainLayer = stdenvNoCC.mkDerivation {
    pname = "rocm10-toolchain-layer";
    inherit version;

    # Fixed output => this derivation is allowed network access; everything
    # downstream of it is not.
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = "sha256-1P5DtRQVKt7bHjALsj+6ICS3DBQJRKkxHLsyV/5uda4=";

    # 9 GB with no mirror: never try to substitute it, build it once, locally.
    preferLocalBuild = true;
    allowSubstitutes = false;

    dontUnpack = true;
    dontConfigure = true;
    dontFixup = true;

    nativeBuildInputs = [
      curl
      gnused
    ];

    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR"
      export SSL_CERT_FILE="${cacert}/etc/ssl/certs/ca-bundle.crt"

      # Docker Hub's blob endpoint wants an anonymous bearer token scoped to
      # the repository. It expires after ~5 min, which is fine: the registry
      # checks it once, then hands the blob to its CDN for the rest of the
      # transfer.
      tok=$(${curl}/bin/curl -fsSL --retry 8 --retry-delay 5 --retry-all-errors \
              "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${image}:pull" \
            | ${gnused}/bin/sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
      if [ -z "$tok" ]; then
        echo "rocm10-toolchain-layer: no registry token from auth.docker.io" >&2
        exit 1
      fi

      ${curl}/bin/curl -fSL --retry 8 --retry-delay 10 --retry-all-errors \
           --retry-max-time 7200 \
           -H "Authorization: Bearer $tok" \
           "https://registry-1.docker.io/v2/${image}/blobs/${layerDigest}" \
           -o "$out"

      # A truncated transfer fails the output hash anyway; checking against the
      # size the manifest publishes names the failure instead.
      size=$(stat -c%s "$out")
      if [ "$size" != "${toString layerSize}" ]; then
        echo "rocm10-toolchain-layer: got $size bytes, manifest says ${toString layerSize}" >&2
        exit 1
      fi
      runHook postBuild
    '';

    passthru = {
      inherit
        image
        tag
        imageDigest
        layerDigest
        layerSize
        inside
        ;
    };
  };
in
runCommand "rocm10-toolchain-${version}"
  {
    inherit version;

    # `nix eval .#...passthru.layer` -> the 9 GB blob this was extracted from,
    # for re-running the filter without hunting for the digest.
    passthru = {
      layer = rocm10ToolchainLayer;
      inherit
        image
        tag
        imageDigest
        layerDigest
        inside
        ;
    };

    nativeBuildInputs = [
      gnutar
      gzip
      patchelf
    ];

    # Unlike ./rocm10-runtime.nix this keeps the archive's own permissions:
    # bin/hipcc and the llvm tools must stay executable, and the blob is
    # hash-pinned, so its modes are as deterministic as the umask route.
  }
  ''
    mkdir -p "$out"
    # --strip-components=3: opt/rocm/core-10.2/<x> -> <x>. The globs match the
    # five real directories; amdgcn and llvm are the layer's own relative
    # symlinks and match bare.
    tar -xzf ${rocm10ToolchainLayer} \
        --no-same-owner \
        --wildcards --strip-components=3 \
        -C "$out" \
        '${inside}/bin/*' \
        '${inside}/include/*' \
        '${inside}/share/*' \
        '${inside}/lib/llvm/*' \
        '${inside}/lib/rocm_sysdeps/*' \
        '${inside}/amdgcn' \
        '${inside}/llvm'

    # Fail HERE if the layer layout ever moves, not at the first kernel compile.
    [ -x "$out/bin/hipcc" ] || { echo "rocm10-toolchain: missing bin/hipcc" >&2; exit 1; }
    [ -f "$out/include/hip/hip_runtime.h" ] || { echo "rocm10-toolchain: missing hip headers" >&2; exit 1; }
    [ -f "$out/lib/llvm/amdgcn/bitcode/hip.bc" ] || { echo "rocm10-toolchain: missing amdgcn bitcode" >&2; exit 1; }
    [ -e "$out/amdgcn/bitcode/hip.bc" ] || { echo "rocm10-toolchain: amdgcn symlink does not resolve" >&2; exit 1; }
    [ -d "$out/lib/rocm_sysdeps/lib" ] || { echo "rocm10-toolchain: missing rocm_sysdeps" >&2; exit 1; }

    # The NixOS repair: store glibc interpreter plus the four-dir rpath. Only
    # ELF executables - the shared objects locate themselves through $ORIGIN
    # and must keep that. patchelf fails cleanly on the scripts and the rccl
    # test-fixture .so files among them; those are skipped or left alone.
    interp="${glibc}/lib/ld-linux-x86-64.so.2"
    rpath="${glibc}/lib:${stdenv.cc.cc.lib}/lib:$out/lib/llvm/lib:$out/lib/rocm_sysdeps/lib"
    while IFS= read -r f; do
      case "$f" in
        *.so*) continue ;;
      esac
      patchelf --set-interpreter "$interp" --set-rpath "$rpath" "$f" 2>/dev/null || true
    done < <(find "$out/bin" "$out/lib/llvm/bin" -type f)

    # The repaired hipcc must actually run - this is the whole point of the
    # repair, and it proves the interpreter and rpath resolve end to end.
    "$out/bin/hipcc" --version >/dev/null || {
      echo "rocm10-toolchain: hipcc does not run after repair" >&2
      exit 1
    }
  ''
