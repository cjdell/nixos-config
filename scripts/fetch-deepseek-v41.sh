#!/usr/bin/env bash
# Files for running DeepSeek-V4.1-Flash-1017 on Strata's dsv41 engine (lane
# hosts/zen3-nixos/ai/deepseek.nix, package strata-dsv41-package.nix, docs
# docs/deepseek-v41.md).
#
# WHY A DIFFERENT DISK: the working set is 248.5 GiB of weights + a 103 GiB
# Engram conditional-memory table the engine deliberately keeps OFF VRAM and
# reads at RANDOM during prompt processing. That is the whole reason this lane
# lives on /models-nvme (the CT1000P3SSD8, ext4 label models-nvme) instead of
# /home, which is 94 % full, and instead of the boot SSD, whose ~1.1 GiB/s
# random read has to be shared with /nix/store. See docs/deepseek-v41.md.
#
# WHY THESE FILES: ISTA-DASLab's GSQ-RCO "2.00 bpw" IQ2_XS set is the exact
# file list the published AMD numbers ran on (shard sizes match the
# llama.cpp-side report byte-for-byte): 144.6 GiB model + 102.96 GiB Engram
# IQ4_NL + the F16 mmproj for image input. The "-of-00006" name is a naming
# artifact: the repository ships FIVE IQ2_XS shards, not six.
#
# The Engram is the size decision, and Project Maya's docs set it: the table is
# "189 GB at FP8 (94.5 GB for the half-precision table set)", and "a machine
# with less than about 128 GB of RAM uses the half set". IQ4_NL at 103 GiB IS
# that size class, so this set is the ~90 GB-RAM choice, not a compromise — the
# rows this machine is compared against are 89 GB + S24 at 33 tok/s (2x RX 9070)
# and 64 GB + S24 at 44.1 tok/s (2x R9700), both half-Engram.
#
# Pinned to the HF commit 65d53bc8be65123e255ff02f3ded958b6dbf54fd (2026-10-28),
# not main, like every other fetcher here, so a later upload never changes what
# an install pulls.
#
# NOTE ON sha256: the ISTA repository is Xet-hosted, so the HF API returns no
# LFS oid for its blobs and we cannot pin a content hash we did not compute.
# Pins there are exact BYTE COUNTS, and the post-download verify re-reads the
# file. Once a full --check passes, record the computed shas in SHAS_SEEN (a
# later revision can promote them to real pins):
#   scripts/fetch-deepseek-v41.sh --sha256
# The --tools (GitHub) and --drafter (Maya's HF repo, plain LFS) files DO have
# real sha256 pins: the former from the pinned commit, the latter from the LFS
# oid the API publishes.
#
# Idempotent, resumable (wget -c), re-verified; --check verifies only.
# Progress is NOT printed (this runs for hours under nohup into a log); poll
# with `du -sh /models-nvme/deepseek-v41` or grep the log for the ok lines.
#
# Usage:
#   scripts/fetch-deepseek-v41.sh              # the 248.5 GiB working set
#   scripts/fetch-deepseek-v41.sh --check      # verify on disk, no network
#   scripts/fetch-deepseek-v41.sh --sha256     # print computed shas
#   scripts/fetch-deepseek-v41.sh --engram     # Engram table only (103 GiB)
#   scripts/fetch-deepseek-v41.sh --tools      # Maya's packer -> /models-nvme/tools
#   scripts/fetch-deepseek-v41.sh --drafter    # DSpark -> /models-nvme/dspark
#   scripts/fetch-deepseek-v41.sh --tools --drafter --extras-only
#                               # the two above WITHOUT re-entering the model set
#
# --extras-only matters more than it looks: two runs of this script download the
# SAME resumable .part files, and wget -c from two processes on one file writes
# it twice at overlapping offsets — a blob of the right size and the wrong bytes,
# which the byte-count pin here cannot see. Never run a second copy of the model
# set beside the first; use --extras-only (learned live, 2026-12-01: the 13 GB
# Engram .part had to be thrown away for exactly this).
set -euo pipefail

