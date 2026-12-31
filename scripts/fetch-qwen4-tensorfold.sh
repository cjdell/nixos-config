#!/usr/bin/env bash
# Fetch the public Apache-2.0 EXL3 checkpoint used by qwen4-tensorfold.nix.
# Pins are the upstream recipe's r9700/pins.json at d2c71fae (2026-12-17).
# The DFlash2 drafter is deliberately not downloaded here: the lane reuses the
# already-present /models-nvme/qwen4-vk/models/Qwen4-35B-A3B-Dflash2 directory.
#
# Usage:
#   scripts/fetch-qwen4-tensorfold.sh          # fetch + verify
#   scripts/fetch-qwen4-tensorfold.sh --check  # verify only, no network
#   MODEL_DIR=/path scripts/fetch-qwen4-tensorfold.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PINS="$ROOT/hosts/zen3-nixos/ai/qwen4-tensorfold-pins.json"
OUT=${MODEL_DIR:-/home/cjdell/Models/Qwen4-TensorFold}
CHECK_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

PYTHON=${PYTHON:-}
if [ -z "$PYTHON" ]; then PYTHON=$(command -v python3 || true); fi
if [ -z "$PYTHON" ]; then PYTHON=/home/cjdell/.nix-profile/bin/python3; fi

repo=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["checkpoint"]["repo"])' "$PINS")
rev=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["checkpoint"]["revision"])' "$PINS")
total=$("$PYTHON" -c 'import json,sys; p=json.load(open(sys.argv[1]))["checkpoint"]; print(sum(v[0] for v in p["files"].values()))' "$PINS")
files() {
  "$PYTHON" -c 'import json,sys; p=json.load(open(sys.argv[1]))["checkpoint"]; [print(k, v[0], v[1]) for k,v in p["files"].items()]' "$PINS"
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
  exit "$rc"
fi

# Do not begin a 59 GiB download on a nearly-full disk. Existing complete files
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

exit "$rc"
