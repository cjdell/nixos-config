# Strata's DeepSeek-V4.1-Flash engine (`strata-dsv41` 0.1.59, HIP/gfx1201) plus
# the SERVE layer that speaks its protocol — the lane of ./deepseek.nix.
#
# WHY A PREBUILT TARBALL AND NOT A SOURCE BUILD.  This engine has never existed
# in the git tree: `grep -r 'dsv41\|deepseek41'` over the pinned 0.2.23 source
# (the tree ./strata-package.nix builds) hits only `docs/data/release.json` and
# the Terminal's retirement stubs — there is no CMake target, no engine source.
# It ships ONLY as the signed feed's `dsv41` component, and upstream retired
# the whole family in 0.2.14:
#
#   strata_control/retired.py:  "Strata ran DeepSeek-V4.1-Flash up to 0.2.13 on
#   an engine of its own (strata-dsv41). This version does not: a DeepSeek
#   config is refused before anything starts and before any file of it is
#   written."
#
# What was withdrawn is the launcher's support, not the binary: v0.2.13 still
# carries `strata-dsv41-0.1.59-linux-x86_64-hip-rx9070.tar.gz`, whose BUILD.json
# says `"archs": ["gfx1200","gfx1201"]` — our R9700 is gfx1201. So this lane
# pins two v0.2.13 release assets by the sha256 the release's own SHA256SUMS.txt
# publishes (upstream-attested, not computed here), and drives the engine with
# systemd instead of the Terminal, which now refuses this model by name, by
# `general.architecture == deepseek41`, and by folder shape (#6048: not even a
# rollback to 0.2.13 restores it, because the refusal is in the control layer).
#
# WHY THE 0.2.13 CONTROL TARBALL IS HERE TOO (it is 100 MB of Python).  The
# engine is not a server: `strings` over it holds ZERO http literals, and the
# HTTP side is Strata's Python serve layer (`serve/server.py`, wrapped as
# `strata-server` in ./strata-package.nix), which spawns `<exe> --serve` and
# pipes `GEN <max_new> <ids>` / `T <id>` lines. Serve and engine speak a
# version-pinned protocol — the pairing rule already recorded in strata.nix's
# `execFor` ("0.2.21 serve speaks 0.2.21 engine's protocol") — so a 0.1.59
# engine needs the 0.1.59 serve, which is what `strata-control-0.1.59` carries.
# Verified here, not assumed: `import serve.server` succeeds against exactly
# serve/tools/data/strata_control/strata_cli + serverPython below (postInstall
# re-runs both checks, and they are the reason those five directories are the
# ones copied).
#
# WHY NO ./rocm10-runtime.nix (unlike ./strata.nix).  `"portable": true` in the
# tarball's BUILD.json: it carries its own ROCm 7 — libamdhip64, rocblas,
# hipblaslt, hsa, hiprtc, plus Tensile `Kernels.so-000-gfx1201.hsaco` — beside
# the binary, which is why the install keeps the tarball's layout intact rather
# than splitting bin/ from lib/. Its SYSTEM-LIBS.txt names the only two things
# it expects from outside the tarball: libstdc++.so.6 and libatomic.so.1, both
# from stdenv.cc.cc.lib, prepended (never replaced: serve hands the child an
# LD_LIBRARY_PATH of its own via child_env()).
#
# PROVENANCE, since this is a third-party engine: the binary self-identifies as
# `maya-ds4`, the DeepSeek engine of Project Maya (github.com/mw00/project-maya,
# MIT), from which Strata ported it — Strata itself keeps that attribution in
# engine/src/inkling2/ink_gguf_loader.h ("Based on Project Maya") even after
# dropping the DeepSeek product line. The pack format this engine reads is
# therefore documented upstream, and ./deepseek.nix builds it with Maya's own
# `tools/ds4/pack_gguf.py` (scripts/pack-deepseek-v41.sh).
#
# ⚠️ ORPHANED DEPENDENCY: nothing obliges the feed to keep serving a retired
# asset. Keep a copy of both tarballs off-box (see docs/deepseek-v41.md) so the
# lane still builds if the release asset disappears.
#
# Build on its own: nix build .#strata-dsv41
{
  lib,
  stdenv,
  fetchurl,
  glibc,
  makeWrapper,
  python3,
}:
let
  # libstdc++.so.6 + libatomic.so.1: the two names the bundle's SYSTEM-LIBS.txt
  # asks the host for (see the wrapper comment in installPhase).
  gccLib = lib.getLib stdenv.cc.cc;

  # The same interpreter ./strata-package.nix proves sufficient for serve:
  # jinja2 (frontend), regex, pillow + psutil + numpy, everything else on the
  # serve path is stdlib. textual/rich are Terminal-only and stay out.
  serverPython = python3.withPackages (
    ps: with ps; [
      jinja2
      regex
      pillow
      psutil
      numpy
    ]
  );

  engine = fetchurl {
    name = "strata-dsv41-0.1.59-linux-x86_64-hip-rx9070.tar.gz";
    url = "https://github.com/Niko1221/Strata/releases/download/v0.2.13/strata-dsv41-0.1.59-linux-x86_64-hip-rx9070.tar.gz";
    hash = "sha256-/Me5T4J0iHtTKkDhCBe1it9i738snDK7S2MX4iSqWNA=";
    # fetchurl hands back the .tar.gz itself (the old `unpack` argument is gone
    # from fetchurl in this pin), which is what unpackPhase wants.
  };

  control = fetchurl {
    name = "strata-control-0.1.59-linux-x86_64.tar.gz";
    url = "https://github.com/Niko1221/Strata/releases/download/v0.2.13/strata-control-0.1.59-linux-x86_64.tar.gz";
    hash = "sha256-FKn949veWhbNGg00/gSz3KOMRiEUpTT4gToA/Kv8T10=";
  };
