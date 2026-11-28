#!/usr/bin/env bash
# Companion files for running Inkling-2-Mini ON STRATA (lane
# hosts/zen3-nixos/ai/inkling.nix, package strata-inkling-package.nix).
#
# 2026-11-28: repinned for Strata 0.2.23 (inkling engine 0.1.70), from the
# pins in that tag's terminal/strata_control/inkling_family.py. What moved:
#
#   * The pack base is now a PINNED HUGGING FACE COMMIT
#     (strata-engine/Inkling-2-Mini-Strata@5623ceb4, 2026-11-26 19:24 UTC,
#     "owner-approved uploads"), not main — like every other pin here, so a
#     later upload to the repository never changes what an install fetches.
#   * SQ-20 became SQv2-20 (Inkling-2-Mini-SQv2-20.strata): the same pack
#     re-laid-out 16 KiB-aligned. The old Inkling-2-Mini-SQ-20.strata (v1,
#     19,346,685,952 B) is LEGACY: 0.2.23 still reads it, setup just shows
#     "update available". Delete it yourself once --check passes on v2.
#   * Vision became Inkling-2-Mini-Vision-v2.strata (same weights, 16 KiB
#     layout; v1 is legacy the same way).
#   * DSpark is GONE as a drafter (owner decision 2026-11-26: "DFlash 2 is
#     the only drafter"). The engine drafts from a file named
#     dflash2.safetensors BESIDE the model, auto-discovered by serve
#     (inkling_family.dflash2_sidecar); without it the model runs with no
#     drafter. What lands here is Strata's own PRE-QUANTIZED copy
#     (strata-engine/Inkling-2-Mini-DFlash2@04ecd36, the "mix" variant:
#     attention Q8_ROW, FF SF4; 551,600,700 B vs the original 989,975,616 B
#     BF16 at incoai/Inkling-2-Mini-DFlash2@4f9088ea; acceptance within ~2 %
#     per phaseA-tests/rel0223/dflash2/RESULTS.md) — either file is accepted
#     under the sidecar name, we fetch the smaller one.
#   * Therefore mtp.safetensors (Thinking Machines BF16) and
#     dspark-Inkling-2-Mini-Q8_0.gguf (Unsloth pre-re-upload commit 800c946d)
#     are NO LONGER FETCHED. They are recognised-but-legacy (DRAFTER_FILES /
#     UNSLOTH_GGUF_FILES pins); an old run config passing --dspark still
#     starts, serve translates it. Leave them on disk or delete — nothing
#     on the 0.2.23 lane reads either.
#
# Unchanged: tokenizer.json + chat_template.jinja (serve's chat dialect; the
# unit's ExecStartPre turns them into tokenizer/vocab.json once via the
# package's tools/inkling_tokenizer.py), SQ-15, SQ-10.
#
# --sqv2 / --sq15 / --sq10 (opt-in) fetch Strata's native .strata v1.1 packs:
#   SQv2-20 (19.37 GB) bit-exact lossless SF4+MX8 (0.00000 KL, 100 % top-1) —
#              the quality pick for this 32 GiB card and what inkling.nix
#              runs.
#   SQ-15 (14.35 GB)  flagship quality (beats UD-Q4_K_XL); SQ-10 (10.47 GB)
#              what upstream's own R9700 speed table was measured with.
# The Unsloth GGUF path needs NO extra download (file already on disk, and
# 0.2.23 accepts both re-uploaded layouts).
#
# Pins are the exact (bytes, sha256) tables in Strata's
# terminal/strata_control/inkling_family.py (v0.2.23) + the HF LFS oids.
# Idempotent, resumable (wget -c), re-verified; --check verifies only.
#
# Usage:
#   scripts/fetch-inkling-strata.sh              # the four 0.2.23 companions
#   scripts/fetch-inkling-strata.sh --sqv2       # ... plus SQv2-20 (19.37 GB)
#   scripts/fetch-inkling-strata.sh --sq15       # ... plus SQ-15 (14.35 GB)
#   scripts/fetch-inkling-strata.sh --sq10       # ... plus SQ-10 (10.47 GB)
#   scripts/fetch-inkling-strata.sh --check      # verify on disk, no network
set -euo pipefail

OUT=/home/cjdell/Models/Inkling-2-Mini-GGUF
PACK_BASE="https://huggingface.co/strata-engine/Inkling-2-Mini-Strata/resolve/5623ceb47d7a01db827460ce1c23e7818a75661b"
DFLASH2_BASE="https://huggingface.co/strata-engine/Inkling-2-Mini-DFlash2/resolve/04ecd36faef74e696f0a7b6b3c119264442a6234"

# dest name -> "bytes sha256|none url"
FILES=(
  "tokenizer.json|26178678|7f332727f9a3f093dd452a39cc978e6757627e5dad1b0673aa4e75174f236dd6|$PACK_BASE/tokenizer.json"
  "chat_template.jinja|6868|none|$PACK_BASE/chat_template.jinja"
  "Inkling-2-Mini-Vision-v2.strata|636551168|34a176505276729b58744fc9ee40a5005bbff9a590d8e1f7dbe82baf33ef07d5|$PACK_BASE/Inkling-2-Mini-Vision-v2.strata"
  "dflash2.safetensors|551600700|cf7dbb08560dfd99544af0cdbab2915406fc571f516b19aff0fe113b9458d387|$DFLASH2_BASE/Inkling-2-Mini-DFlash2-mix.safetensors"
)
EXTRA=()
CHECK=0
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    --sqv2) EXTRA+=("Inkling-2-Mini-SQv2-20.strata|19374768128|429671f8eb5b50e593856e6eb82ebb7da9d1f07e99b553438b196f72cc86a6d6|$PACK_BASE/Inkling-2-Mini-SQv2-20.strata") ;;
    --sq15) EXTRA+=("Inkling-2-Mini-SQ-15.strata|14348316672|2ea32eed533afba257e2cbee7b073dc2c3da80fe55d1d2d794779b5498e30737|$PACK_BASE/Inkling-2-Mini-SQ-15.strata") ;;
    --sq10) EXTRA+=("Inkling-2-Mini-SQ-10.strata|10471526400|ac4d452ad03e4930abd9d46f9c5eec22b2f75a1da45a1e49bd24ccd58b065934|$PACK_BASE/Inkling-2-Mini-SQ-10.strata") ;;
    *) echo "unknown option: $a (want --sqv2, --sq15, --sq10, --check)" >&2; exit 2 ;;
  esac
done
FILES+=("${EXTRA[@]}")

verify() { # path bytes sha
  local p=$1 want=$2 sha=$3 have sz
  sz=$(stat -c %s "$p" 2>/dev/null || echo 0)
  [ "$sz" = "$want" ] || { echo "  size $sz != $want"; return 1; }
  [ "$sha" = none ] && return 0
  have=$(sha256sum "$p" | cut -d' ' -f1)
  [ "$have" = "$sha" ] || { echo "  sha256 $have != $sha"; return 1; }
  return 0
}

mkdir -p "$OUT"
rc=0
for spec in "${FILES[@]}"; do
  IFS='|' read -r name bytes sha url <<<"$spec"
  p="$OUT/$name"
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
