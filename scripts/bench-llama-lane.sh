#!/usr/bin/env bash
# Same prompts as scripts/bench-radiance.sh, against a llama-server lane, so the
# two engines' numbers are directly comparable. llama-server does not put
# timings in the response body, so the engine's own `print_timing` journal lines
# are read back after each request.
#
#   scripts/bench-llama-lane.sh --port 8103 --unit mistral5-nano
#   scripts/bench-llama-lane.sh --port 8103 --context 200000
set -euo pipefail

PORT=8103
UNIT=mistral5-nano
MODEL=mistral-5-nano-ud-q4_k_xl
TOKENS=512
PASSES=3
SENTENCES=400
CONTEXT=0
BASE=http://127.0.0.1:$PORT

while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT=$2; shift 2 ;;
    --unit) UNIT=$2; shift 2 ;;
    --model) MODEL=$2; shift 2 ;;
    --tokens) TOKENS=$2; shift 2 ;;
    --passes) PASSES=$2; shift 2 ;;
    --sentences) SENTENCES=$2; shift 2 ;;
    --context) CONTEXT=$2; shift 2 ;;
    *) echo "unknown flag: $1" >&2; exit 1 ;;
  esac
done
BASE=http://127.0.0.1:$PORT

up=0
for i in $(seq 1 90); do
  if curl -s --max-time 5 "$BASE/slots" >/dev/null 2>&1; then up=1; break; fi
  sleep 2
done
[ "$up" = 1 ] || { echo "no /slots on :$PORT" >&2; exit 1; }

since=$(date +%s)
run() { # label body-file
  wall=$(curl -s -o /tmp/opencode/ll-out.json -w '%{time_total}' --max-time 1800 \
    -H 'Content-Type: application/json' "$BASE/v1/chat/completions" -d @"$2")
  gen=$(grep -o '"completion_tokens": *[0-9]*' /tmp/opencode/ll-out.json | head -1 | sed 's/.*: *//')
  prompt=$(grep -o '"prompt_tokens": *[0-9]*' /tmp/opencode/ll-out.json | head -1 | sed 's/.*: *//')
  # The engine's own split of the same request.
  tel=$(journalctl -u "$UNIT" --since "$since" -o short-iso 2>/dev/null | grep -E 'prompt eval time|eval time' | tail -2 || true)
  printf "  %s: wall %s s (prompt %s tok, gen %s tok)\n" "$1" "$wall" "$prompt" "$gen"
  printf "      %s\n" "$(echo "$tel" | sed 's/.*llama-server\[[0-9]*\]: //')"
}

printf 'Write a Python function that returns the n-th Fibonacci number, then explain its complexity in two sentences.' > /tmp/opencode/ll-short.txt
printf '{"model": "%s", "messages": [{"role": "user", "content": "%s"}], "temperature": 0, "max_tokens": %s}' \
  "$MODEL" "$(cat /tmp/opencode/ll-short.txt)" "$TOKENS" > /tmp/opencode/ll-tg.json

echo "== decode: short prompt, greedy, $TOKENS tokens =="
for i in $(seq 1 "$PASSES"); do run "pass $i" /tmp/opencode/ll-tg.json; done

if [ "$CONTEXT" = 0 ]; then
  echo "== prefill: cold prompt, $SENTENCES repeated sentences =="
  for i in 1 2; do
    nonce=$(date +%s%N)
    { printf 'nonce %s: ' "$nonce"
      for j in $(seq 1 "$SENTENCES"); do
        printf 'The relay reads the grid meter over Modbus RTU and re-serves those registers to the inverters, nudging each unit with a per-inverter PID so that export tracks the target power while the batteries charge in the off-peak window. '
      done; } > /tmp/opencode/ll-long.txt
    printf '{"model": "%s", "messages": [{"role": "user", "content": "%s"}], "temperature": 0, "max_tokens": 8}' \
      "$MODEL" "$(cat /tmp/opencode/ll-long.txt)" > /tmp/opencode/ll-pp.json
    run "pass $i" /tmp/opencode/ll-pp.json
  done
else
  nonce=$(date +%s%N)
  { printf 'nonce %s: ' "$nonce"
    for j in $(seq 1 $((CONTEXT / 49))); do
      printf 'The relay reads the grid meter over Modbus RTU and re-serves those registers to the inverters, nudging each unit with a per-inverter PID so that export tracks the target power while the batteries charge in the off-peak window. '
    done; } > /tmp/opencode/ll-deep.txt
  printf '{"model": "%s", "messages": [{"role": "user", "content": "%s"}], "temperature": 0, "max_tokens": %s}' \
    "$MODEL" "$(cat /tmp/opencode/ll-deep.txt)" "$TOKENS" > /tmp/opencode/ll-deep.json
  echo "== decode at depth: $(wc -c < /tmp/opencode/ll-deep.txt) bytes of prompt, then $TOKENS tokens =="
  run "pass 1" /tmp/opencode/ll-deep.json
fi
