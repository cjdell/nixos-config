# HELPER — `machines/gw/ups.nix`'s dispatcher text: the shell script NUT's
# `upssched` runs as CMDSCRIPT, kept as a *string*, not a derivation.
#
# `ups.nix`'s `assertions` compare this text with `upsschedConfText` at eval
# time, so an eval that read the finished derivation would *build* it, and
# `gw` must never compile during an evaluation (AGENTS.md rule 22). The
# header in `ups.nix`'s `# --- the pager ---` section owns the contract:
# `--no-block` because `upsmon` must not block mid-callback, root because
# `upsmon` is root, and one argument because `eventNames` has the
# measurement. Split 2026-12-19: `ups.nix` crossed 1000 lines (rule 26),
# and the dispatcher text is the one block with no unit dependency — it
# only reads the event names, `stateDir`, `fleetUnit`, the two debounce
# intervals and `graceSeconds`, `DATA` and `pkgs`.
#
# `upsName`, `stateDir`, `fleetUnit` and the eight `ev…` names arrive as
# arguments so this file cannot drift from `ups.nix`'s bindings: the same
# `assertions` that refuse an `upssched.conf` rule with no dispatcher arm
# also see the strings these names interpolate into.
{
  pkgs,
  config,
  DATA,
  upsName,
  stateDir,
  fleetUnit,
  graceSeconds,
  wallDebounceSeconds,
  commDebounceSeconds,
  evOutage,
  evLowBattery,
  evShutdown,
  evObserving,
  evBatteryConfirmed,
  evRestored,
  evCommLost,
  evCommConfirmed,
}: let
  upsTriggerText = ''
    #!${pkgs.runtimeShell} $@
    set -u

    # One argument, the event name (`eventNames` has the measurement).  Anything
    # else this is handed is a finding, so it is logged rather than guessed at.
    event="''${1:-}"
    argc=$#
    matched=0

    reason=""
    start=0
    notice=""
    priority=info
    pager=1
    # The debounce markers: `observed` is written at the first `ONBATT`,
    # `confirmed` when the debounce timer expired.  An `ONLINE` that finds
    # `observed` and no `confirmed` saw a flicker nobody was warned about, and
    # posts no restore notice.
    ${pkgs.coreutils}/bin/mkdir -p ${stateDir}
    case "$event" in
      # The grace timer expired: still on battery after ${toString graceSeconds}s.
      # The one event that arrives with no `$UPSNAME` behind it, being a timer.
      ${evOutage})
        matched=1
        reason=outage-grace-expired
        start=1
        priority=crit
        ;;
      # NUT says the battery is nearly empty.  The grace period is over, whatever
      # the clock says.
      ${evLowBattery})
        matched=1
        reason=low-battery
        start=1
        priority=crit
        ;;
      # upsmon reached its own power-off decision.  Same sequence, different
      # witness; `ups-watchdog` treats it as "already late".
      ${evShutdown})
        matched=1
        reason=upsmon-shutdown
        start=1
        priority=crit
        ;;
      # The notices.  Each is one message to every server and to this box's own
      # terminals, and all go through one unit: the body is written to
      # ${stateDir}/notice, the unit reads it back.  A per-event unit would be
      # three units whose ExecStart lines differ by one sentence, and three ways
      # to deploy a message that disagrees with another.
      ${evObserving})
        # The instant of the drop only: the permanent record above keeps it, and
        # nothing else.  The wall waits for the debounce timer's arm below, and
        # the Slack pager skips this run too — it posts a state, and the state is
        # not yet confirmed.  The countdown itself is *not* debounced: the grace
        # timer started at this `ONBATT`, two lines up in the conf.
        matched=1
        pager=0
        ${pkgs.coreutils}/bin/touch ${stateDir}/observed
        ;;
      ${evBatteryConfirmed})
        matched=1
        ${pkgs.coreutils}/bin/touch ${stateDir}/confirmed
        notice="POWER OUTAGE DETECTED|On battery at $(${pkgs.coreutils}/bin/date -u '+%Y-%m-%dT%H:%M:%SZ'), confirmed ${toString wallDebounceSeconds}s after the mains dropped.|The servers will sync (flush their write caches) in ${toString graceSeconds}s. Nothing here powers anything off, this box included: everything on the UPS keeps running until mains return, or until the UPS's battery is empty and it cuts its own load.|On gw: 'systemctl stop ups-fleet-shutdown' stops it; 'journalctl -fu ups-watchdog' watches it."
        ;;
      ${evRestored})
        matched=1
        # A flicker: mains came back inside the debounce window, so no console
        # ever saw the outage begin, and a restore notice for a warning nobody
        # got is the noise the debounce exists to stop.  The log keeps both rows
        # either way, and the pager still runs: its channel line is a state.
        if [ -e ${stateDir}/observed ] && [ ! -e ${stateDir}/confirmed ]; then
          notice=""
        else
          notice="MAINS RESTORED|Utility power is back at $(${pkgs.coreutils}/bin/date -u '+%Y-%m-%dT%H:%M:%SZ').|If nothing had been switched off, that is all: the outage timer was cancelled and there is nothing to do.|If the sequence did run, the servers synced; nothing was powered off anywhere, gw included. If the mains stayed out long enough for the UPS to empty, the UPS cut its own outlets and everything on them died with it; they answer to their own autostart when AC returns. A box still off after five minutes means the UPS has not let its load back up: press the button on the front of the UPS, then power on gw, nas, services1, services2, aibox in that order — everything but gw needs its DNS.|'journalctl -u ups-fleet-shutdown' on gw says which case you are in."
        fi
        ;;
      ${evCommLost})
        # The instant, logged only.  The countdown cancels immediately (that is
        # the safety half, two lines up in the conf); the notice waits for the
        # comm-debounce timer's arm below.  A deploy restart of the NUT units
        # lands here every time this box is switched.
        matched=1
        pager=0
        ;;
      ${evCommConfirmed})
        matched=1
        # Re-check before speaking: if `upsc` can read the UPS again, there is
        # nothing to tell anybody and the log row above is the whole record.
        if ${config.power.ups.package}/bin/upsc ${upsName}@localhost ups.status >/dev/null 2>&1; then
          printf '%s\n' "event $event: the UPS is readable again after ${toString commDebounceSeconds}s — no notice was broadcast" \
            | ${pkgs.systemd}/bin/systemd-cat -t ups-watchdog -p info
          pager=0
        else
          notice="UPS UNREACHABLE|gw cannot read the UPS: the re-check after ${toString commDebounceSeconds}s failed at $(${pkgs.coreutils}/bin/date -u '+%Y-%m-%dT%H:%M:%SZ').|The outage countdown was cancelled: nothing will be powered off on the strength of a UPS we are not reading.|If mains really are gone, this box is now running on battery with no clock on it: 'journalctl -u upsdrv -u upsd' on gw."
        fi
        ;;
      *)
        ;;
    esac

    if [ "$matched" = 0 ]; then
      # Loud, and nonzero, and it says what it was actually handed: this branch is
      # where a dispatcher/`AT`-line seam disagreement lands, and the first version
      # of it logged `warning` and exited 0 — which is how "no event has ever been
      # handled" looked like a healthy boot.  argv goes out verbatim because the
      # only useful thing a reader can do with this line is compare it to the conf.
      printf '%s\n' "unhandled event: argc=$argc argv=[$1] UPSNAME=[''${UPSNAME:-}] — nothing was started; check the AT lines in /etc/nut/upssched.conf against $0" \
        | ${pkgs.systemd}/bin/systemd-cat -t ups-watchdog -p err
      exit 1
    fi

    # The permanent record, written **before any unit starts**.  NUT's notification callback is the
    # only component in this design that sees the *instant* of a transition — `upsc` on a timer
    # answers "what is it now", and the pager's stamp answers "what did it last deliver" — so this
    # line is the only dated record of the mains dropping, and a box that dies mid-sequence still has
    # the instant on disk.  One `>>` per event: append only, never `install`/`mv`/`tee`, because
    # `machines/gw/lease-reader.nix` is the receipt for what replacing a path does to a writer.
    # `written_by` is the parent's own command name, so a line `upssched` caused reads `upssched`, one
    # `upsmon`'s SHUTDOWNCMD caused reads `upsmon`, and one a person caused by running this script by
    # hand reads `bash` — the record says which of the two it is serving (rule 31).  The file holds
    # **rows only**: the column names belong to the reader's header (`/ups-events.csv`), because a
    # header line in the data file is a non-row every reader must special-case, and counting the one
    # the dispatcher writes as `malformed` would make a healthy file report an unreadable line.
    ${pkgs.coreutils}/bin/mkdir -p ${DATA.logDir}
    printf '%s,%s,%s,%s\n' \
      "$(${pkgs.coreutils}/bin/date +%s)" \
      "$(${pkgs.coreutils}/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')" \
      "$event" \
      "$(cat /proc/$PPID/comm 2>/dev/null || echo unknown)" \
      >> ${DATA.logFile}

    # The pager's two inputs, in the directory the notice already lives: which event this is,
    # and the text for it. `ups-alert.service` reads both back, so one composition serves two
    # audiences. The pager is started `--no-block` and nothing `requires` it: a webhook that
    # cannot be dialled must not stop a sync, and an assertion below refuses the day it becomes a
    # dependency of the shutdown path (docs/follow-ups.md states that rule).
    printf '%s\n' "$event" > ${stateDir}/event

    if [ -n "$notice" ]; then
      # `|` is the line separator: the notice file's first line is the headline
      # and the rest is the body (`ups-watchdog`'s notice_text does the split).
      printf '%s\n' "$notice" | ${pkgs.coreutils}/bin/tr '|' '\n' > ${stateDir}/notice
      printf '%s\n' "event $event: broadcasting to the fleet" \
        | ${pkgs.systemd}/bin/systemd-cat -t ups-watchdog -p info
      ${pkgs.systemd}/bin/systemctl start --no-block ups-notice.service
    fi

    if [ "$start" = 1 ]; then
      ${pkgs.coreutils}/bin/mkdir -p ${stateDir}
      # This box's own write caches, flushed before anyone else is told to sync.
      # If mains never return, gw dies when the UPS's battery is empty; a flushed
      # journal is the difference between that cut and a filesystem accident.  The
      # unit syncs the fleet over ssh; syncing self here keeps "sync is the only
      # verb this feature ever runs" true for every machine it touches.
      ${pkgs.coreutils}/bin/sync
      # One line, no trailing punctuation: `ups-watchdog` reads the reason file's
      # first line verbatim, and a stray `\n` here (which is what a `%s\\n` in an
      # indented Nix string writes) lands in `--reason` and reads as "unknown".
      printf '%s\n' "$reason" > ${stateDir}/reason
      printf '%s\n' "event $event: starting ${fleetUnit}.service (reason $reason)" \
        | ${pkgs.systemd}/bin/systemd-cat -t ups-watchdog -p "$priority"
      ${pkgs.systemd}/bin/systemctl start --no-block ${fleetUnit}.service
    fi

    # Both audiences, after both decisions are recorded. The pager answers for a building that
    # has nobody in it, so it gets the event even when there is nothing to `wall` —
    # except the bare `ONBATT`: a flicker's state is not a state to post, and the
    # debounce event feeds the pager the confirmed one 10 s later.
    if [ "$pager" = 1 ]; then
      ${pkgs.systemd}/bin/systemctl start --no-block ${DATA.unit}.service
    fi
  '';
in
  upsTriggerText
