#!/usr/bin/env bash
# Build the Maya-DSS pack that deepseek.nix's engine reads for 1214.
#
# Runs Project Maya's tools/ds4/pack_gguf.py on the Maya-XS shards +
# DSpark drafter, producing:
#   ds4.txt        geometry (deepseek_v41 keys)
#   tensors.txt    every tensor as file/offset/bytes/dims (the mmap index)
#   engram.bin     the Engram hash tables
#   tokenizer/     vocab.json + merges.txt + tokenizer.json
#   vision.bin/json  (if ../vision/ exists — built by vision_pack.py)
#
# Idempotent: an existing ds4.txt is left alone unless --force.
#
# Usage:
#   scripts/models/pack-deepseek-v41-1214.sh
#   scripts/models/pack-deepseek-v41-1214.sh --force
#   scripts/models/pack-deepseek-v41-1214.sh --dry-run
set -euo pipefail

MODELS=/models-nvme/deepseek-v41-1214
PACK=$MODELS/maya-ds4
TOOLS=/models-nvme/tools
COMMIT=v1.2.26

# pack_gguf.py from project-maya (same as the 1017 pack script)
PINNED=(
  "ds4/pack_gguf.py"
  "ds4/engram_hash.py"
  "strata_tokenizer.py"
)

FORCE=0
DRY=0
for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    --dry-run) DRY=1 ;;
    *) echo "unknown option: $a (want --force, --dry-run)" >&2; exit 2 ;;
  esac
done

if [ "$FORCE" = 0 ] && [ -f "$PACK/ds4.txt" ]; then
  echo "ok      $PACK (ds4.txt present; --force to re-index)"
  exit 0
fi

# Verify the shards exist
shards=()
for f in "$MODELS"/Maya-XS/*.gguf; do
  [ -f "$f" ] && shards+=("Maya-XS/${f##*/}")
done
if [ "${#shards[@]}" = 0 ]; then
  echo "no Maya-XS/*.gguf in $MODELS — run: scripts/models/fetch-deepseek-v41-1214.sh" >&2
  exit 1
fi
echo "shards  ${shards[*]}"

# DSpark drafter
DSPARK_ARG=()
if [ -f "$MODELS/dspark/dspark-xs2.json" ]; then
  DSPARK_ARG=(--drafter "$MODELS/dspark/dspark-xs2.json")
  echo "dspark  $MODELS/dspark/dspark-xs2.json"
else
  echo "note    no dspark/: packing without a drafter" >&2
fi

# Vision: pack_gguf.py's default is <model>/../vision — for 1214 the
# vision tower from the 1017 pack works (same architecture), OR the
# 1214 repo's vision/ directory.  Check both paths.
VISION_ARG=()
if [ -f /models-nvme/vision/vision.json ]; then
  # The 1017-era vision pack (same vision architecture for 1214)
  VISION_ARG=(--vision /models-nvme/vision)
  echo "vision  /models-nvme/vision (1017 pack, same arch)"
elif [ -f "$MODELS/vision/vision.json" ]; then
  VISION_ARG=(--vision "$MODELS/vision")
  echo "vision  $MODELS/vision"
else
  echo "note    no vision/ found: packing text-only" >&2
fi

# python3 is not on PATH on this fleet (AGENTS.md)
if command -v python3 >/dev/null 2>&1; then
  PY=(python3)
else
  PY=(nix shell nixpkgs#python3 --command python3)
fi

args=(--model "$MODELS" --shards "${shards[@]}")
args+=("${DSPARK_ARG[@]+${DSPARK_ARG[@]}}")
args+=("${VISION_ARG[@]+${VISION_ARG[@]}}")

echo "pack    ${PY[*]} $TOOLS/ds4/pack_gguf.py ${args[*]}"
if [ "$DRY" = 1 ]; then
  exit 0
fi

mkdir -p "$PACK"
( cd "$TOOLS/ds4" && "${PY[@]}" -B pack_gguf.py "${args[@]}" )

echo
echo "Verify:"
echo "  nix build --no-link --print-out-paths .#maya-ds4 | xargs -I{} {} --pack $PACK --pack-info"
echo "  (look for deepseek_v41 geometry, 5 shards, engram, dspark, vision)"
