#!/usr/bin/env bash
# The Looped Qwen3.8-Flash-Next adapters (lane hosts/zen3-nixos/ai/strata.nix
# models.qwen38-looped, engine hosts/zen3-nixos/ai/strata-looped-package.nix).
#
# Two MIT-licensed recurrent-depth checkpoints, each a 268 MB FP32 overlay
# (70.2M params on top of the frozen Flash-Next) plus the sibling .json the
# engine reads for core_start/core_end/t_max/lora_alpha (the loop args
# themselves — --loop-passes etc — are the lane's, see ./strata.nix):
#
#   sliderforthewin/…/ckpt_final.safetensors  the MERGED v3.1 adapter
#       (sliderforthewin + jasontitus's loopedqwen). This is what the lane
#       RUNS: measured faster than the original on the reference Strix Halo
#       run (51.3 vs 48.2 tok/s, T=2, same flags, same base). Its size+sha
#       are that repo's OWN SHA256SUMS at the pinned commit.
#   alesha-pro/…/ckpt_final.safetensors  the original GSPO-RLVR-trained
#       adapter (the engine the vLLM plugin + upstream PR #7673 evaluate).
#       Kept beside it for adapter A/B: point --loop-adapter at
#       /models-nvme/looped-flash-next/alesha-pro/ and restart the unit.
#
# Pins are HF COMMITS, not branches — like every other fetch here, a later
# upload to either repository must never change what an install pulls. The
# engine version these need is the fork (strata-looped-package.nix); both
# checkpoints are the same v3-format ckpt (the Halo box swapped one line
# between them), and both are T=2-evaluated by their authors.
#
# Idempotent, resumable (wget -c), re-verified; --check verifies only.
set -euo pipefail

OUT=/models-nvme/looped-flash-next
SLIDER="https://huggingface.co/sliderforthewin/Looped-Qwen3.8-Flash-Next/resolve/e494c4da2b1461e128e3034f1a006148dbd50d9f"
ALESHA="https://huggingface.co/alesha-pro/Looped-Qwen3.8-Flash-Next/resolve/6dd1db3e9e66ae80e29cfc816f604cc0960e0cec"

# dest name -> "bytes sha256|none url"
FILES=(
  "sliderforthewin/ckpt_final.safetensors|280990760|43d88b48fac6721978301cb424fdf7fffc5617653df03fd211b2a4fa467aca81|$SLIDER/ckpt_final.safetensors"
  "sliderforthewin/ckpt_final.json|920|b456965c35dcf15d9330eb2aafbd81dbe297bd7e0803e3c0b5e1231e9c89282e|$SLIDER/ckpt_final.json"
  # alesha-pro publishes no SHA256SUMS; the shas are OUR pin — computed from
  # the commit-resolved fetch of 2026-12-03 (never a floating "none"), sizes
  # from the HF API.
  "alesha-pro/ckpt_final.safetensors|280990961|021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602|$ALESHA/ckpt_final.safetensors"
  "alesha-pro/ckpt_final.json|839|18abd13b055cfa771783d9141380b9f27cd800b1da2613f620a1fd86eacaf8b7|$ALESHA/ckpt_final.json"
)

CHECK=0
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    *) echo "unknown option: $a (want --check)" >&2; exit 2 ;;
  esac
done

verify() { # path bytes sha
  local p=$1 want=$2 sha=$3 have sz
  sz=$(stat -c %s "$p" 2>/dev/null || echo 0)
  [ "$sz" = "$want" ] || { echo "  size $sz != $want"; return 1; }
  [ "$sha" = none ] && { echo "  sha256(none-pinned) $(sha256sum "$p" | cut -d' ' -f1)"; return 0; }
  have=$(sha256sum "$p" | cut -d' ' -f1)
  [ "$have" = "$sha" ] || { echo "  sha256 $have != $sha"; return 1; }
  return 0
}

rc=0
for spec in "${FILES[@]}"; do
  IFS='|' read -r name bytes sha url <<<"$spec"
  p="$OUT/$name"
  mkdir -p "$(dirname "$p")"
  if verify "$p" "$bytes" "$sha" 2>/dev/null; then
    echo "ok      $name ($bytes B)"
    continue
  fi
  if [ "$CHECK" = 1 ]; then
    echo "MISSING $name (expected $bytes B)" >&2
    rc=1
    continue
  fi
  echo "fetch   $name <- $url"
  wget -c -q --show-progress -O "$p.part" "$url"
  # a resumed .part may predate a pin change; verify, then move.
  mv "$p.part" "$p"
  if verify "$p" "$bytes" "$sha"; then
    echo "ok      $name ($bytes B)"
  else
    echo "FAILED  $name: size/sha mismatch (left in place for inspection)" >&2
    rc=1
  fi
done
exit $rc
