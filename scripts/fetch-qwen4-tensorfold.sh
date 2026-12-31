#!/usr/bin/env bash
# Fetch the public Apache-2.0 EXL3 checkpoint used by qwen4-tensorfold.nix.
# Pins are the upstream recipe's r9700/pins.json at d2c71fae (2026-12-17).
# The DFlash2 drafter is deliberately not downloaded here: the lane reuses the
# already-present /models-nvme/qwen4-vk/models/Qwen4-35B-A3B-Dflash2 directory.
#
# Usage:
#   scripts/fetch-qwen4-tensorfold.sh          # fetch + verify (4.36 bpw lane)
#   scripts/fetch-qwen4-tensorfold.sh --check  # verify only, no network
#   scripts/fetch-qwen4-tensorfold.sh --int8   # INT8 lane checkpoint + its two local files
#   MODEL_DIR=/path scripts/fetch-qwen4-tensorfold.sh [--int8] [--check]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PINS="$ROOT/hosts/zen3-nixos/ai/qwen4-tensorfold-pins.json"
INT8=0
CHECK_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --int8) INT8=1; shift ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ "$INT8" = 1 ]; then
  CK=checkpoint_int8
  OUT=${MODEL_DIR:-/home/cjdell/Models/Qwen4-TensorFold-INT8}
  # The INT8 repo ships no PLE ngram table; hard-link the 4.36 lane's pinned
  # copy (identical PLE geometry, unquantized source data, zero extra disk).
  # Override the source with MODEL_DIR_436.
  SRC436=${MODEL_DIR_436:-/home/cjdell/Models/Qwen4-TensorFold}
else
  CK=checkpoint
  OUT=${MODEL_DIR:-/home/cjdell/Models/Qwen4-TensorFold}
fi

PYTHON=${PYTHON:-}
if [ -z "$PYTHON" ]; then PYTHON=$(command -v python3 || true); fi
if [ -z "$PYTHON" ]; then PYTHON=/home/cjdell/.nix-profile/bin/python3; fi

repo=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]]["repo"])' "$PINS" "$CK")
rev=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]]["revision"])' "$PINS" "$CK")
total=$("$PYTHON" -c 'import json,sys; p=json.load(open(sys.argv[1]))[sys.argv[2]]; print(sum(v[0] for v in p["files"].values()))' "$PINS" "$CK")
files() {
  "$PYTHON" -c 'import json,sys; p=json.load(open(sys.argv[1]))[sys.argv[2]]; [print(k, v[0], v[1]) for k,v in p["files"].items()]' "$PINS" "$CK"
}

