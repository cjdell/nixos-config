# gpu-mode — hand kabylakeitx-nixos' RTX 2060 (6 GiB) to exactly ONE thing.
#
# Installed via ./gpu-mode.nix (writeShellScriptBin; PATH comes from there —
# systemctl, curl, grep, coreutils; nvidia-smi resolves from the system
# profile via the NVIDIA driver module).
#
# A mode switch stops the previous owner first: a lease, not a hint — same
# rule as hosts/zen3-nixos/ai/gpu-mode.sh. fah-client's GPU slot holds VRAM
# while folding, and either llama-server lane pins the card; the two cannot
# coexist, so the losing unit is stopped, not paused.
#
# Mode changes run through sudo; wheel is passwordless on this box
# (common/system.nix), so gpu-mode never prompts.

set -u

SUDO=/run/wrappers/bin/sudo
LLM=llama-qwen4
DORY=dory2
FAH=fah-client
LLM_HEALTH=http://127.0.0.1:8181/health
LLM_URL=http://192.168.49.55:8181/
DORY_HEALTH=http://127.0.0.1:8080/health
DORY_URL=http://192.168.49.55:8080/

usage() {
  cat <<'EOF'
gpu-mode — give the RTX 2060 to exactly one thing at a time

  gpu-mode            who holds the card right now (default)
  gpu-mode llm        Qwen4-35B-A3B (ik_llama.cpp, UD-IQ2_XS, 131K text,
                      --jinja tools): web UI + OpenAI API at
                        http://192.168.49.55:8181/
                      stops Dory2 and folding@home first, then waits for the
                      model to actually load (3-8 min cold: 24.5 GB through
                      DDR4-2400).
  gpu-mode dory       Dory2.0-4B (DMix Q4_K_M, patched llama.cpp, 131K
                      context): web UI + OpenAI API at
                        http://192.168.49.55:8080/
                      stops Qwen4 and folding@home first, then waits for
                      /health. See docs/kabylakex-model-benchmarks.md for
                      the measured 131K coding and throughput results.
  gpu-mode fah        Folding@home (./folding.nix) — stops both LLM servers.
  gpu-mode off        free the GPU (aliases: free, game)

Modes are a lease: switching STOPS the previous owner, interrupting anything
mid-run (an in-flight work unit returns to FAH; an in-flight generation is
simply lost). No model loads at boot by this module — 'gpu-mode llm' or
'gpu-mode dory' is how you ask for a model, and 'gpu-mode fah' is how you hand
the card back to the heater.

Measured 2026-12-23 at 131K (docs/kabylakex-model-benchmarks.md):
Qwen4: 259.1 tok/s prefill / 48.5 tok/s decode on a 2443-token prompt.
Dory2: 803.2 tok/s prefill / 12.4 tok/s decode on a 2437-token prompt.
Both passed the Python and Rust coding smoke tests; see the doc for caveats.
EOF
}

is_on() { systemctl is-active --quiet "$1"; }

vram_used() {
  nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null | head -1
}

