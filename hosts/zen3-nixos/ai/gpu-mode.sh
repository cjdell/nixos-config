# gpu-mode — hand zen3-nixos' R9700 (32 GiB) to exactly ONE thing at a time.
#
# Installed via ./gpu-mode.nix (writeShellScriptBin; PATH comes from there —
# systemctl, curl, amd-smi, coreutils, sed).
#
# A mode switch stops the previous owner first: a lease, not a hint. That is
# deliberate — with strata.service merely idle its auto-load would take the
# whole VRAM back on the next Pi/Recallium request mid-game, so sd/game mode
# STOP it. (If an LLM reload ever happens next to a running sd lease, Strata's
# before_load hook stops sd-server first — see ./strata.nix — so the two
# never fight over VRAM. The sd-gate era's cooperative /v1/unload eviction
# died with the gate on 2026-11-06; the lease is unit state, full stop.)
#
# Mode changes run through sudo; wheel is passwordless on this box
# (common/system.nix), so gpu-mode never prompts.

set -u

SUDO=/run/wrappers/bin/sudo
STATUS=http://127.0.0.1:8080/v1/status
CHAT=http://127.0.0.1:8080/v1/chat/completions
SD_HEALTH=http://127.0.0.1:8085/v1/models
TOTAL_VRAM_MB=32624
# gpu-mode records which lease is active here. ./strata-swap.py (the :8080
# shim) reads it before it loads a model on behalf of the VIRTUAL model
# `r9700-current`: "the llm lease is idle" and "the card belongs to Flux or a
# game" both look like "no engine is running" from outside, and only the first
# may be woken. Written before the units move, so there is never a window
# where a half-switch reads as the previous lease.
LEASE=/var/lib/gpu-mode/lease
# The LLM units behind the strata-swap shim on :8080 (./strata.nix): the
# primary (config.ai.strataModel) first, then one per other selectable model
# (Qwen3.6-35B-A3B, the Coder IQ1_M, ...). ./gpu-mode.nix bakes the list in
# from the same Nix list that builds the units, so a model added to the swap
# table is stopped on a lease switch without touching this script; the
# fallback covers running the script bare.
read -r -a LLM_UNITS <<< "${GPU_MODE_LLM_UNITS:-strata}"
# The idle-card default can be a non-Strata swap engine (currently Radiance).
DEFAULT_UNIT=${GPU_MODE_DEFAULT_UNIT:-strata}

usage() {
  cat <<'EOF'
gpu-mode — give the R9700 to exactly one thing at a time

  gpu-mode            who holds the card right now (default)
  gpu-mode llm        the default LLM lane (Pi sessions, Recallium,
                      strata.ai / llm.ai / 192.168.49.50 endpoints). Starts
                      the DEFAULT model (ai.defaultSwapEngine, or the Strata
                      primary when that option is null); every other selectable
                      model in the strata-swap table is picked per-request through
                      :8080 — a request naming it swaps the engines
                      (./strata-swap.py), costing a multi-minute model load, and
                      'gpu-mode llm' puts the default back.
  gpu-mode sd         FLUX.1-schnell on stable-diffusion.cpp (./sd-server.nix)
                      web UI http://192.168.49.50/sd/  (https://sd.ai.chrisdell.info)
  gpu-mode game       free the GPU for gaming  (aliases: free, off)

Modes are a lease: switching STOPS the previous owner, interrupting anything
mid-run (status shows what is in flight first, and llm/sd switches ask before
interrupting a live Strata turn when run interactively).

While sd/game mode is active the LLM endpoints are DOWN by design, so
background traffic cannot silently reload the 90 GB model into VRAM mid-game.
'gpu-mode llm' starts the engine again and waits until the model is loaded —
that load is multi-minute (~60 GiB of RAM; the box is sluggish while it runs).
'gpu-mode sd' likewise waits until sd-server answers /v1/models: loading the
18 GB of flux weights takes a minute or two (fast once the page cache is warm).

Nothing loads at boot (no engine has wantedBy) — the first request pays
the model load, or 'gpu-mode llm' starts the default explicitly.
EOF
}

free_mib() {
  # amd-smi metric -m prints "free_vram": { "value": N, "unit": "MB" }
  amd-smi metric -m --json 2>/dev/null | tr -d ' \n' \
    | sed -n 's/.*"free_vram":{"value":\([0-9]*\).*/\1/p' | head -1
}

