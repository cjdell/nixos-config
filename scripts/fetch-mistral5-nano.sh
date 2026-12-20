#!/usr/bin/env bash
# Fetch Unsloth's Mistral 5 Nano (NemoChonk) GGUFs for the zen3-nixos swap lane.
#
# Mistral 5 Nano Preview (mistralai/NemoChonk-Nano-95B-A7B-Preview, 2026-12-17):
# 95.2B-total / 6.7B-active MoE (512 routed experts, top-10, released natively
# in MXFP4), 40 blocks of GDP linear + sparse attention (one 256-dim KV head),
# 1M context, text+image, Apache-adjacent Mistral Ecosystem Open-Weight 5
# license. hosts/zen3-nixos/ai/mistral5-nano.nix serves UD-Q4_K_XL through
# llama.cpp on the R9700 as a strata-swap lane.
#
# Unsloth's UD-Q4_K_XL keeps Mistral's original MXFP4 experts losslessly
# (~98 % of the weights) and stores the rest in Q8_0 — 49.5 + 3.9 GB in two
# shards that MUST sit beside each other (llama.cpp resolves the
# -00002-of-00002 sibling from shard 1's path). mmproj-F16.gguf is the vision
# encoder (only needed with --mmproj; it costs ~3.1 GiB of VRAM that would
# otherwise hold experts, ~1.4 tok/s of decode). The MTP head
# (mtp-...-Q8_0.gguf, --spec-type draft-mtp, needs llama.cpp >= b13445 /
# PR #35052) is pinned but NOT in the unit's run line: the community R9700+RAM
# router measured it SLOWER than no drafting (19.4-23.0 vs 23.5 tok/s), so it
# stays an opt-in A/B file.
#
# Every file is pinned by repo revision + upstream size + LFS SHA-256 from the
# HF API, so a moved HEAD or a truncated download cannot pass as a model file.
# Model data, so it lives on /models-nvme (the fast WD_BLACK root, with the
# rest of the big weights) and NOT in the store.
#
# Usage:
#   scripts/fetch-mistral5-nano.sh            # fetch + verify
#   scripts/fetch-mistral5-nano.sh --check    # verify what is on disk, no network
set -euo pipefail

REV=230bd63684ec5070de38c6feecec8ce2767de429      # unsloth/NemoChonk-Nano-95B-A7B-Preview-GGUF HEAD, 2026-12-20
BASE="https://huggingface.co/unsloth/NemoChonk-Nano-95B-A7B-Preview-GGUF/resolve/$REV"
OUT=/models-nvme/Mistral-5-Nano-GGUF

# path  bytes  sha256   (relative to $OUT; the first two are what the unit
# requires — ConditionPathExists on them, the rest are run-line options)
FILES=(
  "UD-Q4_K_XL/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00001-of-00002.gguf 49524185280 acaa1922b5c5ec587179a7781ae1d144a985b7929406e9a21c4d59dc0a594c8d"
  "UD-Q4_K_XL/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00002-of-00002.gguf 3858659584 c874ab8b2eac25887ac94889ef1bf966f91945e35f107f020d1f1b84b94ff5c4"
  "mmproj-F16.gguf 3339516384 35d858593cc3a0e5a235e830a02a1aa01956e7f9ffc515475902eef2ae8776c0"
  "mtp-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf 3530492736 634a6f417421b99bc16e02e1844e55b352406de3adbbd84e4df6fbb536ba69ce"
)

verify_file() { # path bytes sha -> 0 ok, 1 mismatch
  local f="$OUT/$1" bytes=$2 sha=$3
  [ -f "$f" ] && [ "$(stat -c %s "$f")" -eq "$bytes" ] || return 1
  echo "  verifying sha256 of $1 ($(numfmt --to=iec "$bytes")) ..."
  echo "$sha  $f" | sha256sum -c -
}

if [ "${1:-}" = "--check" ]; then
  rc=0
  for entry in "${FILES[@]}"; do
    read -r path bytes sha <<<"$entry"
    verify_file "$path" "$bytes" "$sha" || { echo "MISSING/MISMATCH: $OUT/$path"; rc=1; }
  done
  exit $rc
fi

mkdir -p "$OUT/UD-Q4_K_XL"
for entry in "${FILES[@]}"; do
  read -r path bytes sha <<<"$entry"
  if verify_file "$path" "$bytes" "$sha"; then
    echo "already there: $OUT/$path"
    continue
  fi
  free_kb=$(df --output=avail -k "$OUT" | tail -1 | tr -d ' ')
  [ "$free_kb" -gt $((bytes / 1024 + 2 * 1024 * 1024)) ] || {
    echo "not enough free in $OUT for $path (need $(numfmt --to=iec "$bytes"))" >&2
    exit 1
  }
  # Never two fetchers on the same .part (same lesson as fetch-deepseek-v41.sh:
  # overlapping `wget -c` writes = right size, wrong bytes).
  [ -e "$OUT/$path.part" ] && { echo "$OUT/$path.part exists — another fetch running? (or rm it)" >&2; exit 1; }
  echo "downloading $path ..."
  wget -c --tries=5 --timeout=60 -O "$OUT/$path.part" "$BASE/$path"
  mv "$OUT/$path.part" "$OUT/$path"
  verify_file "$path" "$bytes" "$sha" && echo "ok: $OUT/$path"
done
echo "all files present and verified under $OUT"
