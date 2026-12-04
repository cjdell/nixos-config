#!/usr/bin/env bash
# Prepare the Qwen4-35B-A3B model data for Strata's q4_lite engine
# (zen3-nixos) — the counterpart of scripts/repack-strata-udiq4xs-v31.sh for
# the Flash-Next packs, following PR Niko1221/Strata#7774's docs/QWEN4_35B.md
# recipe exactly. Four artifacts, in order:
#
#   1. TRUNK VIEW (~23 GB): tools/qwen4_split_gguf.py rewrites shard 1 as a
#      40-block qwen4exp file — block_count/nextn_predict_layers/
#      compress_ratios/recurrent_layers cut to the trunk, and the merged
#      tensors (attn_qkv_gate, ssm_beta_alpha, hc_*_down_inject) split along
#      the output dimension in llama.cpp's order. A quantized row is
#      self-contained, so the parts are byte-exact slices: no re-quantization.
#      blk.40 (the in-file MTP tail) is dropped — the drafter is the sidecar.
#   2. PACK: tools/iq_pack.py --compat-bf16 reads the trunk view (and only
#      it — the split refuses merged names) and writes index + dense tensors
#      + tokenizer. --compat-bf16 because the UD file stores its hyper-
#      connection / SSM control tensors in quantized rows and the engine
#      wants them BF16 (same rule as the UD Flash-Next packs).
#   3. PROFILE: tools/make_profile.py --no-base --n-layer 40 --n-expert 256
#      writes the uniform 40x256 expert ranking the run line passes to
#      --expert-profile. NOT the main lane's 48x512 expert-profile.bin —
#      --n-layer exists exactly for this shape (the PR added it).
#   4. MTP RUNTIME: tools/mtp_qwen4_rt.py converts the published
#      MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf sidecar (41-block, nextn.hc_* layout)
#      into the core/mtp.cpp drafter runtime: eh_proj split into
#      fc_embedding/fc_hidden, hc down+inject split, hc_head -> mixer,
#      native Q8_0 experts. That directory is what --mtp names (the shared
#      /home/cjdell/Strata/mtp/rt is the Flash-Next 48-layer runtime and
#      must NOT be reused here).
#
# STRATA_GGUF_PY must be the gguf-py of the pinned llama.cpp rev (the same
# 3cf03257 checkout the Flash-Next repacks use — see the qwen36 repack header
# for the why). PY needs numpy + pyyaml + regex (iq_pack imports pyyaml via
# gguf-py). All four tools come from the SAME package as the engine
# (nix build .#strata-q4) so the pack layout, the splitter's metadata cut and
# the runtime format cannot drift from what the binary reads.
#
# Idempotent: every step skips a complete existing output; --check verifies
# inputs + artifacts without writing. Nothing here deletes anything.
#
# Usage:
#   scripts/repack-strata-qwen4-35b-a3b.sh --check   # verify inputs + artifacts
#   scripts/repack-strata-qwen4-35b-a3b.sh           # run the four steps
#   scripts/repack-strata-qwen4-35b-a3b.sh --force   # re-run every step
set -euo pipefail

FLAKE=/home/cjdell/nixos-config
GGUF_DIR=/models-nvme/Qwen4-35B-A3B-UD-Q4_K_XL-GGUF
PACK=/models-nvme/Strata/pack/qwen4-35b-a3b
SHARD1=$GGUF_DIR/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf
TRUNK=$GGUF_DIR/qwen4-35b-a3b-trunk40.gguf
MTP_SRC=$GGUF_DIR/mtp-Qwen4-35B-A3B-Q8_0.gguf
MTP_RT=$PACK/mtp/rt
PROFILE=$PACK/expert-profile.bin
# The llama.cpp rev every Strata 0.2.x pins (setup.py LLAMA_CPP_COMMIT) for
# the gguf-py block layouts: the same rev + hash the Flash-Next repacks use.
LLAMA_REV=3cf03257f219afbe7334045ff7c6a06ac68c627d
LLAMA_HASH=sha256-SRGoXa+4ACBCB3eaG9XFYhMN1i0FyPEy9Rrer+dFGYI=

