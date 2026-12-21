#!/usr/bin/env bash
# kabylakeitx-nixos — A/B the conversation-parking flags on the Qwen4 lane.
#
# Runs the same replay (scripts/qwen4-park-replay.sh) against ad-hoc
# llama-server instances so only the parking flags differ, then hands the card
# back to the deployed service. Each case needs a cold model load (~3-8 min),
# so pass few cases.
#
#   ./scripts/qwen4-park-ab.sh \
#     "old: /nix/store/...-llama-cpp-cuda-0.0.0 -ctx-ckpt-i 2048" \
#     "lcp: -ctx-ckpt 4 -ctx-ckpt-i 2048 -ctx-ckpt-e lcp -cram 3072 -cram-n-min 2048"
#
# A case is "<label> <binary-or-package-path> <extra flags>". The binary may be
# a store path or just `llama-server` (the deployed one).
#
# This takes the lane down: it stops llama-qwen4, runs each candidate on PORT,
# and restarts the service at the end.
set -uo pipefail

SUDO=${SUDO:-sudo}
PORT=${PORT:-8182}
MODEL=${MODEL:-/home/cjdell/models/qwen4/Qwen4-35B-A3B-UD-IQ2_XS-00001-of-00002.gguf}
OUT=${OUT:-/tmp/opencode/qwen4-park-ab}
mkdir -p "$OUT"

stop_lane() {
  $SUDO systemctl stop llama-qwen4 2>/dev/null || true
  for p in $(pgrep -x llama-server); do kill -KILL "$p" 2>/dev/null || true; done
  sleep 2
}

run_case() {
  label=$1; bin=$2; shift 2
  log="$OUT/${label}.log"
  stop_lane
  echo "=== case $label : $bin $*"
  "$bin" -m "$MODEL" -ngl 99 -ncmoe 40 -c 131072 \
    -ctk q4_0 -ctv q4_0 -fa 1 --moe-cache-mib 1536 --moe-cache-policy classlru \
    -cuda offload-batch-size=16 --jinja --alias qwen4-35b-a3b --host 127.0.0.1 --port "$PORT" \
    --temp 0.6 --presence-penalty 1.0 --metrics "$@" >"$log" 2>&1 &
  pid=$!
  ready=0
  for _ in $(seq 1 600); do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    if curl -s -m 5 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 2
  done
  if [ "$ready" != 1 ]; then
    echo "  FAILED TO LOAD"; grep -aiE 'out of memory|CUDA error|abort' "$log" | tail -3
    kill -KILL "$pid" 2>/dev/null || true; return 1
  fi
  LABEL="$label" PORT="$PORT" LOGFILE="$log" ./scripts/qwen4-park-replay.sh
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  sleep 2
}

for c in "$@"; do run_case $c || echo "  (skipped $c)"; done
$SUDO systemctl start llama-qwen4 2>/dev/null || true
echo "done: logs in $OUT, lane restarted"
