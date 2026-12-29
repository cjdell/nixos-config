#!/usr/bin/env bash
# Build only ALVR's Vulkan layer in a writable scratch checkout. Run from an
# ALVR dev shell so ALVR_SRC and the native pkg-config inputs are present.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
src=${ALVR_SRC:?"ALVR_SRC is unset; run this inside nix develop .#alvr"}
vendor=${ALVR_VENDOR_DIR:?"ALVR_VENDOR_DIR is unset; run this inside nix develop .#alvr"}
patch_dir=${ALVR_PATCH_DIR:-$repo_root/hosts/precision-nixos}
scratch=${ALVR_SCRATCH_DIR:-/tmp/opencode/alvr-layer-build}

case "$scratch" in
  ""|/|"$repo_root")
    echo "Refusing unsafe ALVR_SCRATCH_DIR: '$scratch'" >&2
    exit 1
    ;;
esac

mkdir -p "$scratch"
rm -rf -- "$scratch/src" "$scratch/vendor"
mkdir -p "$scratch/src" "$scratch/vendor"
cp -a "$src/." "$scratch/src/"
cp -a "$vendor/." "$scratch/vendor/"
chmod -R u+w "$scratch/src" "$scratch/vendor"
vendor="$scratch/vendor"

# Match alvr-crane.nix's writable vendor copy and compatibility edits. The
# placeholder in fetchCargoVendor's config must name the actual vendor path.
sed -i "s|@vendor@|$vendor|g" "$vendor/.cargo/config.toml"
cp "$vendor/.cargo/config.toml" "$vendor/config.toml"
sed -i 's/self\.0\.call("SetSelection"/self.0.call::<()>("SetSelection"/' \
  "$vendor/source-registry-0/ashpd-0.8.1/src/desktop/clipboard.rs"
sed -i '/\[build-dependencies.bindgen\]/,/^\[/s/version = "0.69"/version = "0.72.1"/' \
  "$vendor/source-registry-0/libspa-sys-0.8.0/Cargo.toml"
sed -i '/^    "experimental",$/d' \
  "$vendor/source-registry-0/libspa-sys-0.8.0/Cargo.toml"
sed -i '/\.header("wrapper\.h")/a\        .clang_macro_fallback()' \
  "$vendor/source-registry-0/libspa-sys-0.8.0/build.rs"
cat "$vendor/.cargo/config.toml" >> "$scratch/src/.cargo/config.toml"

# Keep the same source-patch order as alvr-crane.nix for the files involved in
# the layer. The bindgen/vendor patches are only needed for the full workspace.
for patch_file in \
  alvr-cargo-target-dir.patch \
  alvr-headless-nvidia.patch \
  alvr-shared-ipc-path.patch \
  alvr-pose-fallback.patch; do
  patch -d "$scratch/src" -p1 < "$patch_dir/$patch_file"
done

export CARGO_TARGET_DIR="$scratch/target"
cd "$scratch/src"
cargo build --offline --package alvr_vulkan_layer

find "$CARGO_TARGET_DIR" -name 'libalvr_vulkan_layer.so' -print
