#!/usr/bin/env bash
# Build the vision tower pack that deepseek.nix's --vision on reads.
#
# WHAT IT DOES.  Maya's vision path does not use llama.cpp's mmproj (the
# BF16 .gguf already on disk is for that path).  The engine reads vision
# from a vision.bin + vision.json folder that tools/ds4/vision_pack.py
# builds from DeepSeek's OWN safetensors checkpoint (shard 1: the
# vision.* and aligner.* tensors, BF16).  This script:
#
#   1. Downloads model-00001-of-00048.safetensors (970 MB) + config.json
#      from the pinned HF revision into $VISION_DIR/
#   2. Runs vision_pack.py --dir $VISION_DIR → vision.bin + vision.json
#   3. Re-runs pack_gguf.py (via scripts/pack-deepseek-v41.sh --force)
#      so the pack's tensors.txt + ds4.txt gain the vision geometry
#
# After this, set --vision on in deepseek.nix and rebuild.
#
# VRAM: the vision encoder is ~1 GiB BF16, loaded temporarily during
# image encoding (vision_hold/vision_release borrows from the expert
# cache); with 32 GiB VRAM and the MoE streaming from RAM, this is
# easily affordable.
#
# Idempotent: existing vision.bin + vision.json are left alone unless
# --force.
#
# Usage:
#   scripts/models/vision-pack-deepseek-v41.sh              # download + pack
#   scripts/models/vision-pack-deepseek-v41.sh --force      # re-download + re-pack
#   scripts/models/vision-pack-deepseek-v41.sh --download   # download only
#   scripts/models/vision-pack-deepseek-v41.sh --pack-only  # vision_pack.py on existing files
#   scripts/models/vision-pack-deepseek-v41.sh --reindex    # re-run pack_gguf.py --force
set -euo pipefail

MODELS=/models-nvme/deepseek-v41
VISION_DIR=/models-nvme/vision
PACK=$MODELS/maya-ds4
TOOLS=/models-nvme/tools

# Pinned revision: deepseek-ai/DeepSeek-V4.1-Flash-1017 @ 1bae0e10
# (same as tools/ds4/download_gguf.json's "vision" entry in project-maya
# v1.2.17; the GGUFs we have were fetched from the same repo).
HF_REPO=deepseek-ai/DeepSeek-V4.1-Flash-1017
HF_REV=1bae0e1088993b9b82de08f59de5be5a34e42170
HF_BASE=https://huggingface.co/$HF_REPO/resolve/$HF_REV

# Pinned files (sha256 from download_gguf.json v1.2.17)
SHARD=model-00001-of-00048.safetensors
SHARD_SHA=13bd121075f0b68cb7e8e8021a1011d42a81a83f557a2602fd9c07d52fddb0ec
SHARD_SIZE=970533624
CONFIG=config.json
CONFIG_SHA=8be45ce0476004a3f529fd896115a4a2e800a129ad2d3ec05b16050f52e21879

# vision_pack.py's tool pin (same commit as pack-deepseek-v41.sh)
VISION_TOOL=$TOOLS/ds4/vision_pack.py
VISION_TOOL_SHA=""  # set after first fetch; update when pinning a new commit

# python3 is not on PATH on this fleet (AGENTS.md)
if command -v python3 >/dev/null 2>&1; then
  PY=(python3)
else
  PY=(nix shell nixpkgs#python3 nixpkgs#python3Packages.numpy --command python3)
fi

FORCE=0
DOWNLOAD_ONLY=0
PACK_ONLY=0
REINDEX=0
for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    --download) DOWNLOAD_ONLY=1 ;;
    --pack-only) PACK_ONLY=1 ;;
    --reindex) REINDEX=1 ;;
    *) echo "unknown option: $a (want --force, --download, --pack-only, --reindex)" >&2; exit 2 ;;
  esac
done

# --- Step 1: download shard 1 + config.json ---
download() {
  local url=$1 out=$2 want_sha=$3 want_size=${4:-}
  if [ -f "$out" ]; then
    have=$(sha256sum "$out" | cut -d' ' -f1)
    if [ "$have" = "$want_sha" ]; then
      echo "ok      $out ($have)"
      return 0
    fi
    if [ "$FORCE" = 0 ]; then
      echo "STALE   $out" >&2
      echo "  sha256 $have" >&2
      echo "  pinned $want_sha" >&2
      echo "  Use --force to re-download." >&2
      exit 1
    fi
    echo "stale   $out — re-downloading (--force)"
    rm -f "$out"
  fi
  echo "fetch   $url → $out"
  mkdir -p "$(dirname "$out")"
  # Use wget -c for resumability (the shard is ~1 GB)
  wget -c --timeout=60 --tries=3 -O "$out.part" "$url"
  # Verify size if known
  if [ -n "$want_size" ]; then
    got=$(stat -c%s "$out.part" 2>/dev/null || stat -f%z "$out.part")
    if [ "$got" != "$want_size" ]; then
      echo "SIZE MISMATCH $out.part: got $got want $want_size" >&2
      rm -f "$out.part"
      exit 1
    fi
  fi
  # Verify sha256
  have=$(sha256sum "$out.part" | cut -d' ' -f1)
  if [ "$have" != "$want_sha" ]; then
    echo "SHA MISMATCH $out.part" >&2
    echo "  got    $have" >&2
    echo "  want   $want_sha" >&2
    rm -f "$out.part"
    exit 1
  fi
  mv "$out.part" "$out"
  echo "ok      $out ($have)"
}

if [ "$REINDEX" = 0 ] && [ "$PACK_ONLY" = 0 ]; then
  mkdir -p "$VISION_DIR"
  download "$HF_BASE/$SHARD" "$VISION_DIR/$SHARD" "$SHARD_SHA" "$SHARD_SIZE"
  download "$HF_BASE/$CONFIG" "$VISION_DIR/$CONFIG" "$CONFIG_SHA" ""
fi

if [ "$DOWNLOAD_ONLY" = 1 ]; then
  echo "done    download complete; run --pack-only to build vision.bin"
  exit 0
fi

# --- Step 2: run vision_pack.py ---
if [ "$REINDEX" = 0 ]; then
  if [ ! -f "$VISION_TOOL" ]; then
    echo "MISSING $VISION_TOOL — run: scripts/fetch-deepseek-v41.sh --tools" >&2
    exit 1
  fi
  if [ -f "$VISION_DIR/vision.bin" ] && [ -f "$VISION_DIR/vision.json" ] && [ "$FORCE" = 0 ]; then
    echo "ok      $VISION_DIR/vision.bin + vision.json (use --force to re-pack)"
  else
    echo "pack    vision_pack.py --dir $VISION_DIR"
    ( cd "$TOOLS/ds4" && "${PY[@]}" -B vision_pack.py --dir "$VISION_DIR" )
    echo "ok      $VISION_DIR/vision.bin + vision.json"
  fi
fi

if [ "$PACK_ONLY" = 1 ]; then
  echo "done    vision_pack.py complete; run scripts/pack-deepseek-v41.sh --force to re-index"
  exit 0
fi

# --- Step 3: re-run pack_gguf.py so the pack picks up vision/ ---
echo
echo "re-indexing the pack to include the vision tower ..."
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
"$SCRIPT_DIR/../pack-deepseek-v41.sh" --force

echo
echo "Now verify the engine sees the vision tensors:"
echo "  nix build --no-link --print-out-paths .#maya-ds4 | xargs -I{} {} --pack $PACK --pack-info"
echo "  (look for vision.* entries in the output)"
echo
echo "Then set --vision on in hosts/zen3-nixos/ai/deepseek.nix and rebuild."
