#!/usr/bin/env bash
# Fetch Unsloth's Qwen4-35B-A3B GGUF (UD-Q4_K_XL) + MTP sidecar for Strata's
# q4_lite engine (zen3-nixos) — the model data behind
# hosts/zen3-nixos/ai/strata.nix's models.qwen4-35b-a3b swap lane
# (strata-qwen4-35b-a3b.service, :8101, id qwen4-35b-a3b-ud-q4_k_xl).
#
# WHY /models-nvme: /home is the 99 %-full partition the 94 GB Flash-Next pack
# lives on; this lane adds 24.7 + 11.5 + 2.0 GB of weights plus ~23 GB for
# the split trunk view the repack writes, so like the DeepSeek (248 GiB) and
# looped-adapter lanes it lives on the second NVMe (scripts/fetch-deepseek-v41.sh
# and scripts/fetch-looped-flash-next.sh set the precedent; the partition is
# declared by hosts/zen3-nixos/ai/deepseek.nix).
#
# What the q4_lite path actually reads (PR Niko1221/Strata#7774,
# docs/QWEN4_35B.md in the engine tree):
#   * shard 1 (24.72 GB)  — 41-block qwen4exp file: 40 trunk layers + blk.40,
#     the in-file MTP tail, with llama.cpp's MERGED tensors. The repack
#     converts it to the 40-block trunk view the engine wants.
#   * shard 2 (11.52 GB)  — the engram: per_layer_token_embd.weight, the 20B
#     n-gram PLE table (IQ4_NL here), read with --ple-gguf. Byte-identical
#     across every UD quant of this release (same LFS oid 419b9385…), like
#     Flash-Next's shard-2 table.
#   * mtp-Q8_0 (2.01 GB)  — the MTP drafter sidecar, converted by
#     mtp_qwen4_rt.py into the core/mtp.cpp runtime layout (the PR measured
#     40.3 % acceptance at --spec 4, +15 % chat / +27 % agent).
# Size + SHA-256 pins (the HF LFS oids; the shards as read 2026-12-04, the
# MTP sidecar re-pinned 2026-12-11 after Qwen republished the draft layer on
# 2026-12-07 — same size, new bytes; Strata 0.2.29 measured +7-10 % decode
# with it): a truncated or corrupted download cannot pass. The repo also now
# carries DFlash draft files (MTP/dflash-Qwen4-35B-A3B-Q4_K_M/Q8_0.gguf) for
# llama.cpp — this engine's MTP runtime is built from the Q8_0 sidecar only. REVISION MATTERS LESS HERE THAN
# FOR THE OLDER LANES: the release is <48 h old and Unsloth is still
# re-uploading the repo — pinning an exact commit that HEAD moves past gets
# the resolve URL 404'd off the CDN mid-download (measured 2026-12-04: rev
# 85a51187 died with 404 after 1.9 GB). So REV defaults to HEAD and
# `--rev <sha>` re-pins it once the tree settles; the sha256 pins are the
# real integrity gate.
#
# NOT fetched by default: mmproj-BF16.gguf (903 MB, --extra mmproj) — the
# lane started text-only; VISION IS ON since 2026-12-05 (vision = true in
# strata.nix), so a from-scratch deploy needs `--extra mmproj` or the unit's
# ConditionPathExists fails it inactive. The file is the same qwen4exp ViT
# family as Flash-Next's, so it goes through the main lane's strata-vision.
# engram-*-Q8_0/IQ4_NL/BF16 standalone
# tables (the .gguf_file variants) are for llama.cpp's -ot per_layer_token_embd
# path, not this engine — --ple-gguf reads shard 2.
#
# Idempotent: a file already present at the right size and hash is skipped, so
# re-running resumes (wget -c) and re-verifies. Nothing here deletes or
# replaces anything; scripts/repack-strata-qwen4-35b-a3b.sh builds the trunk
# view, the pack, the 40x256 expert profile and the MTP runtime from this
# directory.
#
# Usage:
#   scripts/fetch-strata-qwen4-35b-a3b.sh                # the live set (2 shards + MTP)
#   scripts/fetch-strata-qwen4-35b-a3b.sh --rev <sha>    # pin an HF revision
#   scripts/fetch-strata-qwen4-35b-a3b.sh --extra mmproj # ...plus mmproj-BF16
#   scripts/fetch-strata-qwen4-35b-a3b.sh --list         # what is pinned
#   scripts/fetch-strata-qwen4-35b-a3b.sh --check        # verify what is on disk, no network
set -euo pipefail

REV=HEAD # --rev <sha> pins it; see the REVISION note above
OUT=/models-nvme/Qwen4-35B-A3B-UD-Q4_K_XL-GGUF

