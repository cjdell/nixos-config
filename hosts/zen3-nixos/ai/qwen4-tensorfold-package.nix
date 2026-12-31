# Qwen4-35B-A3B on one R9700 through TensorFold's HIP server.
#
# The recipe kit pins TensorFold c05d9ff3b8 plus r9700/patches/hip 0001-0024;
# applying them must reproduce tree a04755176f35. Zig is pinned to 0.17.0 (the
# recipe's requirement, not nixpkgs' 0.17.1). The checkpoint and drafter are not
# in the Nix store: scripts/fetch-qwen4-tensorfold.sh fetches the Apache-2.0
# EXL3 checkpoint, and the existing qwen4-vk drafter is reused.
#
# Build with the same ROCm 10.2 toolchain as the reference container build. The
# previous nixpkgs-clr build compiled but never reached READY; the reference
# toolchain did on both the 7.17 and deployed 7.15 runtimes (runs 8/8b).
{
  pkgs,
  lib,
  stdenv,
  runCommand,
  fetchurl,
  fetchFromGitHub,
  fetchgit,
  git,
  jq,
  patchelf,
  glibc,
  writeShellScriptBin,
}:
let
  recipe = fetchFromGitHub {
    owner = "jayleaton";
    repo = "qwen4-35b-a3b-tensorfold";
    rev = "d2c71fae2e68de2ee9a44d9386eb91c0bdf308f1";
    hash = "sha256-PiIvHRyK6YPoF7STUcTrCgdnFXTnPYli6/S390yGJ0k=";
  };
  # The grammar build requires a real git checkout (git describe --tags
  # --exact-match) and xgrammar's submodule contents, not a GitHub archive.
  xgrammar = fetchgit {
    url = "https://github.com/mlc-ai/xgrammar.git";
    rev = "97787376faee5ed8466cfad57c99855e4ce2f6aa";
    deepClone = true;
    fetchTags = true;
    fetchSubmodules = true;
    hash = "sha256-Rmdht2kY/2Q+NvjAzXVP/Ia9eqSZH8S87n2jrGaQgME=";
  };
  toolchain = pkgs.callPackage ./rocm10-toolchain.nix { };
  # clang's --sysroot expects usr/include. Only glibc's headers are needed for
  # the host side of the HIP compile; --gcc-toolchain supplies libstdc++.
  sysroot = runCommand "tensorfold-hip-sysroot" { } ''
    mkdir -p $out/usr
    ln -s ${glibc.dev}/include $out/usr/include
  '';
  # zig passes --rocm-path and --rocm-device-lib-path derived from hipcc's
  # location. Strip those overrides: hipcc then uses its own toolchain root,
  # while this script supplies the two flags hipcc needs on NixOS. Explicit
  # -Dhip-include/-Dhip-device-lib below cover zig's host-side header use.
  # No LD_LIBRARY_PATH is required: the toolchain package patches ELF
  # interpreters and rpaths.
  hipcc = writeShellScriptBin "hipcc" ''
    args=()
    for arg in "$@"; do
      case "$arg" in
        --rocm-path=*|--rocm-device-lib-path=*) ;;
        *) args+=("$arg") ;;
      esac
    done
    exec ${toolchain}/bin/hipcc --gcc-toolchain=${stdenv.cc.cc} --sysroot=${sysroot} "''${args[@]}"
  '';
  zig017 = runCommand "zig-0.17.0" { } ''
    mkdir -p $out/bin
    tar -xJf ${
      fetchurl {
        url = "https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz";
        hash = "sha256-HL6d+fJ+a3jRTMvKQ7ZwOkBO957xxGPekB1/CI1OICY=";
      }
    } -C $out
    ln -s ../zig-x86_64-linux-0.17.0/zig $out/bin/zig
  '';
in
stdenv.mkDerivation {
  pname = "qwen4-tensorfold";
  version = "2026-12-31";

  src = fetchFromGitHub {
    owner = "ashhart";
    repo = "TensorFold";
    rev = "c05d9ff3b879b94d2c7c0d35967b5b1536eeb7e0";
    hash = "sha256-cJXZhWMzpxxUDnlph4njpHw2AQtvsoi74N1/b/gC1wc=";
  };

  nativeBuildInputs = [
    git
    jq
    patchelf
    stdenv.cc
  ];

  buildPhase = ''
    runHook preBuild

    # The recipe applies patches with git am. Reproduce that exactly, including
    # the final tree check, rather than letting patch(1) silently drift.
    git init -q
    git config user.email recipe@localhost
    git config user.name recipe
    # -f matters: the source archive contains tracked files matched by
    # .gitignore, and a plain `git add .` silently omits them, changing the
    # base tree and making the final hash check fail.
    git add -f .
    git commit -qm base
    for p in ${recipe}/r9700/patches/hip/*.patch; do
      git am -q --committer-date-is-author-date "$p"
    done
    test "$(git rev-parse 'HEAD^{tree}')" = "a04755176f35371bf22c25f0299e3623fc6d7665"

    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
    export HOME="$TMPDIR"
    export GIT_CONFIG_GLOBAL="$TMPDIR/gitconfig"
    # fetchgit's checkout is root-owned in the store. Zig runs `git describe`
    # itself, so give it a writable, builder-owned copy rather than relying on
    # Git's safe.directory exception inside the sandbox.
    cp -a ${xgrammar} "$TMPDIR/xgrammar"
    chmod -R u+w "$TMPDIR/xgrammar"
    # Zig otherwise selects musl in the Nix sandbox; the resulting native
    # executable cannot run because /lib/ld-musl-x86_64.so.1 is absent. Build
    # both host artifacts explicitly against the system GNU target.
    ${zig017}/bin/zig build \
      -Dtarget=x86_64-linux-gnu \
      -Dgpu=gfx1201 \
      -Dhipcc=${hipcc}/bin/hipcc \
      -Dhip-include=${toolchain}/include \
      -Dhip-device-lib=${toolchain}/lib/llvm/amdgcn/bitcode \
      -j$NIX_BUILD_CORES
    ${zig017}/bin/zig build grammar -Dtarget=x86_64-linux-gnu -Dxgrammar="$TMPDIR/xgrammar" -j$NIX_BUILD_CORES

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 zig-out/native-hip/bin/tensorfold-native $out/bin/tensorfold-native
    install -Dm644 zig-out/native/lib/libtfgrammar.so $out/lib/libtfgrammar.so
    # The GNU-target binary still names the host's /lib64 loader, which is not
    # present in a Nix build sandbox. Use the store's glibc loader so the
    # install-time capability gate (and the deployed unit) can execute it.
    patchelf --set-interpreter ${glibc}/lib/ld-linux-x86-64.so.2 \
      --set-rpath ${glibc}/lib $out/bin/tensorfold-native
    patchelf --set-rpath ${glibc}/lib $out/lib/libtfgrammar.so
    runHook postInstall
  '';

  postInstall = ''
    $out/bin/tensorfold-native capabilities --json | jq -e '.families.qwen4_exp // [] | index("exl3")' >/dev/null
  '';

  meta = {
    description = "TensorFold HIP server for Qwen4-35B-A3B on one R9700 (24 R9700 patches, Zig 0.17.0)";
    homepage = "https://github.com/jayleaton/qwen4-35b-a3b-tensorfold";
    license = lib.licenses.asl2;
    platforms = [ "x86_64-linux" ];
    mainProgram = "tensorfold-native";
  };
}
