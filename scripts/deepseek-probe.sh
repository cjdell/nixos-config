#!/usr/bin/env bash
# Prove the DeepSeek-V4.1-Flash pack answers coherently, measure decode, and put
# the machine back — ALL IN ONE RUN, because it needs the R9700 and tens of GB of
# RAM, i.e. it must stop whatever the :8080 lease is holding (on zen3 that is
# usually Strata/Flash-Next, which may well be the engine serving the session
# that started this). So the run is written to be finished by ITSELF: every exit
# path restores the lease, and every step leaves a grep-able marker in the log
# (AGENTS.md: watchers key on the job's own log, not on `systemctl`).
#
#   scripts/deepseek-probe.sh                 # free the lease, smoke, measure, restore
#   scripts/deepseek-probe.sh --no-measure    # smoke only (faster, still a full load)
#   scripts/deepseek-probe.sh --keep-down     # leave the lease FREE afterwards (do not
#                                             # reload what was live — for a rerun)
#
# What it does, in order:
#   1. waits for :8080 to be idle (in_flight 0), then `gpu-mode free` — the card
#      and the RAM go to the probe;
#   2. strata-dsv41-smoke — reads the ANSWER, not the exit code, because a wrong
#      pack recipe produces exactly an engine that loads and answers noise;
#   3. starts the SHIPPED serve line (same binary, same generated config, same
#      port as deepseek.service, which is not in the running system yet) and
#      decodes twice: a short prompt and one padded to ~32K of context, timing
#      both from usage.completion_tokens;
#   4. stops it, `gpu-mode llm`, marks the log.
set -uo pipefail

MODELS=/models-nvme/deepseek-v41
PACK=$MODELS/maya-ds4
PORT=8098
FLAKE=${FLAKE:-/home/cjdell/nixos-config}
LOG=${LOG:-/models-nvme/deepseek-probe.log}
MEASURE=1
KEEP=0
for a in "$@"; do
  case "$a" in
    --no-measure) MEASURE=0 ;;
    --keep-down) KEEP=1 ;;
    *) echo "unknown option: $a (want --no-measure, --keep-down)" >&2; exit 2 ;;
  esac
done

say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG"; }

# Which mode the card was in BEFORE us, so the trap puts back what it found. Not
# always `llm`: if someone is in `sd`, `game` or `free`, restoring `llm` would
# stop their engine and load a 94 GB model behind them.
PRIOR=$(timeout 30 gpu-mode status 2>/dev/null | sed -n '1s/.*lease : \([a-z]*\).*/\1/p')
[ -n "$PRIOR" ] || PRIOR=llm
marker() { echo "$*" | tee -a "$LOG"; }

# A status value out of the serve's JSON. It is pretty-printed-ish (`"in_flight": 0`),
# so the space is part of the pattern — matching without it silently returns nothing
# and every wait becomes a busy retry (paid for: two 2-minute "no-status" loops).
json_num() { sed -n "s/.*\"$1\":[ ]*\([0-9]*\).*/\1/p" | head -1; }
json_bool() { sed -n "s/.*\"$1\":[ ]*\([a-z]*\).*/\1/p" | head -1; }

command -v sudo >/dev/null || { echo "sudo required" >&2; exit 1; }
sudo -n true 2>/dev/null || { echo "passwordless sudo required (this runs unattended)" >&2; exit 1; }

