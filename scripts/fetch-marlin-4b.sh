#!/usr/bin/env bash
# Fetch SimeronAI's Marlin-4B Q4_K_M GGUF (zen3-nixos, for the RX 580 service).
#
# Marlin-4B is a Qwen3.5-4B fine-tune with recurrent KV memory, Apache-2.0.
# hosts/zen3-nixos/ai/marlin.nix serves this file on the RX 580 (console GPU),
# alongside the R9700's primary models. The file is pinned by repo revision +
# upstream size + SHA-256 from the Hugging Face API.
#
# Usage:
#   scripts/fetch-marlin-4b.sh            # fetch + verify
#   scripts/fetch-marlin-4b.sh --check    # verify what is on disk, no network
set -euo pipefail

REV=bda748b1482c5dd2f8a4f8c83b170fd7aa160355      # SimeronAI/Marlin-4B HEAD, 2026-12-29
BASE="https://huggingface.co/SimeronAI/Marlin-4B/resolve/$REV"
OUT=/home/cjdell/Models

FILE=Marlin-4B-Q4_K_M.gguf
BYTES=2741249088
SHA=0cc87d65eadfa1323765ff362e1e21645d139e5ebb1487c8a382c6667a63faa6

verify() { # -> 0 ok, 1 mismatch
  [ -f "$OUT/$FILE" ] && [ "$(stat -c %s "$OUT/$FILE")" -eq "$BYTES" ] || return 1
  echo "  verifying sha256 of $FILE ($(numfmt --to=iec "$BYTES")) ..."
  echo "$SHA  $OUT/$FILE" | sha256sum -c -
}

if [ "${1:-}" = "--check" ]; then
  verify && echo "ok: $OUT/$FILE"
  exit $?
fi

mkdir -p "$OUT"
if verify; then
  echo "already there: $OUT/$FILE"
  exit 0
fi

free_kb=$(df --output=avail -k "$OUT" | tail -1 | tr -d ' ')
[ "$free_kb" -gt $((3 * 1024 * 1024)) ] || { echo "less than 3 GiB free in $OUT" >&2; exit 1; }

echo "downloading $FILE ..."
wget -c --tries=5 --timeout=60 -O "$OUT/$FILE.part" "$BASE/$FILE"
mv "$OUT/$FILE.part" "$OUT/$FILE"
verify && echo "ok: $OUT/$FILE"
