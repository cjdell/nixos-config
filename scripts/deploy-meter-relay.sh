#!/usr/bin/env bash
# deploy-meter-relay.sh — deploy the crates/meter-relay-rs crate to grafton-router.
#
# meter-relay-rs now lives IN this repo (crates/meter-relay-rs) and is built by
# the root flake: hosts/grafton-router/services/meter-relay.nix calls its
# nix/package.nix with this repo's nixpkgs + the `crane` input. There is no path
# input and no separate flake.lock entry to refresh any more — editing the crate
# and rebuilding is the whole loop.
#
# The one trap that remains is that Nix reads this repo through the *git*
# fetcher: tracked files (modified or not) and staged files are visible, but a
# file that is merely untracked is NOT. A new .rs/.tsx/.nix file must therefore
# be `git add`ed (staging is enough) or the build fails on a file that is
# plainly in the working tree.
#
#   1. sanity-check the crate checkout (warn about untracked NEW files)
#   2. note the currently-deployed store path (from the live unit)
#   3. evaluate the new store path from the working tree
#   4. stop only if NEITHER the crate (ExecStart) NOR the unit environment
#      changed (--force to switch anyway). An env-only edit to meter-relay.nix
#      — a tuned threshold — leaves ExecStart identical, so comparing the binary
#      path alone used to report "unchanged" and skip the switch it needed.
#   5. sudo nixos-rebuild switch --flake .
#   6. sudo nixos-confirm — grafton-router has autoRollback (see AGENTS.md)!
#   7. verify the unit runs the new path and the dashboard answers on :8484
#
# Usage: ./scripts/deploy-meter-relay.sh [options]
#   --no-rebuild   evaluate and report only; do not switch anything
#   --force        switch even when the store path did not change
#   -h|--help      show this help
#
# Run WITHOUT sudo (sudo is used internally for the rebuild + confirm), from
# this repo's checkout ON grafton-router. A switch only affects the machine it
# runs on, so the script refuses to rebuild anywhere else (--no-rebuild still
# works there).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

CRATE="$REPO_ROOT/crates/meter-relay-rs"
HOST="grafton-router"
EXEC_START_ATTR=".#nixosConfigurations.${HOST}.config.systemd.services.meter-relay.serviceConfig.ExecStart"

DO_REBUILD=1
FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --no-rebuild) DO_REBUILD=0 ;;
    --force) FORCE=1 ;;
    -h | --help)
      sed -n '2,36p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "unknown option: $1 (try --help)" >&2
      exit 2
      ;;
  esac
  shift
done

say() { printf '\n== %s\n' "$*"; }

exec_start() {
  # stdout only: nix prints its evaluation warnings on stderr
  nix eval --raw "$EXEC_START_ATTR" 2>/dev/null
}

# The unit's inline environment — the whole `plant` from meter-relay.nix, as a
# sorted list of KEY=VALUE strings. ExecStart alone misses env-only changes
# (see the header, step 4).
SERVICE_CFG_ATTR=".#nixosConfigurations.${HOST}.config.systemd.services.meter-relay.serviceConfig.Environment"

# The environment the live unit runs with, normalized to sorted KEY=VALUE lines.
unit_env_deployed() {
  [ -e /etc/systemd/system/meter-relay.service ] || return 0
  sed -n 's/^Environment=\(.*\)$/\1/p' /etc/systemd/system/meter-relay.service | LC_ALL=C sort
}

# The working tree's environment, or "__eval_failed__" when it cannot be read
# (no jq, or a failed eval) so the caller falls back to the crate-only
# comparison instead of mistaking an unreadable eval for "changed".
unit_env_worktree() {
  command -v jq >/dev/null 2>&1 || {
    echo "__eval_failed__"
    return
  }
  local json
  json="$(nix eval --json "$SERVICE_CFG_ATTR" 2>/dev/null)" || {
    echo "__eval_failed__"
    return
  }
  jq -r '.[]' <<<"$json" | LC_ALL=C sort
}

# The path the currently-deployed unit runs (empty if the unit is absent, e.g.
# on a machine that is not grafton-router).
deployed_path() {
  [ -e /etc/systemd/system/meter-relay.service ] || return 0
  sed -n 's|^ExecStart=\(/nix/store/[^ ]*\)$|\1|p' /etc/systemd/system/meter-relay.service | head -1
}

# --- 1. the crate checkout ----------------------------------------------------
[ -d "$CRATE/src" ] || {
  echo "ERROR: $CRATE does not look like the meter-relay-rs crate" >&2
  exit 1
}
say "crate $CRATE"
if [ -n "$(git -C "$REPO_ROOT" status --porcelain --untracked-files=all -- "$CRATE" | grep '^??' || true)" ]; then
  echo "WARNING: untracked files in the crate — Nix cannot see them (the flake"
  echo "         is read through the git fetcher = tracked + staged only)."
  echo "         \`git add\` any new source file:"
  git -C "$REPO_ROOT" status --porcelain --untracked-files=all -- "$CRATE" | grep '^??' || true
