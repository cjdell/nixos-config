#!/usr/bin/env bash
# Build the pack that hosts/zen3-nixos/ai/deepseek.nix's engine reads.
#
# The strata-dsv41 binary does not take a GGUF: its own usage line is
#   maya-ds4 --pack <model>/maya-ds4
# and `--pack-info` on a bare directory says `ds4.txt: not found`.  Upstream's
# retired Terminal used to build that pack; the community's packer does it from
# the GGUFs and is what this script runs — Project Maya's tools/ds4/pack_gguf.py
# (MIT), stdlib-only, "beside the model's files (no weights copied)".  It writes
#   ds4.txt       geometry (the GGUF's deepseek41.* keys), format gguf
#   tensors.txt   every tensor as file/offset/bytes/dims — the index the engine
#                 mmaps, which is why the 248 GiB is never duplicated
#   engram.bin    the Engram hash tables (from the GGUF metadata)
#   tokenizer/    vocab.json + merges.txt + token_type.json + tokenizer.json
#                 (serve needs these; it reads DeepSeek's pre-tokenizer and
#                 special ids from tokenizer.json)
#
# The pack is ~1 GB of index, so this is CPU/IO for minutes, not a disk buy.
#
# WHY THE SHA256 CHECK FIRST: the pack is what turns 248 GiB of bytes into a
# model.  A packer that silently differs answers in noise with a healthy-looking
# engine, so the pinned files are verified before a single tensor is indexed
# (fetch them with: scripts/fetch-deepseek-v41.sh --tools).
#
# Idempotent: an existing ds4.txt is left alone unless --force.
#
# Usage:
#   scripts/pack-deepseek-v41.sh              # pack, or say it is already packed
#   scripts/pack-deepseek-v41.sh --force      # re-index (after a --check change)
#   scripts/pack-deepseek-v41.sh --dry-run    # print the command, run nothing
set -euo pipefail

MODELS=/models-nvme/deepseek-v41
PACK=$MODELS/maya-ds4
TOOLS=/models-nvme/tools
COMMIT=c9f5560142fca4cc6d97acf1a44bd89cd0727d3b   # mw00/project-maya main, 2026-12-01

# rel path -> sha256 of the pinned revision (scripts/fetch-deepseek-v41.sh --tools)
PINNED=(
  "ds4/pack_gguf.py|f45c5c16cbd59d5aa1ad5b22d07f082818d4d806cfa9254b66bc173d9a458859"
  "ds4/engram_hash.py|764106d9c4c48c0a16f2357903806872333775bda374690a21e08bb5430ecba4"
  "strata_tokenizer.py|c2ea4639846c43c0f6bb4efec3cee25d892fec4bceb46aedc084bf3240524f47"
)
# The mmproj must stay OUT of the pack: pictures need Maya's vision_pack.py
# folder, not llama.cpp's mmproj, and pack_gguf indexes every *.gguf it is not
# told about. The vision tower comes from /models-nvme/vision/ (built by
# scripts/models/vision-pack-deepseek-v41.sh), NOT from this mmproj.
#
# --without is NOT the way to do that (learned live: it means "this shard of the
# split holds only its Engram tables, take them from --engram" and refuses to run
# without --engram). The right flag is --shards: name the files that ARE the
# model, and the foreign one is simply not in the list.
SKIP=(mmproj-DeepSeek-V4.1-Flash-1017-BF16.gguf)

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

for spec in "${PINNED[@]}"; do
  IFS='|' read -r rel want <<<"$spec"
  p=$TOOLS/$rel
  if [ ! -f "$p" ]; then
    echo "MISSING $p — run: scripts/fetch-deepseek-v41.sh --tools" >&2
    exit 1
  fi
  have=$(sha256sum "$p" | cut -d' ' -f1)
  if [ "$have" != "$want" ]; then
    echo "STALE   $p" >&2
    echo "  sha256 $have" >&2
    echo "  pinned $want  ($COMMIT)" >&2
    echo "  Re-fetch with scripts/fetch-deepseek-v41.sh --tools, or pin the new" >&2
    echo "  hash here deliberately — do not run a packer this script cannot name." >&2
    exit 1
  fi
  echo "ok      $rel ($have)"
done

args=(--model "$MODELS")
if [ -f /models-nvme/dspark/dspark.json ]; then
  # pack_gguf's own default is <model>/../dspark/dspark.json, so this is the
  # same file; named so the command below is copy-paste honest about the drafter.
  args+=(--drafter /models-nvme/dspark/dspark.json)
else
  echo "note    no /models-nvme/dspark/dspark.json: packing without a DSpark" >&2
  echo "        drafter (scripts/fetch-deepseek-v41.sh --drafter).  The engine" >&2
  echo "        starts and drafts nothing; deepseek.nix's ConditionPathExists" >&2
  echo "        holds the lane off until it is there." >&2
fi
# Every *.gguf in the model dir except the ones named in SKIP, in byte-order
# sorted names (LC_ALL=C so it is the same order on any host): the five IQ2_XS
# shards, then the separate Engram table file.  The Engram tensors are read
# IN PLACE from it (see pack_gguf's "the same bytes, read in place"), so it is a
# shard of the model, not an --engram set — --engram is for a quant that leaves
# the tables out of its own files entirely.
shards=()
for f in $(LC_ALL=C ls "$MODELS"/*.gguf); do
  b=${f##*/}
  skip=0
  for s in "${SKIP[@]}"; do
    [ "$b" = "$s" ] && skip=1
  done
  [ "$skip" = 0 ] && shards+=("$b")
done
if [ "${#shards[@]}" = 0 ]; then
  echo "no *.gguf in $MODELS — the weights have not been fetched?" >&2
  exit 1
fi
args+=(--shards "${shards[@]}")
echo "shards  ${shards[*]}"

echo "pack    python3 $TOOLS/ds4/pack_gguf.py ${args[*]}"
if [ "$DRY" = 1 ]; then
  exit 0
fi
mkdir -p "$PACK"
# python3 is not on PATH on this fleet (AGENTS.md); take it from nixpkgs when the
# machine really has none.
if command -v python3 >/dev/null 2>&1; then PY=(python3); else PY=(nix shell nixpkgs#python3 --command python3); fi
( cd "$TOOLS/ds4" && "${PY[@]}" -B pack_gguf.py "${args[@]}" )

echo
echo "Now check the pack with the engine itself, before trusting a swap:"
echo "  engine=\$(nix build --no-link --print-out-paths .#strata-dsv41)"
echo "  \$engine/bin/strata-dsv41 --pack $PACK --pack-info"
echo "  \$engine/bin/strata-dsv41-smoke --exe \$engine/bin/strata-dsv41 --pack $PACK --tokens 16"
echo "(smoke.py reads the ANSWER, not the exit code: a pack that loads can still"
echo " answer in noise, and that is exactly what a wrong pack recipe produces.)"
