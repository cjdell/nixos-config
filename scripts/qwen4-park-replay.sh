#!/usr/bin/env bash
# kabylakeitx-nixos (RTX 2060 6 GiB, 31 GiB RAM) — conversation-parking A/B for
# the Qwen4-35B-A3B lane (ik_llama.cpp, llama-qwen4.service on :8181).
#
# What is measured is NOT wall clock: it is how many prompt tokens the engine
# actually re-prefills per turn. ik_llama.cpp prints one line per request:
#     prompt eval time = 78263.96 ms / 32615 tokens ( 2.40 ms per token, 416 t/s)
# A turn that lands on a parked conversation or a valid context checkpoint has a
# small token count; a turn that lost its state has the whole prompt's count.
#
# The replay is the shape agent traffic has on ONE slot (-np 1):
#   A     a conversation that grows turn by turn (the main agent)
#   B1/B2 a fork off the SAME prefix (a subagent: same system prompt, short task)
#   A-back returning to the long conversation  <- the case that re-reads the prefix
#   D1    a deep one-shot prompt (parking a ~30K-token conversation)
#   A-again does the deep park evict A?
#
#   ./scripts/qwen4-park-replay.sh                       # against the running lane
#   LABEL=baseline ./scripts/qwen4-park-replay.sh
#   PORT=8182 ./scripts/qwen4-park-replay.sh             # an ad-hoc server
#   TURNS=12 GROWTH_CHARS=12000 DEEP_CHARS=200000 ...    # a realistic agent-depth run
#   (under sudo: `sudo -E env TURNS=12 ./scripts/qwen4-park-ab.sh ...` — plain
#   `sudo VAR=x cmd` drops the assignment)
#
# The lane stays up; this only adds requests. RSS/VRAM are sampled every second
# so the RAM cost of the park is visible.
set -uo pipefail

PORT=${PORT:-8181}
OUT=${OUT:-/tmp/opencode/qwen4-park}
LABEL=${LABEL:-run}
PREFIX_FILE=${PREFIX_FILE:-/home/cjdell/nixos-config/docs/meter-relay.md}
PREFIX_CHARS=${PREFIX_CHARS:-14000}    # ~3.9k tokens: system prompt + tool schemas
GROWTH_CHARS=${GROWTH_CHARS:-8000}     # ~2.2k tokens of "tool result" per turn
DEEP_CHARS=${DEEP_CHARS:-120000}       # ~30k tokens: the parked deep conversation
TURNS=${TURNS:-5}
mkdir -p "$OUT"

esc() { awk '{ gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); printf "%s\\n", $0 }' "$1"; }
head_chars() { dd bs=1 count="$1" iflag=skip_bytes if="$PREFIX_FILE" 2>/dev/null; }

PREFIX_JSON=$(esc <(head_chars "$PREFIX_CHARS"))
BLOB_JSON=$(esc <(head_chars "$GROWTH_CHARS"))
DEEP_JSON=$(esc <(head_chars "$DEEP_CHARS"))

SYS="{\"role\":\"system\",\"content\":\"$PREFIX_JSON\"}"
T1="{\"role\":\"user\",\"content\":\"Turn 1: reply with the word ok.\"}"

# the conversation A at turn N: prefix, turn 1, then (N-1) turns each carrying a
# big tool-result blob. \n is escaped so the JSON stays strictly valid.
convA() {
  n=$1
  m="$SYS,$T1"
  for ((k=2; k<=n; k++)); do
    m="$m,{\"role\":\"assistant\",\"content\":\"ok\"},{\"role\":\"user\",\"content\":\"Tool output $k: $BLOB_JSON\\nTurn $k: reply with the word ok.\"}"
  done
  printf '[%s]' "$m"
}

start=$(date -u +%Y-%m-%dT%H:%M:%S)
pid=$(pgrep -x llama-server | head -1)
samples="$OUT/rss-$LABEL.txt"
: >"$samples"
( while true; do
    printf "%s %s\n" "$(awk '/VmRSS/ { print int($2/1024) }' /proc/$pid/status 2>/dev/null || echo 0)" \
      "$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null || echo 0)" >>"$samples"
    sleep 1
  done ) &
sampler=$!

send() { # $1=label  $2=messages json array
  printf '{"model":"qwen4-35b-a3b","temperature":0,"max_tokens":8,"messages":%s}' "$2" >"$OUT/req.json"
  resp=$(curl -s -m 600 "http://127.0.0.1:$PORT/v1/chat/completions" \
    -H 'Content-Type: application/json' -d @"$OUT/req.json")
  # the API echoes its own accounting: "prompt_n":N,"prompt_ms":M
  printf "%-8s " "$1"
  line=$(echo "$resp" | grep -aoE '"prompt_n":[0-9]+,"prompt_ms":[0-9.]+')
  if [ -z "$line" ]; then echo "NO RESPONSE (error)"; return; fi
  echo "$line" | awk -F'[,:]' '{ printf "prefilled=%6d tokens  %6.2f s\n", $2, $4/1000 }'
  echo "$1 $line" >>"$OUT/turns-$LABEL.txt"
}

echo "=== replay $LABEL  (prefix ${PREFIX_CHARS} chars, ${TURNS} turns, growth ${GROWTH_CHARS} chars, deep ${DEEP_CHARS} chars)"
send "A1" "$(convA 1)"
for ((i=2; i<=TURNS; i++)); do send "A$i" "$(convA $i)"; done
send "B1" "[{\"role\":\"system\",\"content\":\"$PREFIX_JSON\"},{\"role\":\"user\",\"content\":\"Subagent task: reply with the word ok.\"}]"
send "B2" "[{\"role\":\"system\",\"content\":\"$PREFIX_JSON\"},{\"role\":\"assistant\",\"content\":\"ok\"},{\"role\":\"user\",\"content\":\"Subagent tool output: $BLOB_JSON\\nNow reply with the word ok.\"}]"
send "A-back" "$(convA $TURNS)"
send "D1" "[{\"role\":\"system\",\"content\":\"$DEEP_JSON\"},{\"role\":\"user\",\"content\":\"Summarise in one word.\"}]"
send "A-again" "$(convA $TURNS)"

kill "$sampler" 2>/dev/null || true
echo
echo "--- totals"
grep -oE '"prompt_n":[0-9]+,"prompt_ms":[0-9.]+' "$OUT/turns-$LABEL.txt" |
  awk -F'[,:]' '{ tot += $2; sec += $4/1000; k++ }
        END { printf "  %d requests, %d tokens re-prefilled, %.1f s of prefill\n", k, tot, sec }'
echo "--- parked state in host RAM (last dump)"
if [ -n "${LOGFILE:-}" ]; then grep -aE 'cache state:| - prompt 0x' "$LOGFILE"; else journalctl -u llama-qwen4 --since "$start" --no-pager | grep -aE 'cache state:| - prompt 0x'; fi | tail -8
echo "--- checkpoint restores during the replay"
if [ -n "${LOGFILE:-}" ]; then grep -aE 'restored context checkpoint|forcing full prompt' "$LOGFILE"; else journalctl -u llama-qwen4 --since "$start" --no-pager | grep -aE 'restored context checkpoint|forcing full prompt'; fi | sed 's/.*\]: //' | tail -12
echo "--- peak RSS / VRAM during the replay"
awk '{ if ($1>m) m=$1; if ($2>v) v=$2 } END { printf "  RSS peak %d MiB, VRAM peak %d MiB\n", m, v }' "$samples"