json_field() { # top-level key of /v1/status; prints nothing while Strata is down
  # FIRST match wins, old greedy sed printed nothing: the status JSON carries
  # the key names again inside nested objects (a later "model" holds a dict),
  # and s/.*"key":\(...\)/ anchors at the LAST occurrence, which the value
  # character class cannot parse. The top-level keys all appear before any
  # nested repeat, so head -1 is the top level.
  local j
  j=$(curl -s -m 5 "$STATUS" 2>/dev/null) || true
  [ -n "$j" ] || return 0
  printf '%s' "$j" | tr -d ' \n' \
    | grep -oE "\"$1\":(\"[^\"]*\"|[-0-9.]+|true|false|null)" | head -1 \
    | sed "s/^\"$1\"://; s/^\"//; s/\"$//"
}

strata_loaded() { [ "$(json_field loaded)" = true ]; }

sd_ready() { curl -sf -m 3 "$SD_HEALTH" -o /dev/null 2>/dev/null; }

is_on() { systemctl is-active --quiet "$1"; }

set_lease() { # $1 = llm | sd | game
  $SUDO mkdir -p "$(dirname "$LEASE")" 2>/dev/null
  printf '%s\n' "$1" | $SUDO tee "$LEASE" >/dev/null
}

read_lease() { cat "$LEASE" 2>/dev/null || echo "llm (never switched)"; }

wait_free() { # $1 = wanted free MiB, $2 = max seconds
  local want=$1 limit=$2 waited=0 got
  while :; do
    got=$(free_mib)
    [ -n "$got" ] || { echo "  (amd-smi did not answer; skipping the VRAM check)"; return 0; }
    [ "$got" -ge "$want" ] && { echo "  VRAM free: ${got} MiB of ${TOTAL_VRAM_MB}"; return 0; }
    if [ "$waited" -ge "$limit" ]; then
      echo "  VRAM free: ${got} MiB after ${limit}s — something still holds the card (check gpu-mode status)"
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

warn_llm_inflight() {
  local n ans
  n=$(json_field in_flight)
  [ -n "$n" ] && [ "$n" != 0 ] || return 0
  echo "warning: Strata has $n request(s) in flight — switching interrupts them." >&2
  if [ -t 0 ] && [ -t 1 ]; then
    printf 'continue? [y/N] '
    read -r ans
    case "$ans" in
      y | Y) ;;
      *)
        echo aborted
        exit 1
        ;;
    esac
  fi
}

mode_status() {
  local se f lease u s states="" llm_active=0
  se=$(systemctl is-active sd-server 2>/dev/null) || true
  for u in "${LLM_UNITS[@]}"; do
    s=$(systemctl is-active "$u" 2>/dev/null) || true
    states+="$u=$s "
    [ "$s" = active ] && llm_active=1
  done
  f=$(free_mib)
  lease="game — nothing holds the card (take it back: gpu-mode llm)"
  [ "$se" = active ] && [ "$llm_active" = 0 ] && lease="sd (Flux-schnell)"
  [ "$llm_active" = 1 ] && lease="llm (Strata)"
  echo "R9700 lease : $lease"
  echo "  written to : $LEASE = $(read_lease)  (what strata-swap's virtual model reads before it loads one)"
  if [ "$llm_active" = 1 ]; then
    local ld fl md
    ld=$(json_field loaded)
    fl=$(json_field in_flight)
    md=$(json_field model)
    echo "  llm       : active via strata-swap (:8080) — model: ${md:-not answering}"
    echo "             loaded: ${ld:-?}, in flight: ${fl:-?}"
    echo "             units : ${states}(swap on request; gpu-mode llm = default)"
  else
    echo "  llm       : $states"
  fi
  if [ "$se" = active ]; then
    if sd_ready; then
      echo "  sd-server : active — Flux-schnell ready, UI: http://192.168.49.50/sd/  (:8085)"
    else
      echo "  sd-server : active — loading flux weights (~18 GB), UI comes up after"
    fi
  else
    echo "  sd-server : $se"
  fi
  echo "  VRAM      : ${f:-?} MiB free of ${TOTAL_VRAM_MB} MiB"
}

