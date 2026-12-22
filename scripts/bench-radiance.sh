#!/usr/bin/env bash
# Decode/prefill probe for a Radiance engine (radiance.stilldeadco.de) on this box.
#
# Reads the engine's own `timings` block (prompt_ms / predicted_ms /
# predicted_per_second), which is what the upstream benchmark tables report, and
# cross-checks against curl's wall clock.
#
#   scripts/bench-radiance.sh --port 8104 --model mistral-5-nano
#   scripts/bench-radiance.sh --port 8104 --tokens 1024 --passes 3
#   scripts/bench-radiance.sh --port 8104 --depth 300          # prefill ~12k tokens, then decode
#   scripts/bench-radiance.sh --port 8104 --context 130000     # prefill ~130k tokens, then decode
#   scripts/bench-radiance.sh --port 8104 --parallel 4          # aggregate throughput of N streams
#   scripts/bench-radiance.sh --port 8104 --no-spec             # request-level num_speculative_tokens: 0
set -euo pipefail

PORT=8104
MODEL=mistral-5-nano
TOKENS=512
PASSES=3
SENTENCES=400        # prefill/depth prompt: N copies of one sentence (~49 tokens each)
CONTEXT=0            # >0: prefill this many tokens before decoding (depth probe)
PARALLEL=1
RUN_PREFILL=1
RUN_DECODE=1
NO_SPEC=0
BASE=http://127.0.0.1:$PORT

while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT=$2; shift 2 ;;
    --model) MODEL=$2; shift 2 ;;
    --tokens) TOKENS=$2; shift 2 ;;
    --passes) PASSES=$2; shift 2 ;;
    --sentences) SENTENCES=$2; shift 2 ;;
    --context) CONTEXT=$2; shift 2 ;;
    --parallel) PARALLEL=$2; shift 2 ;;
    --prefill-only) RUN_DECODE=0; shift ;;
    --tg-only) RUN_PREFILL=0; shift ;;
    --no-spec) NO_SPEC=1; shift ;;
    *) echo "unknown flag: $1" >&2; exit 1 ;;
  esac
done
BASE=http://127.0.0.1:$PORT

field() { # "key":value  -> first value
  grep -o "\"$1\": *[0-9.]*" "$2" | head -1 | sed 's/.*: *//'
}

up=0
for i in $(seq 1 90); do
  if curl -s --max-time 5 "$BASE/health" >/dev/null 2>&1; then up=1; break; fi
  sleep 2
done
[ "$up" = 1 ] || { echo "no /health on :$PORT" >&2; exit 1; }

SPEC=""
[ "$NO_SPEC" = 1 ] && SPEC='"num_speculative_tokens": 0, '

# One repeated-sentence prompt, nonce-prefixed so the prefix cache never helps.
make_prompt() { # out-file sentences
  nonce=$(date +%s%N)
  { printf 'nonce %s: ' "$nonce"
    for j in $(seq 1 "$2"); do
      printf 'The relay reads the grid meter over Modbus RTU and re-serves those registers to the inverters, nudging each unit with a per-inverter PID so that export tracks the target power while the batteries charge in the off-peak window. '
    done; } > "$1"
}

body_from_prompt() { # out-file prompt-file max_tokens
  printf '{"model": "%s", "messages": [{"role": "user", "content": "%s"}], %s"temperature": 0, "max_tokens": %s}' \
    "$MODEL" "$(cat "$2")" "$SPEC" "$3" > "$1"
}

report() { # response-file label
  n=$(field predicted_n "$1"); ms=$(field predicted_ms "$1")
  tps=$(field predicted_per_second "$1")
  pt=$(field prompt_n "$1"); pms=$(field prompt_ms "$1")
  printf "  %s: prompt %s tok in %s ms -> %.1f tok/s | generate %s tok in %s ms -> %.1f tok/s\n" \
    "$2" "$pt" "$pms" "$(awk -v a="$pt" -v b="$pms" 'BEGIN{printf "%.1f", a*1000/b}')" \
    "$n" "$ms" "$(awk -v a="$n" -v b="$ms" 'BEGIN{printf "%.1f", a*1000/b}')"
}

