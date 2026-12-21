#!/usr/bin/env bash
# kabylakeitx-nixos (RTX 2060, 6 GiB) — measure how much of the card the
# Qwen4-35B-A3B lane can actually take, instead of guessing.
#
# Two levers, both measured here:
#   --moe-cache-mib N      MiB of the 9712 MiB host-resident expert set (-ncmoe 40)
#                          kept hot on the card. Sustained decode rides its hit rate.
#   -cuda offload-batch-size=X  the ik_llama.cpp CUDA threshold (PR 520, discussion
#                          #1812) for computing a CPU-resident expert matmul on the
#                          GPU: offload when ubatch * active_experts >= X * total_experts.
#                          Default 32 -> 1024 tokens for Qwen4 (256 experts, 8 active),
#                          which our -ub 512 never reaches, so prefill ran on the CPU.
# The risk is the sparse flash-attention scratch that OOM'd mid-prefill when the
# cache left no reserve (docs/ik-llama-cuda-build.md).
#
#   ./scripts/qwen4-cache-sweep.sh                       # 768 1024 1280 1536
#   ./scripts/qwen4-cache-sweep.sh 1024 1536             # specific sizes
#   DECODE_TOKENS=1200 PREFILL_FILE=docs/meter-relay.md ./scripts/qwen4-cache-sweep.sh 1024
#   EXTRA_FLAGS="-cuda offload-batch-size=16" ./scripts/qwen4-cache-sweep.sh 1536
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
# Extra llama-server flags for a candidate, e.g.
#   EXTRA_FLAGS="-b 2048 -ub 1024 -cuda offload-batch-size=16"
EXTRA_FLAGS=${EXTRA_FLAGS:-}
OUT=${OUT:-/tmp/opencode/qwen4-cache-sweep}
mkdir -p "$OUT"

if [ $# -gt 0 ]; then sizes="$*"; else sizes="768 1024 1280 1536"; fi

vram_now() { nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits; }

rss_mi() { # resident memory of the server, MiB
  awk '/VmRSS/ { print int($2 / 1024) }' "/proc/$1/status" 2>/dev/null || echo 0
}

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

run_case() {
  cache=$1
  log="$OUT/cache-$cache.log"
  peakfile="$OUT/peak-$cache.txt"

  stop_lane

  llama-server -m "$MODEL" -ngl 99 -ncmoe 40 -c 131072 \
    -ctk q4_0 -ctv q4_0 -fa 1 --moe-cache-mib "$cache" $EXTRA_FLAGS \
    --host 127.0.0.1 --port "$PORT" --temp 0.6 --presence-penalty 1.0 \
    --metrics -ctx-ckpt-i 2048 >"$log" 2>&1 &
  pid=$!

  : >"$peakfile"
  ( while kill -0 "$pid" 2>/dev/null; do printf "%s %s\n" "$(vram_now)" "$(rss_mi "$pid")" >>"$peakfile"; sleep 1; done ) &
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
  # A 130K-token prompt is ~500 KB of JSON: far past what curl accepts as a
  # command-line argument ("Argument list too long"), so put the payloads in
  # files and post them with -d @file.
  json_string "$PREFILL_FILE" >"$OUT/prompt.json"
  { printf '{"prompt":"'; cat "$OUT/prompt.json"; printf '","max_tokens":1,"temperature":0}'; } >"$OUT/pre.json"
  { printf '{"prompt":"'; cat "$OUT/prompt.json"; printf '","max_tokens":%d,"temperature":0.6}' "$DECODE_TOKENS"; } >"$OUT/dec.json"

  # deep prefill: the step that springs the sparse-FA OOM
  curl -s -m 2400 "http://127.0.0.1:$PORT/completion" \
    -H 'Content-Type: application/json' \
    -d @"$OUT/pre.json" >/dev/null

  # sustained decode at that depth: the number that rides the expert cache
  curl -s -m 2400 "http://127.0.0.1:$PORT/completion" \
    -H 'Content-Type: application/json' \
    -d @"$OUT/dec.json" >/dev/null

  peak_vram=$(awk '{ if ($1 > m) m = $1 } END { print m }' "$peakfile")
  peak_rss=$(awk '{ if ($2 > m) m = $2 } END { print m }' "$peakfile")
  tok=$(grep -aoE "cache_size = [0-9]+" "$log" | tail -1)

  # llama prints per-request timing like
  #   prompt eval time = 493319.16 ms / 29943 tokens ( 16.48 ms per token, 60.70 tokens per second)
  # the token count is the field before "tokens (" and the rate the third-from-last.
  awk -v c="$cache" -v loaded="$loaded_vram" -v peak="$peak_vram" -v rss="$peak_rss" -v extra="$EXTRA_FLAGS" '
    /tokens \(/ {
      n = 0;
      for (i = 1; i < NF; i++) if ($i == "tokens" && $(i+1) == "(") { n = $(i-1); break }
      r = $(NF - 3);
      if ($1 == "prompt") { if (!pp) { p_n = n; p_r = r; pp = 1 } }
      else { d_n = n; d_r = r }
    }
    END {
      printf "cache=%-5s  vram=%-4s->%-4s MiB  reserve=%-4s MiB  rss=%-5s MiB  prefill=%6.1f t/s (%d tok)  sustained decode=%6.2f t/s (%d tok)\n",
             c, loaded, peak, 6144 - peak, rss, p_r, p_n, d_r, d_n;
      if (extra != "") printf "          flags: %s\n", extra;
    }' "$log"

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
