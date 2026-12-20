# gpu-mode — hand kabylakeitx-nixos' RTX 2060 (6 GiB) to exactly ONE thing.
#
# Installed via ./gpu-mode.nix (writeShellScriptBin; PATH comes from there —
# systemctl, curl, grep, coreutils; nvidia-smi resolves from the system
# profile via the NVIDIA driver module).
#
# A mode switch stops the previous owner first: a lease, not a hint — same
# rule as hosts/zen3-nixos/ai/gpu-mode.sh. fah-client's GPU slot holds VRAM
# while folding, and llama-qwen4 pins 24.5 GB of CPU-resident experts +
# 5.4 GiB of VRAM; the two cannot coexist on this card, so the losing unit
# is stopped, not paused.
#
# Mode changes run through sudo; wheel is passwordless on this box
# (common/system.nix), so gpu-mode never prompts.

set -u

SUDO=/run/wrappers/bin/sudo
LLM=llama-qwen4
FAH=fah-client
HEALTH=http://127.0.0.1:8181/health
URL=http://192.168.49.55:8181/

usage() {
  cat <<'EOF'
gpu-mode — give the RTX 2060 to exactly one thing at a time

  gpu-mode            who holds the card right now (default)
  gpu-mode llm        Qwen4-35B-A3B (ik_llama.cpp, UD-IQ2_XS, 131K text,
                      --jinja tools): web UI + OpenAI API at
                        http://192.168.49.55:8181/
                      stops folding@home first, then waits for the model to
                      actually load (3-8 min cold: 24.5 GB through DDR4-2400).
  gpu-mode fah        Folding@home (./folding.nix) — stops the LLM server.
  gpu-mode off        free the GPU (aliases: free, game)

Modes are a lease: switching STOPS the previous owner, interrupting anything
mid-run (an in-flight work unit returns to FAH; an in-flight generation is
simply lost). Neither tenant loads at boot by this module — 'gpu-mode llm'
is how you ask for the model, and 'gpu-mode fah' is how you hand the card
back to the heater.

Measured on this card (docs/ik-llama-cuda-build.md): 30 t/s sustained
decode (768 MiB cache; 22.9 t/s at the 512 MiB cliff), 35 t/s burst
@ 131K, ~94 tok/s prefill (PCIe 3.0 bound — a full 131K prompt is
~23 min), needle recall correct, tools work. Text-only since 2026-12-20.
EOF
}

is_on() { systemctl is-active --quiet "$1"; }

vram_used() {
  nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null | head -1
}

wait_health() { # $1 = max seconds
  local limit=$1 waited=0
  while :; do
    if curl -sf -m 3 "$HEALTH" -o /dev/null 2>/dev/null; then
      echo "  model loaded, /health answers — VRAM: $(vram_used) MiB used"
      return 0
    fi
    if ! is_on "$LLM"; then
      echo "ERROR: $LLM.service is not active — journalctl -u $LLM" >&2
      return 1
    fi
    [ $((waited % 30)) -eq 0 ] && echo "  ${waited}s ... (cold load is 3-8 min: 24.5 GB model + graph warmup)"
    if [ "$waited" -ge "$limit" ]; then
      echo "still loading after ${limit}s — watch: journalctl -u $LLM -f" >&2
      return 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

mode_status() {
  local l f
  l=$(systemctl is-active "$LLM" 2>/dev/null) || true
  f=$(systemctl is-active "$FAH" 2>/dev/null) || true
  echo "RTX 2060 lease:"
  if [ "$l" = active ]; then
    if curl -sf -m 3 "$HEALTH" -o /dev/null 2>/dev/null; then
      echo "  llm  : active — Qwen4-35B-A3B ready: $URL"
    else
      echo "  llm  : active — still loading (journalctl -u $LLM -f)"
    fi
  else
    echo "  llm  : $l"
  fi
  echo "  fah  : $f"
  echo "  VRAM : $(vram_used) MiB used (of ~5751 usable)"
}

mode_llm() {
  if is_on "$FAH"; then
    echo "handing the RTX 2060 to Qwen4 (stopping folding@home — the WU returns to FAH)..."
    $SUDO systemctl stop "$FAH"
  fi
  # The ad-hoc `systemd-run --unit=llama-qwen4-play` unit (the original play
  # URL) binds the same :8181 — stop it if present so the managed service can.
  $SUDO systemctl stop llama-qwen4-play 2>/dev/null || true
  $SUDO systemctl start "$LLM"
  wait_health 1200 || return 1
  cat <<EOF

LLM lease active — Qwen4-35B-A3B (UD-IQ2_XS, 131K text, tools).
  web UI : $URL
  API    : http://192.168.49.55:8181/v1/chat/completions (OpenAI, --jinja tools)
Folding is stopped; 'gpu-mode fah' gives the card back to the heater.
EOF
}

mode_fah() {
  if is_on "$LLM"; then
    echo "handing the RTX 2060 back to folding@home (stopping llama-server)..."
    $SUDO systemctl stop "$LLM"
  fi
  $SUDO systemctl start "$FAH"
  echo "Folding@home lease active — Web Control: http://192.168.49.55:7396/"
}

mode_off() {
  echo "freeing the RTX 2060 (stopping both tenants)..."
  $SUDO systemctl stop "$LLM" "$FAH"
  echo "card idle: $(vram_used) MiB used. gpu-mode llm|fah to claim it."
}

cmd="${1:-status}"
case "$cmd" in
  llm) mode_llm ;;
  fah) mode_fah ;;
  off | free | game) mode_off ;;
  status) mode_status ;;
  help | --help | -h) usage ;;
  *)
    usage
    exit 2
    ;;
esac