wait_health() { # $1 = unit, $2 = health URL, $3 = max seconds
  local unit=$1 health=$2 limit=$3 waited=0
  while :; do
    if curl -sf -m 3 "$health" -o /dev/null 2>/dev/null; then
      echo "  model loaded, /health answers — VRAM: $(vram_used) MiB used"
      return 0
    fi
    if ! is_on "$unit"; then
      echo "ERROR: $unit.service is not active — journalctl -u $unit" >&2
      return 1
    fi
    [ $((waited % 30)) -eq 0 ] && echo "  ${waited}s ... (waiting for model load)"
    if [ "$waited" -ge "$limit" ]; then
      echo "still loading after ${limit}s — watch: journalctl -u $unit -f" >&2
      return 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

stop_models() {
  $SUDO systemctl stop "$LLM" "$DORY" 2>/dev/null || true
  # The ad-hoc `systemd-run --unit=llama-qwen4-play` unit (the original play
  # URL) binds the same :8181 — stop it whenever another tenant takes over.
  $SUDO systemctl stop llama-qwen4-play 2>/dev/null || true
}

stop_fah() {
  if is_on "$FAH"; then
    echo "stopping folding@home (the WU returns to FAH)..."
  fi
  # Stop even when the unit is activating/failed: a stale FAH start must not
  # be allowed to compete with the model we are about to launch.
  $SUDO systemctl stop "$FAH"
}

mode_status() {
  local l d f
  l=$(systemctl is-active "$LLM" 2>/dev/null) || true
  d=$(systemctl is-active "$DORY" 2>/dev/null) || true
  f=$(systemctl is-active "$FAH" 2>/dev/null) || true
  echo "RTX 2060 lease:"
  if [ "$l" = active ]; then
    if curl -sf -m 3 "$LLM_HEALTH" -o /dev/null 2>/dev/null; then
      echo "  llm  : active — Qwen4-35B-A3B ready: $LLM_URL"
    else
      echo "  llm  : active — still loading (journalctl -u $LLM -f)"
    fi
  else
    echo "  llm  : $l"
  fi
  if [ "$d" = active ]; then
    if curl -sf -m 3 "$DORY_HEALTH" -o /dev/null 2>/dev/null; then
      echo "  dory : active — Dory2.0-4B ready: $DORY_URL"
    else
      echo "  dory : active — still loading (journalctl -u $DORY -f)"
    fi
  else
    echo "  dory : $d"
  fi
  echo "  fah  : $f"
  echo "  VRAM : $(vram_used) MiB used (of ~5751 usable)"
}

mode_llm() {
  if is_on "$DORY"; then
    echo "handing the RTX 2060 to Qwen4 (stopping Dory2)..."
  fi
  $SUDO systemctl stop "$DORY"
  stop_fah
  $SUDO systemctl stop llama-qwen4-play 2>/dev/null || true
  $SUDO systemctl start "$LLM"
  wait_health "$LLM" "$LLM_HEALTH" 1200 || return 1
  cat <<EOF

LLM lease active — Qwen4-35B-A3B (UD-IQ2_XS, 131K text, tools).
  web UI : $LLM_URL
  API    : http://192.168.49.55:8181/v1/chat/completions (OpenAI, --jinja tools)
Dory2 and folding are stopped; 'gpu-mode dory|fah' changes the lease.
EOF
}

mode_dory() {
  if is_on "$LLM"; then
    echo "handing the RTX 2060 to Dory2 (stopping Qwen4)..."
  fi
  $SUDO systemctl stop "$LLM"
  stop_fah
  $SUDO systemctl stop llama-qwen4-play 2>/dev/null || true
  $SUDO systemctl start "$DORY"
  wait_health "$DORY" "$DORY_HEALTH" 600 || return 1
  cat <<EOF

DORY lease active — Dory2.0-4B (DMix Q4_K_M, 131K context).
  web UI : $DORY_URL
  API    : http://192.168.49.55:8080/v1/chat/completions
Qwen4 and folding are stopped; 'gpu-mode llm|fah' changes the lease.
EOF
}

mode_fah() {
  if is_on "$LLM" || is_on "$DORY"; then
    echo "handing the RTX 2060 back to folding@home (stopping llama-server)..."
  fi
  stop_models
  $SUDO systemctl start "$FAH"
  echo "Folding@home lease active — Web Control: http://192.168.49.55:7396/"
}

mode_off() {
  echo "freeing the RTX 2060 (stopping all tenants)..."
  stop_models
  $SUDO systemctl stop "$FAH"
  echo "card idle: $(vram_used) MiB used. gpu-mode llm|dory|fah to claim it."
}

cmd="${1:-status}"
case "$cmd" in
  llm) mode_llm ;;
  dory | dory2) mode_dory ;;
  fah) mode_fah ;;
  off | free | game) mode_off ;;
  status) mode_status ;;
  help | --help | -h) usage ;;
  *)
    usage
    exit 2
    ;;
esac