OUT=/models-nvme/deepseek-v41
BASE="https://huggingface.co/ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/resolve/65d53bc8be65123e255ff02f3ded958b6dbf54fd"

# dest name -> "bytes sha256|none url"
FILES=(
  "DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00001-of-00006.gguf|5780704|none|$BASE/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00001-of-00006.gguf"
  "DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00002-of-00006.gguf|39581533600|none|$BASE/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00002-of-00006.gguf"
  "DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00003-of-00006.gguf|39417972640|none|$BASE/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00003-of-00006.gguf"
  "DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00004-of-00006.gguf|39079187648|none|$BASE/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00004-of-00006.gguf"
  "DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00005-of-00006.gguf|37141423776|none|$BASE/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-00005-of-00006.gguf"
  "DeepSeek-V4.1-Flash-Engram-IQ4_NL.gguf|110595290816|none|$BASE/DeepSeek-V4.1-Flash-Engram-IQ4_NL.gguf"
  "mmproj-DeepSeek-V4.1-Flash-1017-BF16.gguf|972208096|none|$BASE/mmproj-DeepSeek-V4.1-Flash-1017-BF16.gguf"
  "exp_probs_b_vl.f32|61440|none|$BASE/exp_probs_b_vl.f32"
  "chat_template.jinja|18509|none|$BASE/chat_template.jinja"
)

# The packer, from Project Maya (MIT) at one commit, sha256 of each file AT that
# commit — so a later upstream change to how the pack is built cannot move what
# this lane runs underneath it. scripts/pack-deepseek-v41.sh re-verifies these
# same hashes before it indexes anything.
MAYA_COMMIT=c9f5560142fca4cc6d97acf1a44bd89cd0727d3b
MAYA_RAW="https://raw.githubusercontent.com/mw00/project-maya/$MAYA_COMMIT/tools"
TOOLS_OUT=/models-nvme/tools
TOOLS=(
  "$TOOLS_OUT/ds4/pack_gguf.py|37457|f45c5c16cbd59d5aa1ad5b22d07f082818d4d806cfa9254b66bc173d9a458859|$MAYA_RAW/ds4/pack_gguf.py"
  "$TOOLS_OUT/ds4/engram_hash.py|5948|764106d9c4c48c0a16f2357903806872333775bda374690a21e08bb5430ecba4|$MAYA_RAW/ds4/engram_hash.py"
  "$TOOLS_OUT/strata_tokenizer.py|28002|c2ea4639846c43c0f6bb4efec3cee25d892fec4bceb46aedc084bf3240524f47|$MAYA_RAW/strata_tokenizer.py"
)

# The DSpark drafter, from Maya's own model repo (plain LFS: the sha256 below is
# the oid the HF API publishes, i.e. upstream-attested). 7.97 GB; dspark.json is
# what pack_gguf.py --drafter takes, and its geometry (block 5, noise token
# 128799, markov rank 256) is the drafter's contract with the engine.
# dspark-xs.bin (3.40 GB) / dspark-xs2.bin (4.25 GB, experts IQ2_XXS + dense
# Q8_0) are the smaller variants, in the same folder: if VRAM gets tight, fetch
# one and point deepseek.nix's `drafter` at its json — that is the whole change.
MAYA_HF="https://huggingface.co/peasantsmith/DeepSeek-V4.1-Flash-1017-Maya-GGUF/resolve/928ffcc3b0497f1d2f356d87ed17a1b8641bd382"
DRAFTER_OUT=/models-nvme/dspark
DRAFTERS=(
  "$DRAFTER_OUT/dspark.json|96965|639c3144bca8cfe4db59057047dca40411f0cc732796e2a9321feb98fee2295f|$MAYA_HF/dspark/dspark.json"
  "$DRAFTER_OUT/dspark.bin|7967616768|42df65159f980a9189d80597e42b30012c7b10e0dd385a47051f3b2fd659bb7b|$MAYA_HF/dspark/dspark.bin"
)