if [ "$RUN_DECODE" = 1 ]; then
  printf 'Write a Python function that returns the n-th Fibonacci number, then explain its complexity in two sentences.' > /tmp/opencode/rad-short.txt
  printf '{"model": "%s", "messages": [{"role": "user", "content": "%s"}], %s"temperature": 0, "max_tokens": %s}' \
    "$MODEL" "$(cat /tmp/opencode/rad-short.txt)" "$SPEC" "$TOKENS" > /tmp/opencode/rad-tg.json
  echo "== decode: short prompt, greedy, $TOKENS tokens =="
  if [ "$PARALLEL" = 1 ]; then
    for i in $(seq 1 "$PASSES"); do
      curl -s -o /tmp/opencode/rad-tg-out.json -w '' --max-time 600 -H 'Content-Type: application/json' \
        "$BASE/v1/chat/completions" -d @/tmp/opencode/rad-tg.json
      report /tmp/opencode/rad-tg-out.json "pass $i"
    done
  else
    for i in $(seq 1 2); do
      for j in $(seq 1 "$PARALLEL"); do
        curl -s -o /tmp/opencode/rad-par-$j.json -w '' --max-time 900 -H 'Content-Type: application/json' \
          "$BASE/v1/chat/completions" -d @/tmp/opencode/rad-tg.json &
      done
      start=$(date +%s.%N)
      wait
      wall=$(awk -v a="$start" 'BEGIN{printf "%.2f", systime()-a}')
      tot=0
      for j in $(seq 1 "$PARALLEL"); do tot=$((tot + $(field predicted_n /tmp/opencode/rad-par-$j.json))); done
      printf "  batch %s: %s streams, %s tokens total in %s s -> %.1f tok/s aggregate (%.1f tok/s per stream)\n" \
        "$i" "$PARALLEL" "$tot" "$wall" "$(awk -v a="$tot" -v b="$wall" 'BEGIN{printf "%.1f", a/b}')" \
        "$(awk -v a="$tot" -v b="$wall" -v p="$PARALLEL" 'BEGIN{printf "%.1f", a/b/p}')"
    done
  fi
fi

if [ "$CONTEXT" = 0 ] && [ "$RUN_PREFILL" = 1 ]; then
  echo "== prefill: cold prompt, $SENTENCES repeated sentences =="
  for i in 1 2; do
    make_prompt /tmp/opencode/rad-long.txt "$SENTENCES"
    body_from_prompt /tmp/opencode/rad-pp.json /tmp/opencode/rad-long.txt 8
    curl -s -o /tmp/opencode/rad-pp-out.json -w '' --max-time 900 -H 'Content-Type: application/json' \
      "$BASE/v1/chat/completions" -d @/tmp/opencode/rad-pp.json
    report /tmp/opencode/rad-pp-out.json "pass $i"
  done
else
  # Depth probe: prefill CONTEXT tokens, then decode TOKENS -- the engine reports
  # the two timings separately, so decode-at-depth is separable from the prefill.
  repeats=$((CONTEXT / 49))
  make_prompt /tmp/opencode/rad-deep.txt "$repeats"
  body_from_prompt /tmp/opencode/rad-deep.json /tmp/opencode/rad-deep.txt "$TOKENS"
  echo "== decode at depth: $(wc -c < /tmp/opencode/rad-deep.txt) bytes of prompt, then $TOKENS tokens =="
  for i in 1 2; do
    curl -s -o /tmp/opencode/rad-deep-out.json -w '' --max-time 1800 -H 'Content-Type: application/json' \
      "$BASE/v1/chat/completions" -d @/tmp/opencode/rad-deep.json
    report /tmp/opencode/rad-deep-out.json "pass $i"
  done
fi
