{
  lib,
  pkgs,
  craneLib,
  ...
}:

let
  # Keep the existing nixpkgs cargo-vendor workaround, including the bindgen
  # lockfile update, but make a writable copy for Crane's dependency build.
  vendor = pkgs.rustPlatform.fetchCargoVendor {
    name = "alvr-20.14.1";
    src = pkgs.alvr.src;
    hash = "sha256-p3dQ+W4udIRfzkiK7r/0N6n1GRAsmVh+7ez08ttiynQ=";
    patches = [ ./alvr-bindgen-0.72.1.patch ];
  };

  patchedVendor = pkgs.runCommand "alvr-20.14.1-vendor-patched" { } ''
    mkdir -p $out
    cp -r ${vendor}/. $out/
    chmod -R u+w $out

    # Crane reads config.toml from the vendor root. fetchCargoVendor writes the
    # same configuration below .cargo and leaves @vendor@ for its setup hook.
    sed -i "s|@vendor@|$out|g" $out/.cargo/config.toml
    cp $out/.cargo/config.toml $out/config.toml

    # These are the same compatibility edits as the existing ALVR override.
    sed -i 's/self\.0\.call("SetSelection"/self.0.call::<()>("SetSelection"/' \
      $out/source-registry-0/ashpd-0.8.1/src/desktop/clipboard.rs
    sed -i '/\[build-dependencies.bindgen\]/,/^\[/s/version = "0.69"/version = "0.72.1"/' \
      $out/source-registry-0/libspa-sys-0.8.0/Cargo.toml
    sed -i '/^    "experimental",$/d' \
      $out/source-registry-0/libspa-sys-0.8.0/Cargo.toml
    sed -i '/\.header("wrapper\.h")/a\        .clang_macro_fallback()' \
      $out/source-registry-0/libspa-sys-0.8.0/build.rs
  '';

  nativeBuildInputs = [
    pkgs.rust-cbindgen
    pkgs.pkg-config
    pkgs.rustPlatform.bindgenHook
    pkgs.autoAddDriverRunpath
  ];

  env = {
    inherit (pkgs.alvr)
      NIX_CFLAGS_COMPILE
      RUSTFLAGS
      PKG_CONFIG_ALLOW_CROSS
      RUST_LOG
      ;
    # Use eight of the sixteen available cores for the local Rust build.
    CARGO_BUILD_JOBS = "8";
    NIX_BUILD_CORES = "8";
  };

  commonArgs = {
    inherit (pkgs.alvr)
      src
      pname
      version
      buildInputs
      ;
    inherit nativeBuildInputs env;

    cargoVendorDir = patchedVendor;
    # Use the bindgen-updated lockfile in both Crane derivations. The bindgen
    # patch is applied to the vendor tree above, not to dummy source files.
    cargoLock = "${patchedVendor}/Cargo.lock";
    # Cargo 1.100 normalizes this older lockfile; --locked would reject that.
    # Keep builds offline while allowing the local lockfile update.
    cargoExtraArgs = "--offline";
    cargoBuildExtraArgs = "--exclude=alvr_xtask --workspace";
    doCheck = false;
  };

  # Dependency-only builds contain dummy sources, so they must not receive the
  # application source patches below. Reuse their artifacts in the real build.
  cargoArtifacts = craneLib.buildDepsOnly commonArgs;
in
craneLib.buildPackage (
  commonArgs
  // {
    inherit (pkgs.alvr)
      postBuild
      postInstall
      meta
      passthru
      ;
    inherit cargoArtifacts;

    patches = (pkgs.alvr.patches or [ ]) ++ [
      ./alvr-adb-path.patch
      ./alvr-adb-resumed.patch
      ./alvr-dashboard-relaunch.patch
      ./alvr-cargo-target-dir.patch
      ./alvr-drm-shim-path.patch
      ./alvr-headless-nvidia.patch
      ./alvr-shared-ipc-path.patch
      # SteamVR 2.16+ strips the compositor symbols. Recover the rendered pose
      # with a blind stack scan and use acquire-time fallback matching instead
      # of substituting the newest pose, which causes head-turn judder.
      ./alvr-pose-stutter.patch
      ./alvr-vrcompositor-process-name.patch
      ./alvr-vrcompositor-wrapper-nvidia.patch
      ./alvr-vrserver-only.patch
    ];

    preBuild = ''
      export CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu
    '';
  }
)
