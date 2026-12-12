{
  lib,
  rustPlatform,
  dioxus-cli,
  wasm-bindgen-cli_0_2_127,
  binaryen,
  lld,
  pkg-config,
  makeWrapper,
  udev,
}:

# The Dioxus fullstack build (server exe + wasm client + assets): `dx build --release --platform server` produces
# the server binary AND the wasm client bundle + hashed assets in one `public/`
# dir, so there is no separate npm artifact any more — the same crate is the
# dashboard, and $out/public ships beside $out/bin (dioxus-server resolves
# `current_exe().parent()/public` when DIOXUS_PUBLIC_PATH is unset; the
# wrapper still sets MR_WEB_DIR for web.rs's hashed-asset ServeDir, which now
# points at the very same directory).
#
# Version pairing is load-bearing twice over: nixpkgs' dioxus-cli is built
# `--features no-downloads` and wraps its own wasm-bindgen-cli (0.2.118), but
# dx 0.7.10 with `prefer_no_downloads` resolves `which::which("wasm-bindgen")`
# from PATH, and the CLI MUST match the lock's pinned `wasm-bindgen` crate
# (=0.2.127) byte-for-byte or the glue generation panics — hence
# wasm-bindgen-cli_0_2_127 ahead of the wrapped one in nativeBuildInputs.
rustPlatform.buildRustPackage {
  pname = "meter-relay";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = ../.;
    # Only what cargo reads; the old Solid web/ dir is spec, not input.
    filter =
      path: _type:
      let
        base = baseNameOf (toString path);
      in
      base != "web" && base != "node_modules" && base != "dist" && base != "target";
  };

  cargoHash = "sha256-wJQN6GWNbVfdjafVjn6FjUF9wgxE2bPl42E6zKBVz4Y=";

  nativeBuildInputs = [
    dioxus-cli
    # Before dioxus-cli's wrapped wasm-bindgen (0.2.118) in PATH order:
    wasm-bindgen-cli_0_2_127
    binaryen
    # The wasm32 pass rustc invokes `lld` (the server pass never needed it —
    # proven live: "linker `lld` not found" killed only the wasm32 pass).
    lld
    pkg-config
    makeWrapper
  ];

  buildInputs = [ udev ];

  # dx drives cargo itself (server + wasm32-unknown-unknown passes), so the
  # default cargo buildPhase is replaced wholesale; the native test suite
  # stays the dev-time gate (cargo test --features server, 184 tests).
  # `--fullstack` (no --platform!) is load-bearing: into_targets() branches
  # on `client_args.platform == Server` to build ONLY the server, while
  # --fullstack with the auto-detected web client spins out both the wasm
  # client and the host server, staging the client's public/ beside the exe.
  buildPhase = ''
    runHook preBuild
    export HOME=$TMPDIR
    dx build --release --fullstack
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    # dx 0.7.10 stages the fullstack output at
    # target/dx/<name>/<profile>/web/ as `server` (the host exe, named
    # literally — NOT server/<bin>; proven live: ls shows a 14 MB 755 file)
    # beside `public/` (the wasm client + hashed assets). A `find -name
    # meter-relay` therefore never matched and `test -n` aborted the phase
    # with zero log lines — the explicit paths plus the loud failure guard
    # are the fix.
    dist=target/dx/meter-relay/release/web
    if [ ! -f "$dist/server" ] || [ ! -d "$dist/public" ]; then
      echo "install: missing dx output under $dist" >&2
      ls -la "$dist" >&2
      exit 1
    fi

    install -Dm755 "$dist/server" "$out/bin/meter-relay"
    cp -r "$dist/public" "$out/public"

    # MR_WEB_DIR keeps its old meaning for web.rs::router(): the directory
    # behind the /assets/{*file} immutable-cache ServeDir — now the very
    # public/ dir dioxus's own asset routes read.
    wrapProgram "$out/bin/meter-relay" \
      --set MR_WEB_DIR "$out/public" \
      --set DIOXUS_PUBLIC_PATH "$out/public"

    runHook postInstall
  '';

  doCheck = false;

  meta = with lib; {
    description = "Share one grid meter between Solis and Solax inverters, with a live Dioxus dashboard";
    homepage = "https://github.com/cjdell/meter-relay";
    mainProgram = "meter-relay";
    platforms = platforms.linux;
  };
}
