#!/usr/bin/env bash
# Fetch the Radiance (.rad) container for Mistral 5 Nano (NemoChonk-Nano-95B-A7B-
# Preview) that hosts/zen3-nixos/ai/radiance-nano.nix serves on the R9700.
#
# Radiance (codeberg.org/StillDeadcode/radiance) is an AMD-native inference
# engine: raw AQL kernel dispatch instead of HIP graphs, its own quant format
# (IQ*R trellis), native FP8 KV for the mistrallarge5 architecture, and DFlash2
# block drafting. v2.12.0 is the release that supports Nano with DFlash2.
#
# THE DEPLOYED PACK (single 32 GiB card, TP1):
#   nemochonk-nano-iq2r-xl-df2.rad  34.34 GiB  KLD 0.0494 (PPL 8.6287 vs 8.3130
#   native) — the maintainer's TP1 build: calibrated IQ2R-XL routed experts, IQ8R
#   dense trunk, byte-exact MXFP4 where it matters, bundled DFlash2 drafter, full
#   BF16 Pixtral vision tower. Measured here: 141.4 tok/s decode, 7,088 tok/s
#   prefill, 97 tok/s decode at 200K depth, 262144-token window with an 8 GiB
#   pinned expert pool.
#
# OTHER PACKS in the same repo, if the disk ever has room (all need 2 cards for
# `all_vram`; on one card they only run expert_tiered):
#   nemochonk-nano-iq3r-xs-df2.rad 39.93 GiB  KLD 0.0313
#   nemochonk-nano-iq3r-s-df2.rad  45.18 GiB  KLD 0.0148
#   nemochonk-nano-iq3r-l-df2.rad   49.31 GiB  KLD 0.0111
#   nemochonk-nano-mxfp4-iq8r-trunk-df2.rad 53.96 GiB KLD 0.00479
#
# Every file is pinned by repo revision + upstream size + LFS SHA-256, so a
# moved HEAD or a truncated download cannot pass as a model file. Model data
# lives on /models-nvme, not in the Nix store.
#
# Usage:
#   scripts/fetch-radiance-nano.sh                 # fetch + verify
#   scripts/fetch-radiance-nano.sh --check         # verify what is on disk, no network
#   scripts/fetch-radiance-nano.sh --only iq3r-s   # fetch one of the packs by name
set -euo pipefail

REV=39c12055e0246efc04e750addbe64639ae3bcecf     # danielcherubini/NemoChonk-Nano-95B-A7B-Preview-Radiance HEAD, 2026-12-22
BASE="https://huggingface.co/danielcherubini/NemoChonk-Nano-95B-A7B-Preview-Radiance/resolve/$REV"
OUT=/models-nvme/Mistral-5-Nano-Radiance

FILES=(
  "nemochonk-nano-iq2r-xl-df2.rad 36871710720 8f6952dbfafec97a24c6fe79a34307a5b5120efba73b177df61cd173d738e141"
  "SHA256SUMS 708 -"
)

verify_file() { # path bytes sha -> 0 ok, 1 mismatch
  local f="$OUT/$1" bytes=$2 sha=$3
  [ -f "$f" ] && [ "$(stat -c %s "$f")" -eq "$bytes" ] || return 1
  [ "$sha" = "-" ] && return 0
  echo "  verifying sha256 of $1 ($(numfmt --to=iec "$bytes")) ..."
  echo "$sha  $f" | sha256sum -c -
}

if [ "${1:-}" = "--check" ]; then
  rc=0
  for entry in "${FILES[@]}"; do
    read -r path bytes sha <<<"$entry"
    verify_file "$path" "$bytes" "$sha" || { echo "MISSING/MISMATCH: $OUT/$path"; rc=1; }
  done
  exit "$rc"
fi

want=${2:-}
mkdir -p "$OUT"
for entry in "${FILES[@]}"; do
  read -r path bytes sha <<<"$entry"
  if [ -n "$want" ] && [[ "$path" != *"$want"* ]]; then continue; fi
  if verify_file "$path" "$bytes" "$sha"; then
    echo "ok: $path"
    continue
  fi
  echo "fetching $path ($(numfmt --to=iec "$bytes")) ..."
  curl -fsSL --retry 3 -o "$OUT/$path.part" "$BASE/$path"
  mv "$OUT/$path.part" "$OUT/$path"
  verify_file "$path" "$bytes" "$sha"
done
