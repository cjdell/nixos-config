#!/usr/bin/env bash
# kabylakeitx-nixos (RTX 2060, 6 GiB) — measure how much of the card the
# Qwen4-35B-A3B lane can actually take, instead of guessing.
#
# The only VRAM lever this lane has is --moe-cache-mib: the MiB of the 9712 MiB
# host-resident expert set (-ncmoe 40) kept hot on the card. Sustained decode
# rides its hit rate; prefill does not care (it streams experts over PCIe 3.0
# either way). The risk is the sparse flash-attention scratch that OOM'd
# mid-prefill when the cache left no reserve (docs/ik-llama-cuda-build.md).
#
#   ./scripts/qwen4-cache-sweep.sh                       # 768 1024 1280 1536
#   ./scripts/qwen4-cache-sweep.sh 1024 1536             # specific sizes
#   DECODE_TOKENS=1200 PREFILL_FILE=docs/meter-relay.md ./scripts/qwen4-cache-sweep.sh 1024
#
# Takes the lane down: it stops llama-qwen4, runs each candidate as an ad-hoc
# llama-server with the deployed flags, and leaves the service stopped. Deploy
# the chosen number with nixos-rebuild switch afterwards.
set -uo pipefail

SUDO=${SUDO:-sudo}
PORT=${PORT:-8181}
MODEL=${MODEL:-/home/cjdell/models/qwen4/Qwen4-35B-A3B-UD-IQ2_XS-00001-of-00002.gguf}
PREFILL_FILE=${PREFILL_FILE:-/home/cjdell/nixos-config/docs/meter-relay.md}
DECODE_TOKENS=${DECODE_TOKENS:-600}
OUT=${OUT:-/tmp/opencode/qwen4-cache-sweep}
mkdir -p "$OUT"

if [ $# -gt 0 ]; then sizes="$*"; else sizes="768 1024 1280 1536"; fi

vram_now() { nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits; }

json_string() { # escape a file into a JSON string literal
  awk '{ gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); printf "%s\\n", $0 }' "$1"
}

stop_lane() {
  $SUDO systemctl stop llama-qwen4 2>/dev/null || true
  # a leftover ad-hoc server from the previous case would double-book the card
  for p in $(pgrep -x llama-server); do kill -KILL "$p" 2>/dev/null || true; done
  sleep 2
}

# llama prints exactly what we need per request:
#   prompt eval time = 478694.49 ms / 29943 tokens ( ..., 62.55 tokens per second)
#          eval time =  18673.80 ms /   600 tokens ( ..., 32.13 tokens per second)
last_rate() { grep -aiE "$1" "$2" | tail -1; }

run_case() {
  cache=$1
  log="$OUT/cache-$cache.log"
  peakfile="$OUT/peak-$cache.txt"

  stop_lane

  llama-server -m "$MODEL" -ngl 99 -ncmoe 40 -c 131072 \
    -ctk q4_0 -ctv q4_0 -fa 1 --moe-cache-mib "$cache" \
    --host 127.0.0.1 --port "$PORT" --temp 0.6 --presence-penalty 1.0 \
    --metrics -ctx-ckpt-i 2048 >"$log" 2>&1 &
  pid=$!

  : >"$peakfile"
  ( while kill -0 "$pid" 2>/dev/null; do vram_now >>"$peakfile"; sleep 1; done ) &
  sampler=$!

  ready=0
  for _ in $(seq 1 600); do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    if curl -s -m 5 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 2
  done

  if [ "$ready" != 1 ]; then
    echo "cache=$cache  FAILED TO LOAD"
    grep -aiE "out of memory|CUDA error|illegal|abort" "$log" | tail -5
    kill -KILL "$pid" 2>/dev/null || true
    kill "$sampler" 2>/dev/null || true
    return 1
  fi

  loaded_vram=$(vram_now)
  prompt=$(json_string "$PREFILL_FILE")

  # deep prefill: the step that springs the sparse-FA OOM
  curl -s -m 1200 "http://127.0.0.1:$PORT/completion" \
    -H 'Content-Type: application/json' \
    -d "{\"prompt\":\"$prompt\",\"max_tokens\":1,\"temperature\":0}" >/dev/null

  # sustained decode at that depth: the number that rides the expert cache
  curl -s -m 1200 "http://127.0.0.1:$PORT/completion" \
    -H 'Content-Type: application/json' \
    -d "{\"prompt\":\"$prompt\",\"max_tokens\":$DECODE_TOKENS,\"temperature\":0.6}" >/dev/null

  peak_vram=$(sort -n "$peakfile" | tail -1)
  pp=$(last_rate "prompt eval time" "$log")
  tg=$(last_rate "^ *eval time" "$log")
  tok=$(grep -aoE "cache_size = [0-9]+" "$log" | tail -1)

  awk -v c="$cache" -v loaded="$loaded_vram" -v peak="$peak_vram" \
      -v pp="$pp" -v tg="$tg" '
    BEGIN {
      # pull "... ms / N tokens ( ... , R tokens per second)" out of each line
      match(pp, /\/ *([0-9]+) tokens.*([0-9.]+) tokens per second/, m);
      p_n = m[1]; p_r = m[2];
      match(tg, /\/ *([0-9]+) tokens.*([0-9.]+) tokens per second/, m);
      d_n = m[1]; d_r = m[2];
      printf "cache=%-5s  loaded=%-4s MiB  peak=%-4s MiB  reserve=%-4s MiB  prefill=%6.1f t/s (%d tok)  sustained decode=%6.2f t/s (%d tok)\n",
             c, loaded, peak, 6144 - peak, p_r, p_n, d_r, d_n;
    }'

  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  kill "$sampler" 2>/dev/null || true
  sleep 2
  echo "          depth after prefill: ${tok:-unknown} tokens  log=$log"
}

for c in $sizes; do
  echo "=== --moe-cache-mib $c"
  run_case "$c" || echo "  (skipped)"
done

echo "done: results in $OUT"