in
stdenv.mkDerivation (finalAttrs: {
  pname = "strata-dsv41";
  version = "0.1.59";

  srcs = [
    engine
    control
  ];

  nativeBuildInputs = [ makeWrapper ];

  # Nothing to compile: an unpack-and-wrap of two release archives.
  dontConfigure = true;
  dontBuild = true;

  # Selected by store name (fetchurl's `name`, prefixed by the usual
  # <hash>-), not by position in $srcs: a reordering of the list above must not
  # silently swap the engine and the serve layer.
  unpackPhase = ''
    runHook preUnpack
    mkdir -p engine control
    for s in $srcs; do
      case "$(basename "$s")" in
        *-strata-dsv41-*) tar xzf "$s" -C engine ;;
        *-strata-control-*) tar xzf "$s" -C control ;;
        *) echo "unpackPhase: unexpected source $s" >&2; exit 1 ;;
      esac
    done
    # -f, not -x: the release tarball ships the engine without the execute bit
    # (which is why installPhase chmods it before wrapping it).
    test -f engine/strata-dsv41 || { echo "unpackPhase: engine binary missing" >&2; exit 1; }
    test -d control/serve || { echo "unpackPhase: serve layer missing" >&2; exit 1; }
    runHook postUnpack
  '';

  installPhase = ''
        runHook preInstall

        # 1. THE ENGINE, with the tarball's own layout preserved: it locates its ROCm
        #    by walking beside its own binary (hipblaslt/library, rocblas/library hold
        #    the gfx1200/gfx1201 Tensile kernels), so a bin/-vs-lib/ split would cost
        #    the tuned GEMM kernels and it would silently fall back to plain rocblas.
        mkdir -p $out/bin $out/lib $out/share/strata-dsv41
        cp -a engine $out/lib/strata-dsv41
        chmod -R u+w $out/lib/strata-dsv41
        chmod +x $out/lib/strata-dsv41/strata-dsv41

        # 2. THE SERVE LAYER (0.2.13-era, the one that speaks 0.1.59's engine
        #    protocol), from the control tarball's top level — the five directories
        #    ./strata-package.nix identified as serve's closure, which is what the
        #    postInstall check below re-proves for this layout.
        cp -a control/serve control/tools control/data control/strata_control control/strata_cli $out/share/strata-dsv41/

        # 3. WRAPPERS.
        #
        # Engine: its PT_INTERP is /lib64/ld-linux-x86-64.so.2, a path NixOS does not
        # provide (this host happens to have a /lib64, which is exactly the sort of
        # accident that makes a lane work by luck and break on a fresh install). It
        # is NOT patched: the feed's engine-component.json carries a sha256 for every
        # file the tarball ships, and a patchelf would falsify that manifest against
        # the archive. Instead the wrapper names Nix's OWN loader and hands it the
        # search path, which is proven here — no LD_LIBRARY_PATH, no /lib64:
        #
        #   $ glibc/lib/ld-linux-x86-64.so.2 --library-path <bundle>:<gcc>:<glibc> \
        #       strata-dsv41 --version
        #   strata-dsv41 0.1.59 build 712fec6b4
        #
        # and because it needs nothing from the host, the --version check in
        # postInstall below also runs inside the build sandbox.
        #
        # What comes from outside the bundle is exactly its SYSTEM-LIBS.txt minus the
        # glibc bits the loader itself provides: libstdc++.so.6 and libatomic.so.1,
        # both in gcc's lib output (libgcc_s.so.1 arrives through libstdc++'s own
        # RUNPATH).
        cat > $out/bin/strata-dsv41 <<WRAPPER
    #!/bin/sh
    # Generated by strata-dsv41: start the prebuilt engine through Nix's own dynamic
    # loader. The bundle comes first on the loader path, so its own libamdhip64/
    # rocblas/hipblaslt win over anything else in the environment.
    #
    # Why the deferred arguments below are written the way they are, learned from
    # this build failing twice: the heredoc is unquoted, so the BUILDER expands its
    # body — without the backslash the caller's arguments are replaced by the
    # builder's own phase name, which is how the engine came back with "unknown
    # option installPhase". The store paths are expanded on purpose: baked in.
    # (And no dollar signs in this comment: unquoted heredoc, they would be eaten.)
    exec ${glibc}/lib/ld-linux-x86-64.so.2 --library-path "$out/lib/strata-dsv41:${gccLib}/lib:${glibc}/lib" "$out/lib/strata-dsv41/strata-dsv41" "\$@"
    WRAPPER
        chmod +x $out/bin/strata-dsv41

        # Serve: `python -m serve.server`, same shape as strata-server in
        # ./strata-package.nix (its PYTHONPATH is the five-directory closure above).
        makeWrapper ${serverPython}/bin/python3 $out/bin/strata-server-dsv41 \
          --add-flags "-m serve.server" \
          --set PYTHONPATH "$out/share/strata-dsv41"

        # The vendor's own "did this pack come out sane" test: 16 greedy tokens of
        # a fixed prompt through the engine, and the TEXT is checked ("Paris"), not
        # just the exit code — a pack that loads can still answer in noise, which is
        # exactly what a wrong pack recipe produces. scripts/pack-deepseek-v41.sh
        # prints the command; it does not run it, because a pack that loads is the
        # operator's call to make, not a build-time one.
        makeWrapper ${serverPython}/bin/python3 $out/bin/strata-dsv41-smoke \
          --add-flags "$out/share/strata-dsv41/tools/dsv41/smoke.py" \
          --set PYTHONPATH "$out/share/strata-dsv41"

        runHook postInstall
  '';

  # Both halves of the contract, verified at install time so a pin that silently
  # changes shape (a re-uploaded asset, a layout move) fails the build rather
  # than at 3 a.m. inside a swap. `--version` opens no GPU (it prints before HIP
  # init), and `import serve.server` is the same import the unit does at ExecStart.
  #
  # This lives in postInstall, not checkPhase: stdenv's default phase order runs
  # checkPhase BEFORE installPhase, so an $out path does not exist yet there
  # (observed: "bin/strata-dsv41: No such file or directory" straight from the
  # build log, with phases unpack→patch→check and no install between).
  postInstall = ''
    $out/bin/strata-dsv41 --version | grep -q 'strata-dsv41 ${finalAttrs.version}'
    PYTHONPATH=$out/share/strata-dsv41 ${serverPython}/bin/python3 -c 'import serve.server'
  '';

  meta = {
    description = "Strata strata-dsv41 0.1.59 (DeepSeek-V4.1-Flash-1017, HIP/gfx1201, portable ROCm) + the 0.2.13 serve layer that speaks its protocol";
    homepage = "https://github.com/Niko1221/Strata";
    license = lib.licenses.unfreeRedistributable;
    platforms = [ "x86_64-linux" ];
    mainProgram = "strata-server-dsv41";
  };
})