CHECK=0
SHAS=0
SKIP_MODEL=0
ONLY=()
RUN_TOOLS=0
RUN_DRAFTER=0
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    --sha256) SHAS=1 ;;
    --engram) ONLY+=("DeepSeek-V4.1-Flash-Engram-IQ4_NL.gguf") ;;
    --tools) RUN_TOOLS=1 ;;
    --drafter) RUN_DRAFTER=1 ;;
    --extras-only) SKIP_MODEL=1 ;;
    *)
      echo "unknown option: $a (want --check, --sha256, --engram, --tools, --drafter, --extras-only)" >&2
      exit 2
      ;;
  esac
done

verify() { # path bytes sha
  local p=$1 want=$2 sha=$3 have sz
  sz=$(stat -c %s "$p" 2>/dev/null || echo 0)
  [ "$sz" = "$want" ] || {
    echo "  size $sz != $want"
    return 1
  }
  [ "$sha" = none ] && return 0
  have=$(sha256sum "$p" | cut -d' ' -f1)
  [ "$have" = "$sha" ] || {
    echo "  sha256 $have != $sha"
    return 1
  }
  return 0
}

selected() { # honour --engram (opt-in subset)
  local name=$1
  [ ${#ONLY[@]} -eq 0 ] && return 0
  local o
  for o in "${ONLY[@]}"; do
    [ "$o" = "$name" ] && return 0
  done
  return 1
}

# One set: entries are "dest bytes sha url" where dest is an ABSOLUTE path, so
# the tools/ and dspark/ sets share the loop with the model set.
fetch_set() { # outdir label set...
  local label=$1
  shift
  local set=("$@")
  local spec name bytes sha url p
  for spec in "${set[@]}"; do
    IFS='|' read -r name bytes sha url <<<"$spec"
    p=$name
    mkdir -p "$(dirname "$p")"
    if [ "$SHAS" = 1 ]; then
      [ -f "$p" ] && {
        printf '%s  %s\n' "$(sha256sum "$p" | cut -d' ' -f1)" "$p"
      } || echo "  absent $p" >&2
      continue
    fi
    if verify "$p" "$bytes" "$sha" 2>/dev/null; then
      echo "ok      $p ($bytes B)"
      continue
    fi
    if [ "$CHECK" = 1 ]; then
      echo "MISSING $label $p (expected $bytes B)" >&2
      rc=1
      continue
    fi
    echo "fetch   $p <- $url"
    wget -c -q --tries=20 --timeout=90 --retry-connrefused -O "$p.part" "$url"
    # a resumed .part may predate a pin change; verify, then move.
    mv "$p.part" "$p"
    if verify "$p" "$bytes" "$sha"; then
      echo "ok      $p ($bytes B)"
    else
      echo "FAILED  $p: size/sha mismatch (left in place for inspection)" >&2
      rc=1
    fi
  done
}

rc=0
# --extras-only: skip the model set entirely (see the header: two resumers on one
# .part is a corrupt file of the right size).
[ "$SKIP_MODEL" = 1 ] && FILES=()
for spec in "${FILES[@]}"; do
  IFS='|' read -r name bytes sha url <<<"$spec"
  selected "$name" || continue
  p="$OUT/$name"
  if [ "$SHAS" = 1 ]; then
    [ -f "$p" ] && {
      printf '%s  %s\n' "$(sha256sum "$p" | cut -d' ' -f1)" "$name"
    } || echo "  absent $name" >&2
    continue
  fi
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
  wget -c -q --tries=20 --timeout=90 --retry-connrefused -O "$p.part" "$url"
  # a resumed .part may predate a pin change; verify, then move.
  mv "$p.part" "$p"
  if verify "$p" "$bytes" "$sha"; then
    echo "ok      $name ($bytes B)"
  else
    echo "FAILED  $name: size/sha mismatch (left in place for inspection)" >&2
    rc=1
  fi
done

# --tools / --drafter are opt-in and cheap next to the 248 GiB, so the long pull
# stays one command and these run (or --check) beside it.
[ "$RUN_TOOLS" = 1 ] && fetch_set tools "${TOOLS[@]}"
[ "$RUN_DRAFTER" = 1 ] && fetch_set drafter "${DRAFTERS[@]}"
exit $rc
