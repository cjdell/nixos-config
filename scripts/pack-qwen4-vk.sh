#!/usr/bin/env bash
# Build the qwen4-vk runtime pack from the fetched official safetensors:
#   scripts/fetch-qwen4-vk.sh   ->  models/Qwen4-35B-A3B-FP8 + .../Dflash2
#   scripts/pack-qwen4-vk.sh    ->  models/qwen4-nvfp4-bf16  (what ./qwen4-vk.nix starts)
#
# Four upstream steps, in order (all from the pinned .#qwen4-vk package):
#   pack_weights.py     NVFP4 MoE (group-16) + BF16 dense/engram/embed + meta.json
#   repack_dense_fp8.py dense_bf16.bin -> dense_fp8.bin (per-row E4M3FN + scales)
#   pack_mtp.py         official 1-layer MTP head -> mtp.bin + mtp_meta.json
#   pack_dflash2.py     RadixArk DFlash2 -> dflash2_{gpu,cb_cpu}.bin + meta
# The engine's `auto` spec-drafter prefers DFlash2 (spec-k default 4 = the
# 147.4 tok/s benchmark) and falls back to MTP; both files stay in the pack.
#
# The two scripts without argparse read $QWEN4_VK_MODELS (the derivation's
# patch over their hardcoded /home/sri/... paths). ~2 min upstream, a few
# minutes here with torch import on first run. Requires the pack python env
# (.#qwen4-vk-python: torch, safetensors, numpy, tokenizers, huggingface_hub).
#
# Usage:
#   scripts/pack-qwen4-vk.sh           # pack what is fetched (refuses if not)
#   scripts/pack-qwen4-vk.sh --check   # verify the output artifacts, no work
set -euo pipefail

MODELS=/models-nvme/qwen4-vk/models
OUT="$MODELS/qwen4-nvfp4-bf16"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

# name -> min bytes (the artifacts ./qwen4-vk.nix's ConditionPathExists and
# the engine itself require; sizes from the upstream README's memory table)
declare -A ARTIFACTS=(
  [meta.json]="1000"
  [tokenizer.json]="13305274"
  [encoding_qwen4.py]="32745"
  [embed_bf16.bin]="1000000000"        # 0.95 GiB
  [engram_fp8.bin]="20000000000"       # 20.5 GiB, CPU-mmap
  [dense_fp8.bin]="2000000000"         # 2.21 GiB
  [moe_nvfp4.bin]="17000000000"        # 16.88 GiB
  [mtp.bin]="400000000"                 # 0.474 GiB measured (1-layer head, FP8)
  [mtp_meta.json]="100"
  [dflash2_gpu.bin]="250000000"         # 255.8 MiB measured (per-row FP8, 5 layers)
  [dflash2_cb_cpu.bin]="200000000"     # 244 MiB codebooks
  [dflash2_meta.json]="1000"
)

check() {
  local rc=0
  for f in $(printf '%s\n' "${!ARTIFACTS[@]}" | sort); do
    local want="${ARTIFACTS[$f]}"
    if [ -f "$OUT/$f" ] && [ "$(stat -c %s "$OUT/$f")" -ge "$want" ]; then
      echo "OK   $f"
    else
      echo "MISS $f (need >= $want bytes)"
      rc=1
    fi
  done
  return $rc
}

case "${1:-}" in
  --check) check; exit $? ;;
  -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
  "") ;;
  *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
esac

# The fetched sources must be complete before packing (never pack a
# half-downloaded shard set).
"$REPO/scripts/fetch-qwen4-vk.sh" --check

PKG=$(nix build --no-link --print-out-paths "$REPO#qwen4-vk")
PY=$(nix build --no-link --print-out-paths "$REPO#qwen4-vk-python")
export QWEN4_VK_MODELS="$MODELS"
PYBIN="$PY/bin/python3"
SRC="$PKG/share/qwen4-vk"

mkdir -p "$OUT"
echo "== pack_weights (NVFP4 MoE + BF16 dense/engram/embed) =="
"$PYBIN" "$SRC/pack_weights.py" --src "$MODELS/Qwen4-35B-A3B-FP8" --dst "$OUT" --threads "$(nproc)"
echo "== repack_dense_fp8 (per-row FP8 dense + lm_head) =="
"$PYBIN" "$SRC/repack_dense_fp8.py"
echo "== pack_mtp (official 1-layer MTP head) =="
"$PYBIN" "$SRC/pack_mtp.py"
echo "== pack_dflash2 (RadixArk DFlash2 drafter) =="
"$PYBIN" "$SRC/pack_dflash2.py" --src "$MODELS/Qwen4-35B-A3B-Dflash2" --out-dir "$OUT"

check
echo "PACK_QWEN4_VK_DONE"