force=0
check_only=0
for a in "$@"; do
  case "$a" in
    --check) check_only=1 ;;
    --force) force=1 ;;
    -h|--help) sed -n '2,39p' "$0"; exit 0 ;;
    *) echo "unknown argument: $a (see --help)" >&2; exit 2 ;;
  esac
done

# Inputs first: a trunk view from a truncated shard is a trunk view of nothing.
"$FLAKE/scripts/fetch-strata-qwen4-35b-a3b.sh" --check || exit 1

have() { [ -s "$1" ] || [ -d "$1" ]; }
if [ "$check_only" -eq 1 ]; then
  rc=0
  for p in "$TRUNK" "$PACK/index.txt" "$PACK/tokenizer/vocab.json" "$PROFILE" "$MTP_RT"; do
    if have "$p"; then echo "OK   $p"; else echo "MISS $p (run the repack)"; rc=1; fi
  done
  exit "$rc"
fi

STRATA=$(nix build --no-link --print-out-paths "$FLAKE#strata-q4")
TOOLS=$STRATA/share/strata/tools
PY=$(nix build --no-link --print-out-paths --impure --expr \
  "let f = builtins.getFlake \"$FLAKE\"; p = f.inputs.nixpkgs.legacyPackages.x86_64-linux; in \
   p.python3.withPackages (ps: [ ps.numpy ps.pyyaml ps.regex ])")/bin/python3
GGUF_PY=$(nix build --no-link --print-out-paths --impure --expr \
  "let f = builtins.getFlake \"$FLAKE\"; p = f.inputs.nixpkgs.legacyPackages.x86_64-linux; in \
   p.fetchFromGitHub { owner=\"ggml-org\"; repo=\"llama.cpp\"; \
     rev=\"$LLAMA_REV\"; hash=\"$LLAMA_HASH\"; }")/gguf-py
export STRATA_GGUF_PY=$GGUF_PY

echo "engine:   $STRATA"
echo "python:   $PY"
echo "gguf-py:  $GGUF_PY"
mkdir -p "$PACK"

# 1. trunk view (the only step that reads all 24.7 GB of shard 1)
if [ "$force" -eq 0 ] && have "$TRUNK"; then
  echo "SKIP $TRUNK (exists)"
else
  echo "SPLIT $SHARD1 -> $TRUNK (~23 GB write)"
  "$PY" "$TOOLS/qwen4_split_gguf.py" --gguf "$SHARD1" --out "$TRUNK"
fi

# 2. pack (dense BF16 + index + tokenizer); reads the trunk view, never shard 1
if [ "$force" -eq 0 ] && have "$PACK/index.txt"; then
  echo "SKIP $PACK (exists)"
else
  echo "PACK  $TRUNK -> $PACK"
  "$PY" "$TOOLS/iq_pack.py" --gguf "$TRUNK" --out "$PACK" --compat-bf16
fi

# 3. the q4_lite expert profile: uniform 40 layers x 256 experts ranking
if [ "$force" -eq 0 ] && have "$PROFILE"; then
  echo "SKIP $PROFILE (exists)"
else
  echo "PROFILE -> $PROFILE (--no-base --n-layer 40 --n-expert 256)"
  "$PY" "$TOOLS/make_profile.py" --no-base --n-layer 40 --n-expert 256 --out "$PROFILE"
fi

# 4. MTP drafter runtime from the published sidecar
if [ "$force" -eq 0 ] && have "$MTP_RT"; then
  echo "SKIP $MTP_RT (exists)"
else
  echo "MTP   $MTP_SRC -> $MTP_RT"
  "$PY" "$TOOLS/mtp_qwen4_rt.py" --gguf "$MTP_SRC" --out "$MTP_RT"
fi

echo "done: $TRUNK, $PACK, $PROFILE, $MTP_RT"
echo "next: sudo nixos-rebuild switch --flake . # zen3-nixos — then name"
echo "      qwen4-35b-a3b-ud-q4_k_xl in a request to :8080 to swap to it."