# The INT8 repo ships neither the PLE ngram table nor a root chat template,
# and the engine requires both (tables_bf16.zig loads ngram_embedding.safetensors
# unless --policy ple_table=q8; the chat-template fallback chain wants a root
# chat_template.jinja). The table is byte-identical across the two checkpoints,
# so hard-link the 4.36 lane's pinned copy; the template is a copy of the INT8
# repo's own tokenizer-compat/chat_template.jinja. In check mode neither is
# created; the 41 GiB table is verified by inode equality against the pinned
# source instead of a re-hash.
local_additions() {
  local rc=0
  local ng_src="$SRC436/ngram_embedding.safetensors"
  local ng_dst="$OUT/ngram_embedding.safetensors"
  local ng_size tpl tpl_src tpl_sha
  ng_size=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["local_additions_int8"]["files"]["ngram_embedding.safetensors"]["size"])' "$PINS")
  tpl_sha=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["local_additions_int8"]["files"]["chat_template.jinja"]["sha256"])' "$PINS")

  if [ ! -f "$ng_dst" ]; then
    if [ "$CHECK_ONLY" = 1 ] || [ ! -f "$ng_src" ]; then
      echo "MISS ngram_embedding.safetensors (needs a hard link from $ng_src; fetch the 4.36 checkpoint first or set MODEL_DIR_436)" >&2
      rc=1
    else
      ln "$ng_src" "$ng_dst" && echo "LINK ngram_embedding.safetensors (hard link from the 4.36 lane)"
    fi
  fi
  if [ -f "$ng_dst" ]; then
    if [ "$(stat -c %s "$ng_dst")" = "$ng_size" ] && [ -f "$ng_src" ] && [ "$(stat -c %i "$ng_dst")" = "$(stat -c %i "$ng_src")" ]; then
      echo "OK   ngram_embedding.safetensors (inode-identical to the pinned 4.36-lane table)"
    else
      echo "MISS ngram_embedding.safetensors (size or inode differs from the pinned source)" >&2
      rc=1
    fi
  fi

  tpl="$OUT/chat_template.jinja"
  tpl_src="$OUT/tokenizer-compat/chat_template.jinja"
  if [ ! -f "$tpl" ]; then
    if [ "$CHECK_ONLY" = 1 ] || [ ! -f "$tpl_src" ]; then
      echo "MISS chat_template.jinja (needs a copy from tokenizer-compat/)" >&2
      rc=1
    else
      cp "$tpl_src" "$tpl" && echo "COPY chat_template.jinja (from tokenizer-compat/)"
    fi
  fi
  if [ -f "$tpl" ]; then
    if [ "$(sha256sum "$tpl" | awk '{print $1}')" = "$tpl_sha" ]; then
      echo "OK   chat_template.jinja"
    else
      echo "MISS chat_template.jinja (sha256 differs from the pin)" >&2
      rc=1
    fi
  fi
  return "$rc"
}

verify_file() {
  local rel=$1 size=$2 sha=$3 path="$OUT/$1"
  [ -f "$path" ] || return 1
  [ "$(stat -c %s "$path")" = "$size" ] || return 1
  [ "$(sha256sum "$path" | awk '{print $1}')" = "$sha" ]
}

if [ "$CHECK_ONLY" = 1 ]; then
  rc=0
  while IFS=' ' read -r rel size sha; do
    if verify_file "$rel" "$size" "$sha"; then
      echo "OK   $rel"
    else
      echo "MISS $rel" >&2
      rc=1
    fi
  done < <(files)
  if [ "$INT8" = 1 ]; then
    local_additions || rc=1
  fi
  exit "$rc"
fi

# Do not begin a large download on a nearly-full disk. Existing complete files
# are checked first; a partial download is resumed, never overwritten.
df_dir=$OUT
while [ ! -d "$df_dir" ] && [ "$df_dir" != "/" ]; do df_dir=$(dirname "$df_dir"); done
avail_kb=$(df -Pk "$df_dir" | awk 'NR==2 {print $4}')
if [ $((avail_kb * 1024)) -lt "$total" ]; then
  echo "not enough free space on $OUT: $((avail_kb / 1048576)) GiB available, $((total / 1073741824)) GiB required" >&2
  echo "free space or set MODEL_DIR to a larger filesystem; no files were changed" >&2
  exit 1
fi

rc=0
while IFS=' ' read -r rel size sha; do
  path="$OUT/$rel"
  if [ -f "$path" ]; then
    if verify_file "$rel" "$size" "$sha"; then
      echo "OK   $rel (already complete)"
      continue
    fi
    echo "refusing to overwrite $path: size or SHA-256 differs from the pin" >&2
    rc=1
    continue
  fi
  mkdir -p "$(dirname "$path")"
  echo "GET  $rel"
  if ! curl -fL --connect-timeout 20 --speed-limit 1000 --speed-time 30 \
    --retry 20 --retry-delay 2 -C - -o "$path.part" \
    "https://huggingface.co/$repo/resolve/$rev/$rel"; then
    echo "download failed for $rel; re-run to resume" >&2
    rc=1
    continue
  fi
  mv "$path.part" "$path"
  if ! verify_file "$rel" "$size" "$sha"; then
    echo "SIZE/HASH MISMATCH $rel" >&2
    rc=1
  else
    echo "OK   $rel"
  fi
done < <(files)

if [ "$INT8" = 1 ]; then
  local_additions || rc=1
fi

exit "$rc"
