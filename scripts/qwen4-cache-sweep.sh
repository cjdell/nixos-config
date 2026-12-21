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
#   ./scripts/qwen4-cache-sweep.sh                  # sweep 768 1024 1280 1536
#   ./scripts/qwen4-cache-sweep.sh 1024 1280        # specific sizes
#   DECODE_TOKENS=1024 PREFILL_FILE=... ./scripts/qwen4-cache-sweep.sh
#
# Takes the lane down: it stops llama-qwen4, runs each candidate as an ad-hoc
# llama-server with the deployed flags, and leaves the service stopped. Deploy
# the chosen number with nixos-rebuild switch afterwards.
set -euo pipefail

SUDO=${SUDO:-sudo}
PORT=${PORT:-8181}
MODEL=${MODEL:-/home/cjdell/models/qwen4/Qwen4-35B-A3B-UD-IQ2_XS-00001-of-00002.gguf}
PREFILL_FILE=${PREFILL_FILE:-/home/cjdell/nixos-config/docs/meter-relay.md}
DECODE_TOKENS=${DECODE_TOKENS:-600}
OUT=${OUT:-/tmp/opencode/qwen4-cache-sweep}
mkdir -p "$OUT"

# llama exposes Prometheus counters on /metrics; deltas across a request are
# the honest measurement (no wall-clock guessing). Values are returned as
# printed ("52879" or "737.057") and all arithmetic is done in awk.
metric() {
  curl -s -m 10 "http://127.0.0.1:$PORT/metrics" \
    | awk -v n="$1" '$1 ~ "^"n"\\{" { s += $2 } END { print s + 0 }'
}

vram_now() { nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits; }

json_string() { # escape a file into a JSON string literal
  awk '{ gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); printf "%s\\n", $0 }' "$1"
}

stop_lane() {
  $SUDO systemctl stop llama-qwen4 2>/dev/null || true
  # a leftover ad-hoc server from a previous case would double-book the card
  for p in $(pgrep -x llama-server); do kill -KILL "$p" 2>/dev/null || true; done
  sleep 2
}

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

  # deep prefill: ~25K tokens of real prose, one token out. This is the step
  # that springs the sparse-FA OOM.
  p0=$(metric llamacpp:prompt_tokens_total); ps0=$(metric llamacpp:prompt_seconds_total)
  curl -s -m 1200 "http://127.0.0.1:$PORT/completion" \
    -H 'Content-Type: application/json' \
    -d "{\"prompt\":\"$prompt\",\"max_tokens\":1,\"temperature\":0}" >/dev/null
  p1=$(metric llamacpp:prompt_tokens_total); ps1=$(metric llamacpp:prompt_seconds_total)

  # sustained decode at that depth: the number that rides the expert cache
  d0=$(metric llamacpp:tokens_predicted_total); ds0=$(metric llamacpp:tokens_predicted_seconds_total)
  curl -s -m 1200 "http://127.0.0.1:$PORT/completion" \
    -H 'Content-Type: application/json' \
    -d "{\"prompt\":\"$prompt\",\"max_tokens\":$DECODE_TOKENS,\"temperature\":0.6}" >/dev/null
  d1=$(metric llamacpp:tokens_predicted_total); ds1=$(metric llamacpp:tokens_predicted_seconds_total)

  peak_vram=$(sort -n "$peakfile" | tail -1)
  hit=$(grep -aoE "unique_key_hit_rate=[0-9.]+%" "$log" | tail -1)
  upload=$(grep -aoE "logical_uploaded_bytes=[0-9]+" "$log" | tail -1)

  awk -v c="$cache" -v loaded="$loaded_vram" -v peak="$peak_vram" \
      -v pt1="$p1" -v pt0="$p0" -v ps1="$ps1" -v ps0="$ps0" \
      -v dt1="$d1" -v dt0="$d0" -v ds1="$ds1" -v ds0="$ds0" '
    BEGIN {
      pt = pt1 - pt0; ps = ps1 - ps0;
      dt = dt1 - dt0; ds = ds1 - ds0;
      pp = (pt > 0 ? ps / pt : 0);
      tg = (dt > 0 ? ds / dt : 0);
      printf "cache=%-5s loaded=%-4s MiB  peak=%-4s MiB  prefill=%.1f t/s (%d tok)  sustained decode=%.1f t/s (%d tok)\n",
             c, loaded, peak, pp, pt, tg, dt;
    }'
  echo "          last-turn ${hit:-no hit-rate line}  ${upload:-no upload line}  log=$log"

  kill -KILL "$pid" 2>/dev/null || true
  kill "$sampler" 2>/dev/null || true
  sleep 3
}

for c in ${1:-768 1024 1280 1536}; do
  echo "=== --moe-cache-mib $c"
  run_case "$c" || echo "  (skipped)"
done

echo "done: results in $OUT"