mode_llm() {
  local was u waited=0
  set_lease llm
  was=$(systemctl is-active "$DEFAULT_UNIT" 2>/dev/null) || true
  # The llm lease is one engine, and strata-swap holds the choice: if another
  # model is live, "llm" means the DEFAULT back, so stop every other LLM unit
  # (like any other mode switch — an in-flight generation is interrupted,
  # warning first).
  for u in "${LLM_UNITS[@]}"; do
    [ "$u" = "$DEFAULT_UNIT" ] && continue
    if is_on "$u"; then
      warn_llm_inflight
      echo "handing the LLM lease back to the default model (stopping $u)..."
      $SUDO systemctl stop "$u"
    fi
  done
  echo "handing the R9700 to the default LLM lane ($DEFAULT_UNIT; stopping sd-server)..."
  $SUDO systemctl stop sd-server
  $SUDO systemctl start "$DEFAULT_UNIT"
  # A serve layer that is already active with an UNLOADED engine (SD evicted
  # it) starts the model only on the next request: send a 1-token warm-up so
  # 'gpu-mode llm' really means "ready when this command returns".
  if [ "$was" = active ] && ! strata_loaded; then
    (curl -s -m 10 -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d '{"messages":[{"role":"user","content":"ready"}],"max_tokens":1}' "$CHAT" 2>/dev/null) &
  fi
  echo "waiting for the model (multi-minute: ~60 GiB RAM + expert-cache fill)..."
  while :; do
    if strata_loaded; then
      echo "Default LLM lane ready — the endpoints live again (:8080, /v1/chat/completions)."
      return 0
    fi
    if ! is_on "$DEFAULT_UNIT"; then
      # The shim may have swapped the default out seconds after starting it:
      # a request naming another model is a legitimate swap, and 'gpu-mode llm'
      # losing that race is not a failure — the card is still on the LLM lease,
      # only the resident model moved. Report it instead of crying.
      for u in "${LLM_UNITS[@]}"; do
        if is_on "$u" && strata_loaded; then
          echo "a request naming another model swapped the default out: $u is live ($(json_field model)) — the LLM lease holds, :8080 answers."
          return 0
        fi
      done
      echo "ERROR: $DEFAULT_UNIT.service is not active — journalctl -u $DEFAULT_UNIT" >&2
      return 1
    fi
    [ $((waited % 30)) -eq 0 ] && echo "  ${waited}s ... loaded: $(json_field loaded)"
    if [ "$waited" -ge 900 ]; then
      echo "still loading after 15 min — watch: journalctl -fu $DEFAULT_UNIT"
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

mode_sd() {
  set_lease sd
  warn_llm_inflight
  echo "handing the R9700 to Flux-schnell (stopping Strata — LLM endpoints go down)..."
  $SUDO systemctl stop "${LLM_UNITS[@]}"
  wait_free 20000 60 || return 1
  $SUDO systemctl start sd-server
  echo "waiting for flux to load (~18 GB; minutes on a cold page cache)..."
  local waited=0
  while :; do
    if sd_ready; then
      break
    fi
    if ! is_on sd-server; then
      echo "ERROR: sd-server.service is not active — journalctl -u sd-server" >&2
      echo "(ConditionPathExists fails until scripts/fetch-flux-schnell.sh has run?)" >&2
      return 1
    fi
    [ $((waited % 30)) -eq 0 ] && echo "  ${waited}s ..."
    if [ "$waited" -ge 900 ]; then
      echo "still loading after 15 min — watch: journalctl -fu sd-server"
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  cat <<'EOF'
SD lease active — FLUX.1-schnell (4-step, guidance 1).
  web UI : http://192.168.49.50/sd/   (https://sd.ai.chrisdell.info)
  API    : POST http://192.168.49.50/sd-api/sdapi/v1/txt2img
The model stays loaded while the lease is held; 'gpu-mode llm|game' gives the
card back. 4 steps / cfg 1 / euler is the schnell recipe (the UI defaults).
Pi / Recallium / strata.ai stay down until 'gpu-mode llm'.
EOF
}

mode_game() {
  set_lease game
  warn_llm_inflight
  echo "freeing the R9700 (stopping Strata + sd-server — anything mid-run is interrupted)..."
  $SUDO systemctl stop "${LLM_UNITS[@]}" sd-server
  wait_free 20000 60
  echo "the card is yours: 32 GiB of VRAM, plus the ~60 GiB of RAM Strata held."
  echo "gpu-mode llm gives it back to the AI stack."
}

cmd="${1:-status}"
case "$cmd" in
  llm) mode_llm ;;
  sd) mode_sd ;;
  game | free | off) mode_game ;;
  status) mode_status ;;
  help | --help | -h) usage ;;
  *)
    usage
    exit 2
    ;;
esac
