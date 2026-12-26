#!/usr/bin/env bash
# Fetch the Qwen4-35B-A3B UD-IQ2_XXS GGUF pair for alderlake-thinkpad's
# Ocak lane. The second file is the shared IQ4_NL n-gram table; both are
# required by Ocak and llama.cpp. Sizes and SHA-256 values are the HF LFS
# oids from unsloth/Qwen4-35B-A3B-GGUF at the pinned revision below.
#
# Usage:
#   scripts/models/fetch-qwen4-alderlake.sh          # download/resume and verify
#   scripts/models/fetch-qwen4-alderlake.sh --check  # verify only, no network
#   scripts/models/fetch-qwen4-alderlake.sh --list   # print the pinned files
set -euo pipefail

REV=3260a77d6f04ad2a5b227b1915b6a1d148140fad
OUT=/home/cjdell/Models

# filename -> "bytes sha256"
declare -A FILES=(
  [Qwen4-35B-A3B-UD-IQ2_XXS-00001-of-00002.gguf]="11876524128 a3279790ac5ed52479275f9d7877f473f98261620541184d51a46d4414e2cc3b"
  [Qwen4-35B-A3B-UD-IQ2_XXS-00002-of-00002.gguf]="11520258240 419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4"
)
declare -A SUBPATH=(
  [Qwen4-35B-A3B-UD-IQ2_XXS-00001-of-00002.gguf]="UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00001-of-00002.gguf"
  [Qwen4-35B-A3B-UD-IQ2_XXS-00002-of-00002.gguf]="UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00002-of-00002.gguf"
)

check_only=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check) check_only=1 ;;
    --list)
      printf 'Qwen4 UD-IQ2_XXS at HF revision %s -> %s\n' "$REV" "$OUT"
      for name in "${!FILES[@]}"; do
        printf '  %-52s %s bytes\n' "$name" "${FILES[$name]% *}"
      done
      exit 0
      ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

check_one() {
  local path=$1 bytes=$2 sha=$3
  [ -f "$path" ] && [ "$(stat -c %s "$path")" -eq "$bytes" ] || return 1
  echo "$sha  $path" | sha256sum -c - >/dev/null || return 1
}

mkdir -p "$OUT"
if [ "$check_only" -eq 0 ]; then
  need_b=0
  for spec in "${FILES[@]}"; do need_b=$((need_b + ${spec% *})); done
  free_kb=$(df --output=avail -k "$OUT" | tail -1 | tr -d ' ')
  [ "$free_kb" -gt $((need_b / 1024)) ] || {
    echo "not enough free space in $OUT for the pinned files" >&2
    exit 1
  }
fi

BASE="https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/$REV"
rc=0
for name in "${!FILES[@]}"; do
  read -r bytes sha <<<"${FILES[$name]}"
  dest="$OUT/$name"
  if check_one "$dest" "$bytes" "$sha"; then
    echo "OK   $name"
    continue
  fi
  if [ "$check_only" -eq 1 ]; then
    echo "MISS $name" >&2
    rc=1
    continue
  fi
  echo "GET  $name"
  part="$dest.part"
  wget -c --tries=20 --timeout=60 --progress=dot:giga -O "$part" \
    "$BASE/${SUBPATH[$name]}" || { rc=1; continue; }
  mv "$part" "$dest"
  check_one "$dest" "$bytes" "$sha" || {
    echo "HASH MISMATCH $name; delete it and re-run" >&2
    rc=1
  }
done
exit "$rc"
