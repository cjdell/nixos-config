#!/usr/bin/env bash
# Fetch the Radiance (.rad) container for Breadchonk-Nano-95B v3.0 — the
# post-trained NemoChonk-Nano-95B-A7B-Preview that hosts/zen3-nixos/ai/
# breadchonk-nano.nix serves as the default swap lane on the R9700.
#
# WHAT IT IS: chleba/breadchonk-nano-95b (v3.0) — JEPA temporal step-PRM +
# derailment-DPO + orthogonal weight souping post-trained from 100% untouched
# mistralai/NemoChonk-Nano-95B-A7B-Preview. The merge touches only shard 1's
# 88 BF16 matrices (32 Global DSA + 56 shared experts); all 512 MXFP4 routed
# experts, the vision tower and MTP-3 are bit-identical to base. Author-claimed
# (self-reported, deterministic grading): Terminal-Bench 2.1 50% -> 87.5%,
# LiveCodeBench +11.2pp, -32.5% average output tokens, -75% agent timeouts.
#
# THE PACK: eumesmobernas/Breadchonk-Nano-95B-v3-DownBoost-37G-Radiance —
# breadchonk-v3-37g-downboost-mtp.rad, 37.14 GiB on disk / 33.93 GiB loaded
# text-only. Asymmetric down-boost: dense INT8 trunk + shared experts from the
# v3.0 merge, 16/28 ffn_down_exps layers at EXPCALIB-calibrated u3/u4 (every
# entry and exit layer), all gate_up + u2 MTP from danielcherubini's
# EXPCALIB IQ2R-XL calibration — the same lineage as the deployed
# nemochonk-nano-iq2r-xl-df2.rad. Measured by the quant author on an RX 9070 XT
# 16 GB (Radiance v2.13.0): 114.6 t/s decode (vs 129.0 stock IQ2R-XL), but
# agentic tasks 1.7-1.8x faster in wall clock from the token savings;
# held-out PPL 5.2793 vs 5.2966 for the plain breadchonk IQ2R-XL.
#
# VISION: the lane serves with mm-max-patches: 12100, the native 1540-pixel
# Pixtral maximum (110x110 raw patches at patch 14), and
# vision-tower-placement: ram, keeping the 3.11 GiB Pixtral tower in pinned
# host memory. Do not set mm-max-patches to 0 (that serves text only).
#
# Every file is pinned by repo revision + upstream size + LFS SHA-256, so a
# moved HEAD or a truncated download cannot pass as a model file. Model data
# lives on /models-nvme, not in the Nix store.
#
# Usage:
#   scripts/fetch-breadchonk-nano.sh           # fetch + verify
#   scripts/fetch-breadchonk-nano.sh --check   # verify what is on disk, no network
set -euo pipefail

REV=9b50c0644c131f8facebbd89418bc2ca5d4e618d     # eumesmobernas/...-Radiance HEAD, 2026-12-25
BASE="https://huggingface.co/eumesmobernas/Breadchonk-Nano-95B-v3-DownBoost-37G-Radiance/resolve/$REV"
OUT=/models-nvme/Breadchonk-Nano-Radiance

FILES=(
  "breadchonk-v3-37g-downboost-mtp.rad 39866306560 74ab25f8cf3e5be2a891ecd06b6872d04ef5f1801ca0bc47d282f3f52164d91c"
  "SHA256SUMS 102 -"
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

mkdir -p "$OUT"
for entry in "${FILES[@]}"; do
  read -r path bytes sha <<<"$entry"
  if verify_file "$path" "$bytes" "$sha"; then
    echo "ok: $path"
    continue
  fi
  echo "fetching $path ($(numfmt --to=iec "$bytes")) ..."
  # -C - resumes a partial .part left by an interrupted run; the sha check
  # below still decides whether the bytes are right.
  curl -fsSL -C - --retry 3 -o "$OUT/$path.part" "$BASE/$path"
  mv "$OUT/$path.part" "$OUT/$path"
  verify_file "$path" "$bytes" "$sha"
done