#!/usr/bin/env bash
# confirm-generation.sh — the one verb that says "this box has decided to stay".
#
# `nixos-confirm` (upstream, `/run/current-system/sw/bin/nixos-confirm`) is only two
# actions: `systemctl stop auto-rollback.{service,timer}` and move the
# `system-good` symlink to `/run/current-system`.  It never touches the
# systemd-boot default entry or the `system` profile, so a switch, a rollback,
# or the rollback timer's own `switch-to-configuration boot` can leave the
# bootloader booting a *different* generation than the one marked good.
# Measured 2026-12-19 on services1, during the NIC-transplant boot pass:
# an unconfirmed generation re-armed `auto-rollback.timer` on every boot
# (`[Install] WantedBy=timers.target`), `switch-to-configuration boot` moved
# `system-good` and the default entry to the old 813 while the `system`
# profile stayed on the unconfirmed 815, and the box rebooted into 815 every
# five minutes — boots -2, -1 and 0 all carried `init=` of the same
# unconfirmed store path, and only `nixos-confirm` broke the cycle.  A box
# that reboots into the unconfirmed generation keeps re-arming the timer,
# which is how a bad switch turns into a loop that outruns sshd on a
# service-heavy boot.
#
# This script closes that gap without patching the upstream unit: after
# `nixos-confirm` it writes the confirmed generation's own BLS entry id into
# the systemd-boot default (`LoaderEntryDefault`), then refuses with a
# nonzero exit unless all four pointers agree.  The systemd-boot `switch`
# action of `switch-to-configuration` already sets the default to the new
# generation, so the pin is belt-and-braces on the ordinary path and the
# *repair* on the rollback path.
#
# Run it as root (`sudo bash common/confirm-generation.sh`), in the same
# shell invocation as the switch that armed the timer (AGENTS.md rule 4).
# `bootctl` is called by absolute path because the GOLDEN RULE's sudo PATH
# does not always carry it (`docs/nix-dev-workflow.md`, the `/run/wrappers`
# line).
set -euo pipefail

NIXOS_CONFIRM=/run/current-system/sw/bin/nixos-confirm
BOOTCTL=/run/current-system/sw/bin/bootctl
PROFILE=/nix/var/nix/profiles/system
GOOD=/nix/var/nix/profiles/system-good
ENTRIES=/boot/loader/entries
EFIVARS=/sys/firmware/efi/efivars
SYSTEMD_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f

run() {
  echo "+ $*" >&2
  "$@"
}

run "$NIXOS_CONFIRM"

cur=$(readlink -f /run/current-system)
good=$(readlink -f "$GOOD")
prof=$(readlink -f "$PROFILE")

if [ "$cur" != "$good" ]; then
  echo "MISMATCH: the running generation is not the one marked good" >&2
  echo "  current: $cur" >&2
  echo "  good:    $good" >&2
  exit 1
fi

if [ "$cur" != "$prof" ]; then
  echo "MISMATCH: the 'system' profile points elsewhere" >&2
  echo "  current: $cur" >&2
  echo "  profile: $prof" >&2
  exit 1
fi

# The BLS entry whose `options` line boots this exact store path.  NixOS
# names the entry `nixos-<sha>.conf`; `bootctl set-default` takes the stem.
# The scan runs **after** `set-default`: `switch-to-configuration switch`
# regenerates the entries (`systemd-boot-generator`), so the entry file
# looked up beforehand can already be stale by the time confirm runs.
entry=""
for f in "$ENTRIES"/nixos-*.conf; do
  if grep -q "init=$cur" "$f" 2>/dev/null; then
    entry=$(basename "$f" .conf)
    break
  fi
done
if [ -z "$entry" ]; then
  echo "no BLS entry under $ENTRIES boots $cur" >&2
  echo "  the box cannot boot the generation it just confirmed" >&2
  exit 1
fi

run "$BOOTCTL" set-default "$entry"

# Read the pin back off the firmware.  `bootctl list`'s `(default)` column
# follows `/boot/loader/loader.conf`'s `default nixos-*` glob, which resolves
# to the highest `version` — the *newest* entry, even one `set-default` just
# overrode.  `LoaderEntryDefault` is the value systemd-boot itself prefers
# over the config file, so it is the only honest read of what the next boot
# selects.  It is a UTF-16LE string behind the 4-byte EFI attribute header.
# Trim the four attribute bytes **first**, then strip the UTF-16 NUL halves:
# the attribute bytes themselves contain NULs, and `tr` before `sed` would
# eat them and mis-count the prefix.
default=$(cat "$EFIVARS/LoaderEntryDefault-$SYSTEMD_GUID" 2>/dev/null | sed 's/^....//' | tr -d '\0')
if [ "$default" != "$entry" ]; then
  echo "MISMATCH: the bootloader default is '$default', not '$entry'" >&2
  exit 1
fi

if systemctl is-active --quiet auto-rollback.timer; then
  echo "auto-rollback.timer is STILL ACTIVE — the net is not disarmed" >&2
  exit 1
fi

echo "confirmed: current, system profile, system-good and the boot default all"
echo "  point at $cur"
echo "  boot entry: $entry; timer stopped"