fi

# --- 2. what is deployed now --------------------------------------------------
cd "$REPO_ROOT"
old="$(deployed_path)"
if [ -n "$old" ]; then
  say "currently deployed: $old"
else
  say "no live unit found (nothing deployed yet / not on $HOST)"
fi

# --- 3./4. evaluate the working tree and compare ------------------------------
new="$(exec_start)"
say "from working tree:  $new"

# Unchanged only if BOTH the crate (ExecStart) and the plant environment match
# what is deployed. Env-only edits (a tuned threshold in meter-relay.nix) change
# neither the crate nor ExecStart — that is precisely what must still deploy.
crate_unchanged=1
[ "$old" = "$new" ] || crate_unchanged=0

env_unchanged=1
env_new="$(unit_env_worktree)"
if [ "$env_new" = "__eval_failed__" ]; then
  echo "(note: could not read the unit environment — comparing the crate only, as before)"
else
  # The live unit file also carries vars NixOS injects into EVERY unit (PATH,
  # LOCALE_ARCHIVE, TZDIR) that serviceConfig.Environment never lists. Compare
  # only the keys the working tree actually sets, so those injected vars can
  # never cause a spurious "changed" on every run.
  env_keys="$(cut -d= -f1 <<<"$env_new" | LC_ALL=C sort -u)"
  env_live="$(unit_env_deployed | LC_ALL=C sort)"
  env_live_relevant="$(
    awk -F= 'NR == FNR { k[$1]; next } ($1 in k)' \
      <(printf '%s\n' "$env_keys") <(printf '%s\n' "$env_live")
  )"
  if [ "$env_live_relevant" != "$env_new" ]; then
    env_unchanged=0
  fi
fi

if [ "$crate_unchanged" -eq 1 ] && [ "$env_unchanged" -eq 1 ] && [ "$FORCE" -eq 0 ]; then
  echo "meter-relay unit is unchanged (crate + environment) — nothing to deploy."
  echo "(re-run with --force to switch anyway)"
  exit 0
fi

if [ "$crate_unchanged" -eq 0 ]; then say "crate changed"; fi
if [ "$env_unchanged" -eq 0 ]; then say "plant environment changed"; fi

if [ "$DO_REBUILD" -eq 0 ]; then
  echo "--no-rebuild so stopping here."
  exit 0
fi

# --- 5. switch ----------------------------------------------------------------
if [ "$(hostname)" != "$HOST" ]; then
  echo "ERROR: refusing to \`nixos-rebuild switch\` on $(hostname) — that would" >&2
  echo "       switch THIS machine, not $HOST. Re-run on $HOST (or pass" >&2
  echo "       --no-rebuild to only report here)." >&2
  exit 1
fi

say "nixos-rebuild switch --flake ."
sudo nixos-rebuild switch --flake "$REPO_ROOT"

# --- 6. confirm (autoRollback would otherwise rebuild + reboot) ---------------
if command -v nixos-confirm > /dev/null 2>&1; then
  say "nixos-confirm"
  sudo nixos-confirm
else
  echo "WARNING: nixos-confirm not on PATH — confirm the generation manually!" >&2
fi

# --- 7. verify ----------------------------------------------------------------
say "verifying"
live="$(deployed_path)"
printf 'unit ExecStart : %s\n' "$live"
printf 'service        : %s\n' "$(systemctl is-active meter-relay)"
if [ "$live" = "$new" ]; then
  echo "✓ the unit runs the newly built crate"
else
  echo "✗ unit still points elsewhere — expected $new" >&2
  exit 1
fi

# Startup discovery listens on the serial endpoints for a few seconds before
# anything is served, so the dashboard is *expected* to be silent for the first
# ~3 s after activation. Poll for it rather than treating that window as a
# failed deploy.
dashboard=""
for _ in $(seq 1 20); do
  if dashboard="$(curl -fsS --max-time 5 http://127.0.0.1:8484/api/status 2>/dev/null)"; then
    break
  fi
  sleep 1
done

if [ -n "$dashboard" ]; then
  printf '%s\n' "$dashboard" | head -c 120
  echo
  echo "✓ dashboard answering on :8484"
  if curl -fsS --max-time 5 http://127.0.0.1:8484/api/connections >/dev/null; then
    echo "✓ /api/connections answering (see the dashboard's /#/diagnostics page)"
  else
    echo "✗ /api/connections did not answer" >&2
    exit 1
  fi
else
  echo "✗ dashboard did not answer on :8484 within 20 s" >&2
  exit 1
fi