# name -> "bytes sha256" (HF LFS oids as read 2026-12-04; the MTP file
# lives under MTP/ in the repo and is fetched flat, like every other lane)
declare -A FILES=(
  [Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf]="24719106144 c70ce391c1a6bb464837e52c5c5648292cb48b7ab38fb01b2238ed0676b97cb8"
  [Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf]="11520258240 419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4"
  [mtp-Qwen4-35B-A3B-Q8_0.gguf]="2006805984 09ee7bbed8eb6e8108c4d5eadbfb34f24e899a74ebae65a6675e7b0d660d7cf6"
)
# subpath on the HF repo for files stored in a subdirectory (fetched flat)
declare -A SUBPATH=(
  [Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf]="UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
  [Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf]="UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"
  [mtp-Qwen4-35B-A3B-Q8_0.gguf]="MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf"
)

declare -A EXTRA=(
  [mmproj]="mmproj-BF16.gguf|902822144 db3ccef727493272bd338ca87a3e186caaf5fe442118de1c561f7e07ac15a70e"
)

list_sizes() {
  echo "pinned at HF revision $REV (unsloth/Qwen4-35B-A3B-GGUF) -> $OUT"
  for name in $(printf '%s\n' "${!FILES[@]}" | sort); do
    printf '  %-48s %s\n' "$name" "${FILES[$name]% *}"
  done
  echo "extras (--extra <name>): mmproj (902,822,144 B, text-only lane skips it)"
}

# ---- args ----
extras=()
check_only=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check) check_only=1 ;;
    --list) list_sizes; exit 0 ;;
    --rev) REV="${2:-HEAD}"; shift ;;
    --extra) extras+=("${2:-}"); shift ;;
    -h|--help) sed -n '2,45p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
BASE="https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/$REV"

for x in "${extras[@]}"; do
  spec="${EXTRA[$x]:-}"
  [ -n "$spec" ] || { echo "no pin for --extra $x; --extra is one of: ${!EXTRA[*]}" >&2; exit 2; }
  FILES["${spec%%|*}"]="${spec#*|}"
done

check_one() { # path bytes sha -> 0 ok, 1 mismatch
  local p=$1 bytes=$2 sha=$3
  [ -f "$p" ] && [ "$(stat -c %s "$p")" -eq "$bytes" ] || return 1
  echo "  verifying sha256 of $(basename "$p") ($(numfmt --to=iec "$bytes")) ..."
  echo "$sha  $p" | sha256sum -c - || return 1
  return 0
}

mkdir -p "$OUT"

if [ "$check_only" -eq 0 ]; then
  # Guard the download against the free space the SELECTED files need, plus
  # the ~23 GB the repack's trunk view will write next to shard 1, plus slack.
  need_b=0
  for spec in "${FILES[@]}"; do need_b=$((need_b + ${spec% *})); done
  need_gib=$((need_b / 1024 / 1024 / 1024 + 24 + 2))
  free_kb=$(df --output=avail -k "$OUT" | tail -1 | tr -d ' ')
  [ "$free_kb" -gt $((need_gib * 1024 * 1024)) ] || {
    echo "only $((free_kb / 1024 / 1024)) GiB free on $OUT; this run needs ~${need_gib} GiB (incl. the trunk view)." >&2
    echo "Nothing is fetched and nothing is deleted." >&2
    exit 1
  }
fi

rc=0
for name in $(printf '%s\n' "${!FILES[@]}" | sort); do
  read -r bytes sha <<<"${FILES[$name]}"
  dest="$OUT/$name"
  if check_one "$dest" "$bytes" "$sha"; then
    echo "OK   $name (already complete)"
    continue
  fi
  if [ "$check_only" -eq 1 ]; then
    echo "MISS $name (absent, short, or hash mismatch)"
    rc=1
    continue
  fi
  url="$BASE/${SUBPATH[$name]:-$name}"
  echo "GET  $name <- $url (~$((bytes / 1024 / 1024 / 1024)) GiB, resumable)"
  wget -c --tries=20 --timeout=60 --progress=dot:giga -O "$dest" "$url" || {
    echo "wget failed for $name (re-run to resume)" >&2; rc=1; continue
  }
  check_one "$dest" "$bytes" "$sha" || { echo "HASH MISMATCH $name - delete it and re-run" >&2; rc=1; }
done

if [ "$rc" -eq 0 ]; then
  echo "every selected file present and verified in $OUT"
  echo "next: scripts/repack-strata-qwen4-35b-a3b.sh   # trunk view + pack + profile + MTP runtime"
fi
exit "$rc"