# The engine + the generated run config, from the CURRENT toplevel — so what gets
# tested is what a switch would deploy, including --max-context and the tokenizer
# path.  Failing here rather than after a 15-minute card handover.
cd "$FLAKE" || exit 1
OUT=$(nix build --no-link --print-out-paths .#strata-dsv41 2>>"$LOG") || { say "FAIL nix build .#strata-dsv41"; exit 1; }
TOP=$(nix build --no-link --print-out-paths .#nixosConfigurations.zen3-nixos.config.system.build.toplevel 2>>"$LOG") || { say "FAIL toplevel build"; exit 1; }
CONF=$(nix-store -qR "$TOP" | grep -- '-strata-dsv41.json$' | head -1)
[ -x "$OUT/bin/strata-dsv41" ] && [ -n "$CONF" ] || { say "FAIL engine or config not found"; exit 1; }
[ -f "$PACK/ds4.txt" ] || { say "FAIL no pack at $PACK — scripts/pack-deepseek-v41.sh"; exit 1; }

say "PROBE_BEGIN exe=$OUT conf=$CONF measure=$MEASURE"

# --- always restore, on every exit path ------------------------------------------------
restore() {
  rc=$?
  sudo -n pkill -f 'strata-dsv41/strata-dsv41 --serve --pack '"$MODELS" 2>/dev/null
  [ "$KEEP" = 1 ] || {
    say "restoring the R9700 lease to the mode it was in: gpu-mode $PRIOR"
    timeout 1800 gpu-mode "$PRIOR" >>"$LOG" 2>&1 || say "WARN gpu-mode $PRIOR exited $? — check 'gpu-mode status'"
  }
  marker "PROBE_EXIT=$rc RESTORED"
}
# Restore runs exactly once, on the way out. The second trap is what makes a signal
# actually LEAVE: `trap restore INT TERM` alone runs restore and then resumes the
# script (paid for live — a SIGTERM restored the lease mid-run and the drain loop
# carried on into `gpu-mode free`).
trap restore EXIT
trap 'exit 143' INT TERM

# --- 1. hand the card over -------------------------------------------------------------
# Only wait on in-flight work; a swap or a stop while someone is mid-request is the
# rude version of this.
for i in $(seq 1 12); do
  N=$(timeout 20 curl -s http://127.0.0.1:8080/v1/status | json_num in_flight)
  [ -n "$N" ] && [ "$N" = 0 ] && break
  say "waiting for :8080 to drain (in_flight=${N:-no-status})"
  sleep 10
done
say "freeing the lease"
timeout 300 gpu-mode free >>"$LOG" 2>&1 || say "WARN gpu-mode free exited $?"
sleep 5
sudo -n mkdir -p /var/lib/deepseek

# --- 2. does the pack ANSWER? ----------------------------------------------------------
say "smoke (this loads the model: minutes)"
timeout 3600 "$OUT/bin/strata-dsv41-smoke" --exe "$OUT/bin/strata-dsv41" --pack "$PACK" --tokens 16 \
  >>"$LOG" 2>&1
marker "SMOKE_EXIT=$?"

# --- 3. decode, on the shipped serve line ----------------------------------------------
if [ "$MEASURE" = 1 ]; then
  say "starting serve on 127.0.0.1:$PORT (same binary + config as deepseek.service)"
  sudo -n setsid "$OUT/bin/strata-server-dsv41" --engine strata --config "$CONF" \
    --host 127.0.0.1 --port "$PORT" >>"$LOG" 2>&1 < /dev/null &
  SRV=$!
  for i in $(seq 1 120); do
    L=$(timeout 20 curl -s "http://127.0.0.1:$PORT/v1/status" | json_bool loaded)
    [ "$L" = true ] && break
    sleep 10
  done
  [ "$L" = true ] || marker "SERVE_LOAD_TIMEOUT"

  probe() {
    label=$1
    body=$2
    t=$( { timeout 1800 curl -s -o /tmp/opencode/deepseek-probe.$label.json -w '%{time_total}' \
        -H 'content-type: application/json' "http://127.0.0.1:$PORT/v1/chat/completions" -d "$body"; } 2>&1 )
    got=$(json_num completion_tokens < "/tmp/opencode/deepseek-probe.$label.json")
    rate=$(awk -v s="$t" -v n="${got:-0}" 'BEGIN { if (s+0 > 0 && n+0 > 0) printf "%.1f", n/s; else printf "-" }')
    marker "DECODE $label seconds=$t completion_tokens=${got:-none} tok_per_s=$rate"
    # The engine's own split of that wall clock: prefill vs decode, so a slow number
    # can be attributed instead of argued about.
    timeout 20 curl -s "http://127.0.0.1:$PORT/v1/status" 2>/dev/null \
      | sed -n 's/.*"last_timings":\({[^}]*}\).*/TIMINGS '"$label"' \1/p' | head -1 | tee -a "$LOG"
    timeout 120 nix shell nixpkgs#jq --command jq -r '.choices[0].message.content // .error // "NO CONTENT"' \
      "/tmp/opencode/deepseek-probe.$label.json" 2>/dev/null | head -c 400 | tee -a "$LOG"
    echo | tee -a "$LOG"
  }
  probe short '{"model":"deepseek-v4.1-flash-1017","messages":[{"role":"user","content":"Name the three largest moons of Jupiter, one per line, and give each one a one-clause description."}],"max_tokens":120,"temperature":0,"stream":false,"chat_template_kwargs":{"enable_thinking":false}}'
  # ~32K of context: the padding is a numbered line list (compressible is fine — the
  # point is the fill depth, not perplexity), and the question is answerable only
  # from the padding, so a wrong answer is visible as noise rather than as speed.
  # ~1500 lines is ~30K tokens: deep enough to read the depth cost, small enough to
  # fit 65536 with room for the answer (a request that does not FIT is a 400, not a
  # measurement). The separators are the two CHARACTERS backslash-n, not real
  # newlines: a raw newline inside a JSON string is a control character and the
  # serve answers 400 "Invalid control character" (paid for on the first run).
  PAD=$(for n in $(seq 1 1500); do printf 'Line %d: the station keeper logged wind from the %s at %02d minutes past.\\n' "$n" \
    "$(printf 'north south east west northeast southwest' | cut -d' ' -f$((n % 7 + 1)))" "$((n % 60))"; done)
  probe deep "{\"model\":\"deepseek-v4.1-flash-1017\",\"messages\":[{\"role\":\"user\",\"content\":\"Below is a log. Answer with the exact wording of Line 1207 and nothing else.\\n\\n$PAD\"}],\"max_tokens\":48,\"temperature\":0,\"stream\":false,\"chat_template_kwargs\":{\"enable_thinking\":false}}"
  sudo -n kill "$SRV" 2>/dev/null
  sleep 5
fi

marker "PROBE_DONE"
