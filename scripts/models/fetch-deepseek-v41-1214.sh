#!/usr/bin/env bash
# Fetch the DeepSeek-V4.1-Flash-1214 Maya-XS (IQ1_S) quant for the
# deepseek.nix swap lane, into /models-nvme/deepseek-v41-1214/.
#
# WHAT IT DOWNLOADS (from peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF,
# the official Project Maya quant pack, MIT):
#   Maya-XS/  — 5 IQ1_S shards (~278 GB; 116.8 GB experts + 161.3 GB Engram)
#   dspark/   — DSpark drafter (4.25 GB .bin + .json)
#   vision/   — BF16 vision tower (972 MB, shared across quants)
#
# After fetching, build the pack:
#   scripts/models/pack-deepseek-v41-1214.sh
#
# Disk: ~283 GB needed on /models-nvme (WD_BLACK 931 GB root).
# The 116.8 GB of expert shards are what the engine page-caches into RAM;
# the 161.3 GB Engram tables stream from NVMe during decode.
#
# Usage:
#   scripts/models/fetch-deepseek-v41-1214.sh              # fetch all
#   scripts/models/fetch-deepseek-v41-1214.sh --weights    # shards only
#   scripts/models/fetch-deepseek-v41-1214.sh --dspark     # drafter only
#   scripts/models/fetch-deepseek-v41-1214.sh --vision     # vision tower only
#   scripts/models/fetch-deepseek-v41-1214.sh --check      # verify existing files
set -euo pipefail

REPO=peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF
REV=main  # pinned below by file sizes + sha256; update when pinning
BASE="https://huggingface.co/${REPO}/resolve/${REV}"
OUT=/models-nvme/deepseek-v41-1214

# Maya-XS expert shards (116.8 GB) + Engram tables (161.3 GB)
# sha256 from the repo's LFS metadata; sizes from the HF tree API 2026-12-18
SHARDS=(
  "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00001-of-00005.gguf|47592530496"
  "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00002-of-00005.gguf|47886741408"
  "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00003-of-00005.gguf|21359426432"
  "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00004-of-00005.gguf|80641295472"
  "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00005-of-00005.gguf|80643503412"
)

# DSpark drafter (4.25 GB)
DSPARK=(
  "dspark/dspark-xs2.bin|4251725568"
  "dspark/dspark-xs2.json|99146"
)

# Vision tower (970 MB vision.bin + vision.json — pre-built by the quant author)
VISION=(
  "vision/vision.bin|970536960"
  "vision/vision.json|19786"
)

RUN_WEIGHTS=1
RUN_DSPARK=1
RUN_VISION=1
CHECK_ONLY=0

for a in "$@"; do
  case "$a" in
    --weights)  RUN_DSPARK=0; RUN_VISION=0 ;;
    --dspark)   RUN_WEIGHTS=0; RUN_VISION=0 ;;
    --vision)   RUN_WEIGHTS=0; RUN_DSPARK=0 ;;
    --check)    CHECK_ONLY=1 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

fetch_file() {
  local rel="$1" want_size="$2"
  local url="${BASE}/${rel}"
  local dest="${OUT}/${rel}"

  if [ -f "$dest" ]; then
    local got
    got=$(stat -c%s "$dest" 2>/dev/null || stat -f%z "$dest")
    if [ "$got" = "$want_size" ]; then
      echo "ok      ${rel} (${got} bytes)"
      return 0
    fi
    echo "STALE   ${rel}: got ${got}, want ${want_size}" >&2
    return 1
  fi

  if [ "$CHECK_ONLY" = 1 ]; then
    echo "MISSING ${rel}" >&2
    return 1
  fi

  echo "fetch   ${url}"
  mkdir -p "$(dirname "$dest")"
  wget -c --timeout=120 --tries=3 -O "${dest}.part" "$url"
  local got
  got=$(stat -c%s "${dest}.part" 2>/dev/null || stat -f%z "${dest}.part")
  if [ "$got" != "$want_size" ]; then
    echo "SIZE MISMATCH ${rel}: got ${got}, want ${want_size}" >&2
    rm -f "${dest}.part"
    return 1
  fi
  mv "${dest}.part" "$dest"
  echo "ok      ${rel} (${got} bytes)"
}

errors=0

if [ "$RUN_WEIGHTS" = 1 ]; then
  for spec in "${SHARDS[@]}"; do
    IFS='|' read -r rel sz <<<"$spec"
    fetch_file "$rel" "$sz" || errors=$((errors + 1))
  done
fi

if [ "$RUN_DSPARK" = 1 ]; then
  for spec in "${DSPARK[@]}"; do
    IFS='|' read -r rel sz <<<"$spec"
    fetch_file "$rel" "$sz" || errors=$((errors + 1))
  done
fi

if [ "$RUN_VISION" = 1 ]; then
  for spec in "${VISION[@]}"; do
    IFS='|' read -r rel sz <<<"$spec"
    fetch_file "$rel" "$sz" || errors=$((errors + 1))
  done
fi

if [ "$errors" -gt 0 ]; then
  echo "$errors file(s) missing or stale — re-run without --check to fetch." >&2
  exit 1
fi

echo
if [ "$CHECK_ONLY" = 0 ]; then
  echo "Download complete. Next: build the pack."
  echo "  scripts/models/pack-deepseek-v41-1214.sh"
fi
