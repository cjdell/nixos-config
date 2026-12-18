# ups: the UPS on this box's USB port, and what a power cut does to the network.
#
# What is attached, read off the machine on 2026-10-28 (`lsusb`,
# `/sys/bus/usb/devices/2-1.2/`, `journalctl -k`):
#
#     usb 2-1.2   idVendor=051d idProduct=0002   American Power Conversion
#     Back-UPS XS 1400U  FW:926.T2 .I USB FW:T2   serial 4B1836P34201
#     hid-generic 0003:051D:0002.0005: hiddev97,hidraw4
#
# Two facts about that device shape everything below.  **It is HID-only**: there
# is no serial half, no `usblp`, and — unlike a laptop battery — it will never
# appear in `/sys/class/power_supply` or in `upower`, because Linux has no
# in-kernel driver for APC's HID UPS protocol.  `hid-generic` claims it and stops
# there, which is why `power.ups` (NUT) has to own the `/dev/hidrawN` node under it —
# the reading that made this file say `hidraw4` was taken on 2026-10-28, and on
# 2026-11-25 the same UPS answered as `hiddev96,hidraw2`: **the hidraw number follows
# the order of the bus, so it is a fact about what else shares the hub (the Realtek
# gigabit adapter and the RT5370 that serve the WAN backup), never a fact about the
# UPS.** Never hardcode it, and never treat a changed number as "the UPS moved".  The kernel's own HID power-supply handling is not an alternative, it
# is the thing that leaves `/sys/class/power_supply` empty.
#
# **And it is on `gw`.** Not on a service box: on the machine that answers DNS
# and DHCP for every device in the building, holds the network's certificate and
# terminates every vhost (`docs/router-front-door-migration.md`), and dials the
# AAISP tunnel through which all IPv6 leaves.  A router that dies hard takes the
# *name resolution, the leases and the default route* of boxes that are still
# drawing current, and `common/nas.nix`'s NFS clients with them.  That is the
# whole reason this file is a policy module and not just `power.ups.enable =
# true`: NUT can shut down *the box it runs on*, and the correct shutdown for
# this network is an ordered one that starts at the far end.
#
# **And it can be *on the bus* and still be unread at the moment this file's units
# start.** Measured 2026-11-25 during `just deploy gw`: the activation died with
# status 4 on `upsdrv.service` (`upsdrvctl … No matching HID UPS found`) at 16:46:33,
# while the kernel printed that same UPS arriving on the bus at 16:48:29 — two minutes
# later. `crates/wan-manager` and `uhubd` (docs/wan-manager-2026-11-09.md) take the
# USB link and put it back as they work the WAN backup, so `upsdrv`'s start races that
# window. The consequence for a deploy of *this* box is rule 4's worst shape and no
# recipe can see it: `/run/current-system` becomes the new generation, the activation
# dies at the end, the recipe exits non-zero so the confirm never runs, `system-good`
# stays on the previous generation, and `auto-rollback.timer` is `active` — a five-minute
# countdown to rebooting the network's router. Read the failing unit's **name**, then
# `sudo nixos-confirm` (docs/follow-ups.md carries the receipts and the re-verify). `upsc
# apc`, not an empty `--failed` list, is the proof the UPS is alive.
#
#
# # --- `wall`, and the pager that reaches an empty building --------------------------
#
# The notices below go to terminals. A building with nobody in it reads none of them, so the same
# text has a second audience: `ups-alert.service`, in this file, posts it to the network's alert
# channel through the webhook `./sops.nix` renders to `/run/secrets/slack_url`. §3b of
# `docs/ups-and-fleet-shutdown.md` owns why the pager is its own unit, why it is not a gatus row,
# and why it must never be a dependency of anything that powers a machine off. The assertion below
# refuses a unit that `wants` or `requires` it.
#
## Who decides what
#
# | Question | Owner | Why there |
# | --- | --- | --- |
# | is the UPS discharging? | NUT (`usbhid-ups` → `upsd` → `upsmon`) | protocol |
# | for how long before acting? | `upssched`, in the generated `upssched.conf` below | it is the one component that survives a restart, and `AT ONLINE * CANCEL-TIMER` is the semantics we want: a two-minute flicker must never take the building down |
# | does the box still have mains *now*? | `ups-watchdog`'s re-check (advisory, `crates/ups-watchdog/src/plan.rs`) | a lost `ONLINE` notification must not be a power-off; and a broken `upsc` must not be a battery-to-zero |
# | how long must the mains stay out before the wall speaks? | `upssched`'s debounce timer, in the generated `upssched.conf` | flickers were walling the building for drops under 10 s |
# | how long must the UPS be unreadable before the wall speaks? | `upssched`'s comm-debounce timer, and a live `upsc` re-check inside `ups-trigger` before the broadcast | every deploy of this box restarts the NUT units, and the restart race was walled to the whole building two seconds after `COMMBAD` |
# | whom do we tell, in what order? | `ups-watchdog`, from `shutdownTargets` below | NUT has never heard of the rest of the network |
# | what a person who is not at a keyboard sees | `ups-alert.service`, from the same text the dispatcher writes | `wall` reaches a terminal only. The pager posts a state once, until the state changes. §3b owns the two rules. |
# | what ever cuts the power? | nothing this sequence sends: the UPS drops its load only when its battery is empty, and returns it with mains (amended 2026-12-18) | §5 of the doc |
#
# **There is deliberately one countdown in this design, and it is not in Rust.** A
# second countdown to act would be a second countdown to disagree with.  Since
# 2026-12-18 there are two more `upssched` timers, and neither decides anything
# about power: the wall's 10 s battery debounce (`wallDebounceSeconds` below) and
# its 60 s comm debounce (`commDebounceSeconds`).  Both were measured the day they
# were added: a mains flicker at 10:17:37 recovered 5 s later and walled every
# console anyway, and a deploy at 14:23:31 walled the building with `UPS
# UNREACHABLE` two seconds into the NUT unit-restart race while mains were fine.
#
# ## What it deliberately does not do
#
# * **It powers nothing off, including this box (2026-12-18).**  The sequence ends
#   at the syncs: `--no-poweroff` is in the unit's argv (an assertion below refuses
#   a deploy without it), the killpower flag is never written, and the driver's
#   `allow_killpower` directive is gone.  The reason is §7c's measurement, not
#   taste: on 2026-12-12 `gw` reached S5 through this path, sat dark from 14:11 to
#   14:41, and a person pressed its power button, while every box the UPS hard-cut
#   self-booted within a minute of mains.  A router this sequence cannot bring back
#   is worse than a router that stays on until the UPS runs out.
# * **No `upsmon` state machine of its own on this box.** `upsmon` is enabled
#   because it is the supported client of `upsd` and the thing that raises the
#   notifications `upssched` reacts to — but its `SHUTDOWNCMD` is pointed at the
#   same unit `upssched` is, so `upsmon` deciding, the timer deciding and a human
#   deciding all arrive at one sequence. Two ways to power off a router is the
#   same class of mistake as two DHCP servers.
# * **No NUT clients on the other boxes.** They are told over ssh, with the same
#   hop key `common/ssh-hop.nix` gives every ssh on the box (rule 32).  Serving `upsd`
#   to the LAN would mean the fleet's shutdown depends on this box's TCP stack
#   being healthy at exactly the moment it may not be, and `openFirewall` stays
#   false for the same reason (`assertions` below refuse a `LISTEN` line).
# * **Nothing in the list is on the NAS's or Proxmox's power supply, and this
#   module does not know whose it is.** `nas` and `monster1` are excluded on
#   purpose: one is TrueNAS (not a flake machine, its own shutdown verb) and the
#   other hosts VMs this flake does not own.  If either is on the same UPS as
#   `gw`, it needs its own answer and `docs/follow-ups.md` has the item.
#   **Amended 2026-12-12, the operator's reading of the strips: the NAS *is* on
#   this UPS's battery outlets (`docs/ups-and-fleet-shutdown.md` §7c) — the
#   exclusion stands (TrueNAS' own verb), and `monster1` is still unconfirmed.**
#
# ## Deploying and proving it
#
# This box holds `nix.settings.max-jobs = 0`, so the crate below compiles on
# aibox and is copied back, like every other derivation here (AGENTS.md rule 22).
# After the switch:
#
#     sudo systemctl status upsdrv upsd upsmon upssched   # the NUT chain is up
#     sudo upsc apc@localhost                              # the UPS answers
#     sudo upsc apc@localhost ups.status                   # OL, or OB
#     just ups-alert-status                                # what the pager last posted, and what it reads now
#     just ups-log                                         # every mains drop/restore this box has ever dated
#     just ups-alert-test                                  # one message to the channel, for real
#     just ups-drill                                       # the whole sequence, run for real
#                                                          # except that it switches nothing off
#     cat /run/current-system/etc/systemd/system/ups-fleet-shutdown.service
#
# That last one is AGENTS.md rule 10 and it is not ceremony: the flags below go
# through systemd's quoting, and `upssched.conf` is generated.
#
# And read `docs/ups-and-fleet-shutdown.md` first if you are about to change the
# grace period, the target list, or anything that touches the UPS's load: it has
# the battery maths, the recovery-on-mains question, and what was measured rather
# than assumed about `shutdown.return` on this model.
{
  config,
  lib,
  pkgs,
  CRANE,
  ...
}: let
  HOSTS = import ../../common/hosts.nix;
  VLANS = import ../../common/vlans.nix;

  # The event names, the pager's words, the two directories and the pager's unit name: one table
  # (`./ups-events-data.nix`), read by the file that writes them from `CMDSCRIPT` and by the file that
  # reads them and posts them. The assertion below refuses the day the names this file builds are not
  # exactly the keys of that table.
  DATA = import ./ups-events-data.nix;

  # The name in `/etc/nut/ups.conf`, and therefore in `upsc <name>@localhost`, `upsmon`'s MONITOR line
  # and every log line this feature produces. One string, one place, in the table both files read.
  upsName = DATA.upsName;

  # The group that may read `DATA.logFile`, taken from `./conntrack-reader.nix`'s own option rather
  # than spelled again — the same group and the same reasoning as `./lease-reader.nix`, because the
  # group means "the dashboard's read-only inputs". The assertion below refuses an evaluation that
  # names a group no module creates, which would otherwise fail an activation on the network's router.
  logGroup = config.users.groups.conntrack-readers.name;

  # Every event this box answers, named once here.  `upssched.conf` EXECUTEs these
  # names (or starts a timer that expires into one) and `upsTrigger` has a `case`
  # arm per name, and the `assertions` below refuse the day the two halves stop
  # agreeing — which they had, in a sense, at the first deploy: the names matched
  # each other perfectly and the *argument convention* did not, so every event fell
  # through to "unhandled", logged a warning, and exited 0.  Upssched, upsmon and
  # systemd all recorded a success.  A name-only review could not have found that;
  # the reading of a real journal did, so see §6's drill before trusting any of it.
  #
  # The contract `upssched` keeps, measured on this NUT 2.8.4 with a throwaway
  # CMDSCRIPT and a five-second timer (the man page reads as two arguments and the
  # first draft of this file believed it):
  #
  #   * **one** argument.  `$1` is the `EXECUTE` name, or the *timer* name when a
  #     timer expires.  There is no `$2`.
  #   * `$UPSNAME` is set for an `EXECUTE` and **empty on the timer path** — the
  #     timer path being the outage countdown this module exists for.  Nothing
  #     load-bearing may read it, so the dispatcher uses `$1` alone.
  evOutage = "${upsName}-outage";
  evLowBattery = "${upsName}-low-battery";
  evShutdown = "${upsName}-shutdown";
  # The two names that carry a meaning beyond a label — which event opens a mains interval and which
  # closes it — come from the shared table, because `./network-status.nix` passes the *same* two
  # strings to `crates/network-status` to summarise the log by. The others are this file's own.
  evObserving = DATA.dropEvent;
  evRestored = DATA.restoreEvent;
  # The wall's debounce event.  `ONBATT` arms a timer of `wallDebounceSeconds`;
  # `ONLINE` cancels it; only the timer's expiry writes a notice.  A timer's
  # expiry name is its timer name (the contract measured above), so the
  # dispatcher needs a `case` arm for it — the assertions below refuse it if the
  # conf fires a name the dispatcher has no arm for.
  evBatteryConfirmed = "${upsName}-battery-confirmed";
  evCommLost = "${upsName}-comm-lost";
  # The comm-debounce event: `COMMBAD` arms it, `COMMOK` cancels it, and when it
  # expires the dispatcher re-checks `upsc` before telling anybody.
  evCommConfirmed = "${upsName}-comm-lost-confirmed";
  eventNames = [evOutage evLowBattery evShutdown evObserving evBatteryConfirmed evRestored evCommLost evCommConfirmed];

  # Seconds the outage has to last before the fleet goes.  Sized for a flicker
  # and a generator start, not for an outage: the XS 1400U carrying a router and
  # nothing else has tens of minutes of runtime, and 300 s of that is not what
  # the number is buying.  The cost of it being wrong in the *other* direction
  # is the network staying up until the battery is empty and `gw` dying mid-write
  # — which is why `LOWBATT` below ignores the grace period entirely.
  # docs/ups-and-fleet-shutdown.md has the runtime arithmetic.
  #
  # **Amended 2026-12-12 — the sequence now *syncs* the fleet, it does not
  # power it off** (`--remote-command` below, and `cli.rs`'s
  # `DEFAULT_REMOTE_COMMAND` carries the why).  Two real outages (2026-11-28,
  # 2026-12-12) ended the same way: the ssh half reached nobody because the
  # switch dies with the mains, `killpower` dropped the load anyway, and the
  # one box that *had* ridden the outage on battery — `services1`, postgres, on
  # a battery outlet by the operator's own reading — was hard-cut mid-write by
  # the design's last step.  `sync` costs nothing, returns an honest exit 0
  # (a `systemctl poweroff` hop closes its own session, so 255 could only ever
  # mean "probably"), and converts the unavoidable killpower cut from a
  # filesystem accident into a journal-safe one.  What it does *not* fix is the
  # physical trio §7c names: the unpowered switch, `gw`'s attested-but-failed
  # autostart, and the 2018 pack.
  graceSeconds = 300;

  # Seconds the UPS must stay on battery before the wall speaks.  This is a
  # filter on notices, not a countdown to anything: the grace period above is
  # the only timer that decides.  The one mains drop yet in the permanent log
  # (2026-12-18, 10:17:37) recovered in 5 s and still put `POWER OUTAGE
  # DETECTED` on every console; 10 s is the smallest number that stops that
  # class of notice while keeping a real outage announced immediately.
  wallDebounceSeconds = 10;

  # Seconds the UPS must stay unreadable before the `UPS UNREACHABLE` notice is
  # allowed to reach a console.  Longer than the battery debounce on purpose: the
  # flap this buys back is not a power event but the unit-restart race every
  # deploy of this box creates (`upsmon`'s first poll loses the driver socket);
  # measured 2026-12-18 14:23:31, that race walled every console two seconds after
  # `COMMBAD` while mains were fine.  60 s is comfortably longer than any restart
  # and still short enough that a genuinely dead driver gets reported.
  commDebounceSeconds = 60;

  # Whom to tell, in the order they are told.  **This order is the file's
  # opinion and it is load-bearing:** services1 is the database, the NAS's NFS
  # client and every container; services2 is a second engine; aibox is a build
  # box whose work survives being interrupted but whose store should not be
  # interrupted mid-copy.  `gw` is *not* in the list — see `selfAddresses`.
  shutdownTargets = [
    "services1"
    "services2"
    "aibox"
  ];

  # Addresses that are this box.  `common/hosts.nix` calls the router `router`
  # and the machine's hostname is `gw`, and every VLAN's gateway address is also
  # here, because a hop to 10.3.2.1 from 10.3.2.1 is the same bug with a
  # different spelling.  AGENTS.md rule 27 is the receipt for why "ssh to the
  # box you are on" is a *silent* success rather than an error: the hop key is
  # authorized on every box including this one, so the only guard that works is
  # the one that refuses by address.
  selfAddresses = lib.unique ([
      HOSTS.router
      "127.0.0.1"
    ]
    ++ (map (v: v.ipv4) VLANS));

  # Consumers use `lib.getExe' upsWatchdog "ups-watchdog"`: crane-built crates
  # set no `meta.mainProgram`, and `lib.getExe` errors without one.
  upsWatchdog = CRANE.crate {
    pname = "ups-watchdog";
    version = "0.1.0";
    member = "ups-watchdog";
  };

  # The password NUT's client authenticates with, in the world-readable store.
  #
  # It is **not a secret**, and that claim rests on exactly one thing: `upsd`
  # listens on loopback only (`assertions` below refuse a `LISTEN`, and
  # `openFirewall` is never set), so the only process that can present it is
  # `upsmon` on this box. Writing it as a sops secret would be honest about a
  # credential that does not exist — and would hide the real trigger: the moment
  # any second box becomes a NUT *client*, this string protects something, the
  # assertion has to be deleted to get there, and that is the edit that should
  # make you look at `docs/authentik-container-migration.md`-sized care instead.
  nutPasswordFile = pkgs.writeText "nut-upsmon-password" "gw-loopback-only";

  # NUT's POWERDOWNFLAG: the file `ups-killpower.service` waits for at shutdown.
  # One path, three readers — `upsmon.conf`, that unit's `ConditionPathExists=`,
  # and `ups-watchdog --killpower-flag`, which is what arms it on the grace-timer
  # path (where `upsmon` never reaches its own power-off state and so never writes
  # it).  NUT's installed `system-shutdown/nutshutdown` hook is a fourth reader and
  # the backstop: it calls `upsdrvctl shutdown` iff `upsmon -K` finds this file.
  #
  # The flag is therefore the thing that says "this shutdown was decided by the
  # battery", and it is on tmpfs so a boot cannot inherit one.  What it triggers —
  # the driver actually cutting the load — is gated separately by
  # `allow_killpower` in the driver directives above, which is **armed**, and
  # `docs/ups-and-fleet-shutdown.md` §5 says what that means for getting the
  # building back and what is still unmeasured about it.
  powerDownFlag = "/run/killpower";

  stateDir = DATA.eventDir;

  # --- the pager ---------------------------------------------------------------
  #
  # The pager is `./ups-alert.nix`, and the names, the words and the two directories it works from are `./ups-events-data.nix`. The two files meet in `stateDir`: `CMDSCRIPT` writes the event and the notice there, and the pager reads both back. `docs/ups-and-fleet-shutdown.md` §3b owns why the pager is a unit of its own, why it is not a gatus row, and why a state is posted once until the state changes. The table of what a reader sees is in `./ups-alert.nix`.

  # The dispatcher: NUT's one entry point into the fleet.
  #
  # `upssched` calls CMDSCRIPT with the event name as its only argument (see
  # `eventNames` for the measurement and for why both halves are generated from one
  # table), and `upsmon`'s SHUTDOWNCMD is a shell line that passes that same name
  # explicitly, so the two entry points arrive identically.
  #
  # `--no-block` is not a style choice.  This script runs as a child of `upsmon`
  # inside a notification callback: if it waited for the whole sequence — five
  # hops, a drain, a poweroff — `upsmon` would be blocked from reading the UPS
  # for the duration, and an `ONLINE` arriving then is worth nothing.
  #
  # It runs as root because `upsmon` does (see `power.ups.upsmon.user`), and it
  # needs root to start a system unit; `docs/ups-and-fleet-shutdown.md` says what
  # the unrooted version would cost.
  #
  # Kept as a string rather than handed straight to `writeShellScript` so the
  # `assertions` below can compare it with `upsschedConfText` at eval time — an
  # eval that reads either derivation would *build* it, and this box must never
  # compile during an evaluation (AGENTS.md rule 22).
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

  upsTrigger = pkgs.writeShellScript "ups-trigger" upsTriggerText;

  # `upssched.conf`.  The `START-TIMER`/`CANCEL-TIMER` lines are the whole outage
  # policy, and they are here rather than in Rust so that both timers — the
  # countdown to act, and the debounce that only decides when the wall may speak —
  # live beside the thing that raises the events.
  #
  # Every event name is an `ev…` binding from `eventNames`, and the `assertions`
  # below compare the two files, so a rule that fires into a dispatcher with no arm
  # for it cannot be deployed.  There is deliberately **no `DATADIR`**: it is not a
  # directive this `upssched` knows, and the first draft shipped one, which printed
  # `upssched.conf: invalid directive DATADIR` and `Encountered 1 config errors`
  # on the one path that has to work during a power cut.  What that means for
  # behaviour: the timer lives in the daemon's memory, so a `gw` reboot forgets an
  # outage in progress (the next `ONBATT` re-arms it, and `ONLINE` needs no timer).
  upsschedConfText = ''
    CMDSCRIPT ${upsTrigger}
    PIPEFN /run/nut/upssched.pipe
    LOCKFN /run/nut/upssched.lock

    # The outage timer: armed by ONBATT, disarmed by ONLINE, fires as the event
    # `${evOutage}` when it expires.  A second ONBATT while it runs does not
    # restart it (upssched refuses a duplicate timer), which is the behaviour we
    # want: the clock starts at the first sign of the outage.
    AT ONBATT * START-TIMER ${evOutage} ${toString graceSeconds}
    # The wall's debounce: `ONBATT` alone no longer writes a notice.  The notice
    # waits for ${toString wallDebounceSeconds}s of sustained battery and `ONLINE`
    # cancels it, so a flicker that recovers inside the window reaches no console
    # and no channel.  The countdown above is deliberately *not* debounced: a
    # 300 s grace is already sized for flickers, and delaying it would delay the
    # only clock that decides anything.
    AT ONBATT * START-TIMER ${evBatteryConfirmed} ${toString wallDebounceSeconds}
    AT ONBATT * EXECUTE ${evObserving}
    AT ONLINE * CANCEL-TIMER ${evOutage}
    AT ONLINE * CANCEL-TIMER ${evBatteryConfirmed}
    AT ONLINE * EXECUTE ${evRestored}

    # Low battery does not wait for the timer; it pre-empts it.
    AT LOWBATT * EXECUTE ${evLowBattery}

    # And if the UPS stops answering, both countdown timers are cancelled rather
    # than trusted: a UPS nobody can read cannot confirm an outage either.  A
    # countdown to powering off a network that is being driven by a UPS nobody is
    # reading is a worse failure than the hard-off it was preventing, and these
    # lines are where that is decided.  The *notice* is debounced: `COMMBAD` logs
    # the instant, the debounce timer fires after ${toString commDebounceSeconds}s,
    # and the dispatcher re-checks `upsc` before it speaks.  `COMMOK` cancels the
    # debounce directly, so the unit-restart race that every deploy of this box
    # creates never reaches a console.  The `AT TIMEDOUT` rules are gone because
    # this `upsmon` answers `Warning: invalid notify type [TIMEDOUT]` (measured
    # 2026-12-18): they could never fire.
    AT COMMBAD * CANCEL-TIMER ${evOutage}
    AT COMMBAD * CANCEL-TIMER ${evBatteryConfirmed}
    AT COMMBAD * EXECUTE ${evCommLost}
    AT COMMBAD * START-TIMER ${evCommConfirmed} ${toString commDebounceSeconds}
    AT COMMOK * CANCEL-TIMER ${evCommConfirmed}
  '';

  upsschedConf = pkgs.writeText "upssched.conf" upsschedConfText;

  # Seconds the notice has to be on the screen before the first hop.  The
  # intervention it is buying is one command (`systemctl stop
  # ups-fleet-shutdown`) typed by whoever reads the wall, so it is timed for a
  # human noticing a terminal and reaching for a keyboard — and it is deliberately
  # *not* generous: every second here is a second of battery spent deciding, and
  # an unattended building at 04:00 reads no walls.
  noticeDelay = 30;

  # The same window when the reason is `LOWBATT` or `upsmon`'s own decision:
  # at that point the countdown is the battery's, not ours.
  lateNoticeDelay = 5;

  # What gets run on the far side of a notice hop.  `wall -n` (no `--nobanner`
  # header of its own, since the message carries its own banner) under sudo
  # because `wall` writes to terminals it does not own, and `leigh-admin` has
  # passwordless sudo everywhere by `common/base.nix`.  The message itself travels
  # on stdin, so nothing user-influenced is ever interpolated into this string.
  #
  # The binary is named through `/run/current-system`, not `pkgs.util-linux`, and
  # that is the whole point: this string is executed **on the far side of the hop**,
  # where this box's store is not the authority.  Measured 2026-12-17 during the
  # fleet-wide nixpkgs bump: gw had moved to the new pin, services2 had not, and
  # `sudo -n /nix/store/<gw's util-linux hash>/bin/wall -n` answered `command not
  # found` on services2 — ssh exit 1, `ups-notice` exit 30, the switch reported a
  # failed unit, `nixos-confirm` never ran, and the router rolled back and rebooted
  # (docs/ups-and-fleet-shutdown.md).  `/run/current-system/sw/bin/wall` is the same
  # symlink on every box and resolves to that box's own util-linux, so a hop cannot
  # depend on the two boxes agreeing about a hash.
  wallCommand = "sudo -n /run/current-system/sw/bin/wall -n";

  # The flags both the shutdown and the notice need: how to hop, how to ask the
  # UPS, whom to hop to.  One list, because the notice and the poweroff must be
  # aimed at the same machines with the same key — two copies of an identity path
  # is how a fleet ends up being warned by one key and powered off by another.
  sharedArgs =
    [
      "--identity-file"
      # The same key `common/ssh-hop.nix` names in `/etc/ssh/ssh_config` for every
      # `Host` in `common/hosts.nix`, and for the same reason: root has it, and the public half
      # is authorized for `leigh-admin` on every box (`common/users.nix`).  Passed
      # by path; `ups-watchdog` never opens it, `ssh` does.
      "/home/leigh-admin/.ssh/agent-hop-key"
      "--ssh-user"
      "leigh-admin"
      "--ssh-bin"
      "${pkgs.openssh}/bin/ssh"
      "--upsc-bin"
      "${config.power.ups.package}/bin/upsc"
      "--ups"
      "${upsName}@localhost"
      "--status-timeout"
      "10"
      "--wall-command"
      wallCommand
      "--local-wall"
      "--local-wall-bin"
      "${pkgs.util-linux}/bin/wall"
      "--broadcast-timeout"
      "15"
      "--ssh-timeout"
      "30"
      "--connect-timeout"
      "5"
    ]
    ++ lib.concatMap (n: [
      "--host"
      "${n}=${HOSTS.${n}}"
    ])
    shutdownTargets
    # Both lists are built from `shutdownTargets`, so a notice cannot be sent to a
    # machine that will not be powered off, or the other way round.  The refusal
    # list is the belt to that brace: see `selfAddresses`.
    ++ lib.concatMap (a: ["--self-address" a]) selfAddresses;

  # The arguments of the two units.  Generated, never typed: the addresses come
  # from `common/hosts.nix` and the refusal list from `selfAddresses`, so neither
  # list can disagree with the table that moves the rest of the network.
  # The sequence powers nothing off since 2026-12-18, this box included: no
  # `--poweroff-bin`, no `--killpower-flag`, no settle before a poweroff that never
  # comes.  `--no-poweroff` is the crate's own flag (the drill has used it since the
  # first deploy), and an assertion below refuses the day it leaves this list.
  watchdogArgs = extra:
    [
      "run"
      "--reason-file"
      "${stateDir}/reason"
      "--no-poweroff"
      # The notice that goes out **before** the first hop.  The message names the
      # countdown, says exactly what the sync will do, and the unit then waits
      # `--notice-delay-seconds` before it touches anything: that window is the
      # whole value of the notice, and `--late-notice-delay-seconds` is what is left
      # of it when the battery is already on its way out.
      "--broadcast"
      "--broadcast-headline"
      "FLEET SYNC BEGINNING"
      "--broadcast-message"
      "gw is on battery and the grace period has run out."
      "--broadcast-message"
      "This router will ssh `sync` every server below — flushing their write caches — and sync its own."
      "--broadcast-message"
      "Nothing here powers anything off, this box included. Everything stays running until mains return, or until the UPS's battery is empty and the UPS cuts its own load."
      "--broadcast-message"
      "Grace: ${toString noticeDelay}s from the moment this message appeared."
      "--broadcast-message"
      "On gw: 'systemctl stop ups-fleet-shutdown' stops it here."
      # Explicit, not inherited from the crate default, so rule 10's read-back of
      # the rendered unit *shows* the verb: `systemctl show ups-fleet-shutdown
      # -p ExecStart` prints `sync`, and the drill prints it too.
      "--remote-command"
      "sync"
      "--notice-delay-seconds"
      (toString noticeDelay)
      "--late-notice-delay-seconds"
      (toString lateNoticeDelay)
      # The settle gap existed so the hops' round-trips finished before a poweroff.
      # There is no poweroff now, so the unit ends when the last hop returns.
      "--settle-seconds"
      "0"
    ]
    ++ sharedArgs
    ++ extra;

  # … and the notice's, which is the same shared list behind a different verb.
  noticeArgs =
    [
      "broadcast"
      "--notice-file"
      "${stateDir}/notice"
    ]
    ++ sharedArgs;

  fleetUnit = "ups-fleet-shutdown";
  # The event names the generated `upssched.conf` actually fires, read back out of
  # the text of the file before it is deployed: `AT <notify> <flags> <ACTION> <name>`
  # has the name in the fifth field, and that is the only shape used here.
  confEventNames = lib.unique (
    builtins.filter (n: n != "") (
      map (
        line: let
          fields = lib.strings.splitString " " line;
        in
          if builtins.length fields >= 5 && builtins.elemAt fields 0 == "AT"
          then builtins.elemAt fields 4
          else ""
      ) (lib.strings.splitString "\n" upsschedConfText)
    )
  );

  # …and the six expected from `upssched`.  The seventh, `evShutdown`, is not
  # an `AT` line at all: `upsmon` raises it through `SHUTDOWNCMD` when it reaches
  # its own power-off decision.
  expectedConfEvents = [evOutage evBatteryConfirmed evObserving evRestored evLowBattery evCommLost evCommConfirmed];
in {
  assertions = [
    {
      # The seam that broke at the first deploy was between these two generated
      # files, and it was invisible to reading either one: the names matched and the
      # argument convention did not, so every event fell through to "unhandled",
      # logged a warning and exited 0.  So: every name the conf fires must be a
      # known event *and* have a `case` arm; every known event must be fired by the
      # conf or by `SHUTDOWNCMD`; and the conf must fire exactly the six expected,
      # which is what catches the arm-without-a-rule direction too.
      assertion =
        (builtins.all (n: builtins.elem n eventNames) confEventNames)
        && (builtins.all (n: lib.strings.hasInfix "${n})" upsTriggerText) eventNames)
        && (builtins.sort builtins.lessThan confEventNames
          == builtins.sort builtins.lessThan expectedConfEvents);
      message = ''machines/gw/ups.nix: `upssched.conf` and the `ups-trigger` dispatcher disagree. The conf fires ${builtins.concatStringsSep ", " confEventNames}; the dispatcher has arms for ${builtins.concatStringsSep ", " eventNames}; the expected set is ${builtins.concatStringsSep ", " expectedConfEvents} plus ${evShutdown} from SHUTDOWNCMD. A name with no arm is an event that does nothing, silently — read the header of eventNames in this file before editing either side.'';
    }
    {
      # The names this file builds and the words the pager posts are one fact, split by job (rule 26), so
      # this is the guard that keeps them one fact. A name the dispatcher writes that the pager's table
      # does not have is a message the pager answers with a state word instead, and a key with no arm
      # here is an event that posts nothing at all.
      assertion =
        builtins.sort builtins.lessThan eventNames
        == builtins.sort builtins.lessThan (builtins.attrNames DATA.events);
      message = ''machines/gw/ups.nix: `eventNames` is ${builtins.toJSON eventNames} and `machines/gw/ups-events-data.nix` has ${builtins.toJSON (builtins.attrNames DATA.events)}. The two are not the same set.'';
    }
    {
      # `nutPasswordFile` lives in the world-readable store, which is only
      # acceptable while nothing outside this box can be asked to present it.
      assertion = config.power.ups.upsd.listen == [];
      message = ''power.ups.upsd.listen names a listener while power.ups.users.upsmon's password is a store path (see machines/gw/ups.nix): a reachable upsd turns that string into a credential, and it has to move to sops first.'';
    }
    {
      # The guard for the paragraph above: a store path in the remote command is a
      # claim about a generation the target box does not have.  During a fleet-wide
      # bump that is the normal case, not the exception.
      assertion = builtins.match "nix/store" wallCommand == null;
      message = ''machines/gw/ups.nix: `wallCommand` names a store path (${wallCommand}). `ups-watchdog` runs it on the *remote* box over ssh; a box still on another generation does not have that path, the hop exits 1, `ups-notice` exits 30, the switch reports a failed unit and the unconfirmed generation rolls itself back. Name the binary as /run/current-system/sw/bin/wall instead.'';
    }
    {
      assertion = config.power.ups.openFirewall or false == false;
      message = ''power.ups.openFirewall is set on the router. The fleet is told over ssh, so nothing needs 3493 open, and this box's firewall is the network's (machines/gw/firewall.nix).'';
    }
    {
      # The list is the policy; a name that is not in the address table is a
      # machine that will silently not be told, and "silently" is the failure.
      assertion = builtins.all (n: HOSTS ? ${n}) shutdownTargets;
      message = ''machines/gw/ups.nix: shutdownTargets names something common/hosts.nix does not have: ${builtins.concatStringsSep ", " (builtins.filter (n: !(HOSTS ? ${n})) shutdownTargets)}.'';
    }
    {
      # The permanent record's group belongs to ./conntrack-reader.nix. If that module stops being
      # imported, a tmpfiles rule naming a group nobody creates fails an activation on the network's
      # router, so refuse the evaluation and say why — the same refusal ./lease-reader.nix makes.
      assertion = config.users.groups ? ${logGroup};
      message = ''machines/gw/ups.nix: ${DATA.logFile} goes in group `${logGroup}`, which no module defines: ./conntrack-reader.nix owns it (imported by ./default.nix).'';
    }
    {
      # Belt to `selfAddresses`' braces: a hop to an address that is this box is a
      # sync aimed at the machine running the sequence, which the order table and
      # the plan both say never happens.
      assertion = !(builtins.elem "router" shutdownTargets) && !(builtins.elem "gw" shutdownTargets);
      message = ''machines/gw/ups.nix: the router must not be in shutdownTargets. Nothing is ever told over ssh to an address that is this box — see the header and crates/ups-watchdog/src/plan.rs.'';
    }
    {
      # The rule the feature lives by since 2026-12-18: the outage sequence syncs
      # and powers nothing off, this box included.  §7c of
      # `docs/ups-and-fleet-shutdown.md` is the measurement that retired gw's own
      # poweroff: `gw` reached S5 on 2026-12-12 and stayed dark for half an hour
      # while the boxes the UPS hard-cut self-booted.  If `--no-poweroff` ever
      # leaves `watchdogArgs`, that outcome comes back at 03:00 with the mains
      # still out.
      assertion = builtins.elem "--no-poweroff" (watchdogArgs []);
      message = ''machines/gw/ups.nix: ups-fleet-shutdown is being built without --no-poweroff. This box must not power itself off; read §5 and §7c of docs/ups-and-fleet-shutdown.md before changing that.'';
    }
    {
      # `usbhid-ups` on `port = auto` needs exactly one UPS-shaped device.  A
      # second one on this box's USB ports would make `auto` a guess; the pin is
      # the vendor/product pair read off the machine above.
      assertion = config.power.ups.ups.${upsName}.driver == "usbhid-ups";
      message = ''power.ups.ups.${upsName}.driver is not usbhid-ups, but everything in machines/gw/ups.nix (and the hidraw4 reading in its header) is about an APC HID-over-USB UPS.'';
    }
  ];

  # --- NUT ---------------------------------------------------------------------
  #
  # `standalone`: one UPS, this box, no NUT clients.  That is the mode's actual
  # definition and it is why nothing here opens a port — the fleet is powered off
  # over ssh, not over NUT.
  power.ups = {
    enable = true;
    mode = "standalone";

    # The driver reads `port = auto` from `/etc/nut/ups.conf`.  `vendor`/`product`
    # are left alone deliberately: `usbhid-ups` matches on the HID usage and this
    # box has one UPS, while the assertions above refuse the day that stops being
    # true.  `explore_delay`/`synchronous` are the two knobs to reach for if the
    # driver ever starts but reports nothing.
    ups.${upsName} = {
      driver = "usbhid-ups";
      port = "auto";
      description = "APC Back-UPS XS 1400U on usb 2-1.2 (serial 4B1836P34201)";
      # `sdorder` 0: this is the UPS that carries the router.  The order only
      # matters if NUT ever drops the load at a shutdown; since 2026-12-18 the
      # outage sequence never shuts this box down, so ups-killpower is inert and
      # the line is harmless continuity.
      shutdownOrder = 0;

      # No `allow_killpower` directive since 2026-12-18.  NUT never has to cut the
      # output, because nothing here ever shuts this box down: with no POWERDOWNFLAG
      # written, the nixpkgs `ups-killpower.service` and NUT's own
      # `/run/current-system/sw/lib/systemd/system-shutdown/nutshutdown` hook never
      # run, and `upsdrvctl shutdown` is never called.  The UPS still drops its load
      # when its battery is empty — that is hardware, not a driver flag — and
      # returns it with mains.  §5 of `docs/ups-and-fleet-shutdown.md` holds the
      # 2026-10-28 measurement that armed this flag and the 2026-12-18 §7c reading
      # that retired the power-off it was for.
    };

    # Loopback only.  Empty means "no LISTEN line", and NUT's built-in default is
    # 127.0.0.1 and ::1 — which is what the `assertions` above insist on.
    upsd.listen = [];

    users.upsmon = {
      passwordFile = toString nutPasswordFile;
      actions = ["report"];
      upsmon = "primary";
    };

    # `upsmon` is the only client `upsd` has, and it is the only thing that turns
    # a driver's flags into the notifications `upssched` counts on.  It runs as
    # root here so that its NOTIFYCMD/SHUTDOWNCMD children can start a system
    # unit: the alternative is a `systemd.path` unit woken by a marker file
    # written by `nutmon`, which is one more unit and one more race on the path
    # that has to work during a power cut.  nixpkgs' own module already runs
    # `upsd` as root (its TODO says so), so this box is not the place where that
    # gets decided.
    upsmon = {
      user = "root";
      group = "root";
      monitor.${upsName} = {
        system = "${upsName}@localhost";
        powerValue = 1;
        user = "upsmon";
        # `master`: this box is the one with the UPS, so it is the one that
        # decides. There are no NUT slaves on this network.
        type = "master";
      };
      settings = {
        MINSUPPLIES = 1;
        POWERDOWNFLAG = powerDownFlag;
        # NUT's own path to a power-off, redirected at the same unit `upssched`
        # starts. `upsmon` re-runs SHUTDOWNCMD every 5 s until the machine is
        # down, and `RemainAfterExit` on the unit is what makes the second and
        # third of those starts do nothing at all.
        SHUTDOWNCMD = "${upsTrigger} ${evShutdown}";
        # upsmon → upssched. The module sets this by default; it is stated
        # because everything above depends on it and a default is not a contract.
        NOTIFYCMD = "${config.power.ups.package}/bin/upssched";
        # Without +EXEC on each of these, upssched is never told and the timers
        # never start: NOTIFYFLAG is the switch, not the log level.  `TIMEDOUT`
        # is not listed: this `upsmon` calls it an invalid notify type (measured
        # 2026-12-18), so listing it only printed a warning at every start.
        # `COMMOK` is: it ends a `COMMBAD` and cancels the comm debounce.
        NOTIFYFLAG = [
          ["ONBATT" "SYSLOG+EXEC"]
          ["ONLINE" "SYSLOG+EXEC"]
          ["LOWBATT" "SYSLOG+EXEC"]
          ["COMMBAD" "SYSLOG+EXEC"]
          ["COMMOK" "SYSLOG+EXEC"]
        ];
      };
    };

    # `schedulerRules` is `types.str` in this nixpkgs module (its own default is a
    # string too), and the module hands it straight to
    # `environment.etc."nut/upssched.conf".source` — so a derivation here is an
    # eval error, found by `nixos-rebuild build` rather than by the router's
    # eval-only gate.  `toString` on a `writeText` is its store path, which is
    # exactly what the default form is.
    schedulerRules = toString upsschedConf;
  };

  # `ups-trigger` writes the reason, the event and the notice into `stateDir`, and both audiences read it
  # back: the notice unit here, the pager in `./ups-alert.nix`. 0755 root:root because both are root and
  # nothing else needs it. The pager's own directory is its module's rule, because that is the half that
  # survives a boot.
  systemd.tmpfiles.rules = [
    "d ${stateDir} 0755 root root -"
    # The permanent record. One CSV line per event, on disk, appended by `upsTrigger` above.
    #
    # The journal is not this record: `upsmon`'s `on battery`/`on mains` lines are the daemon's words
    # rather than the dispatcher's event names, the journal of a boot that a killpower cut ends stops
    # mid-sentence (`docs/follow-ups.md` counts four such boots on 2026-12-10), and reading an outage
    # back out of it means parsing somebody else's log format for the one fact that matters — the
    # instant. A file this box writes at the instant, on its own disk, is the evidence.
    #
    # The group is `conntrack-readers`, which `./lease-reader.nix` explains means "the dashboard's
    # read-only inputs", so `crates/network-status` reads the file (`/ups-events`, `/api/ups-events`,
    # `/ups-events.csv`) and nothing else on the LAN can. 0640 root:group: the content is a timestamp,
    # an event name and a caller, so it is not a secret, and it is not world-readable either. `f`
    # creates the file with the group and `z` adjusts one that predates this module — and append never
    # changes the mode or the inode, so nothing has to re-grant it (unlike dnsmasq, which takes its
    # file back on every start).
    #
    # There is deliberately **no rotation and no size cap**: the file is one short line per mains
    # transition, a handful of lines per outage, and the whole point is the history — "47 drops in 90
    # days, longest 14 minutes" needs every line. At ten events a day that is under 1 MB a year.
    "d ${DATA.logDir} 0750 root ${logGroup} -"
    "f ${DATA.logFile} 0640 root ${logGroup} -"
    "z ${DATA.logFile} 0640 root ${logGroup} -"
  ];

  environment.systemPackages = [upsWatchdog];

  # --- the units ---------------------------------------------------------------
  #
  # Neither is `WantedBy`: nothing starts them on boot, and that is the point —
  # a oneshot that runs at boot would be a fleet shutdown triggered by a reboot.
  #
  # `RemainAfterExit` is the load-bearing line.  `upsmon` polls SHUTDOWNCMD every
  # five seconds and `upssched` can fire twice (LOWBATT after the timer), and each
  # re-start must be a no-op rather than a second pass over the fleet.  It is
  # also why the unit is not wrapped in `INFRA.mkNeverGiveUp`: the unit that ends
  # an outage must not loop while the battery is the only supply, and since
  # 2026-12-18 it is not a poweroff at all.
  systemd.services.${fleetUnit} = {
    description = "UPS outage: sync the fleet's write caches over ssh, and this box's; power nothing off";
    documentation = ["https://github.com/leigh-hackspace/infrastructure-nix-flake/blob/main/docs/ups-and-fleet-shutdown.md"];

    # The hops are the work; the unit must outlive a slow box, and `TimeoutStop`
    # has to be short because a unit that is slow to die on the way down costs
    # seconds of battery at the worst possible moment.
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe' upsWatchdog "ups-watchdog"} ${lib.escapeShellArgs (watchdogArgs [])}";
      TimeoutStartSec = 240;
      TimeoutStopSec = 10;
      KillMode = "control-group";
    };

    # ssh needs `$PATH`-visible tools of its own; the unit's PATH is the store's,
    # not the operator's.
    path = [
      pkgs.coreutils
      pkgs.openssh
      pkgs.procps
    ];

    unitConfig = {
      # Started by name from ups-trigger and by hand by an operator; never pulled
      # in by a target.
      RefuseManualStart = false;
      DefaultDependencies = false;
      After = "network.target";
    };
  };

  # The outage notice: `ups-trigger` writes ${stateDir}/notice and starts this.
  #
  # A unit rather than `systemctl cat`-style directness inside the dispatcher,
  # because it is the piece of this that has to survive being unreachable — it
  # runs on the router, over the hop key, while the clock is running — and a unit
  # leaves three things a shell function does not: `journalctl -u ups-notice` says
  # which servers took the message, `systemctl is-failed ups-notice` says whether
  # to trust it, and `just ups-notice-test` on a running system proves the whole
  # path without touching a power cable.
  #
  # No `RemainAfterExit` (unlike its shutdown sibling): it is expected to run
  # again — outage, restore, outage — and unlike a poweroff it is idempotent
  # anyway.  Not wrapped in `INFRA.mkNeverGiveUp` either: a notice that failed once
  # has usually failed because the network is down, and restarting it in a loop
  # spends the battery it is announcing.
  systemd.services.ups-notice = {
    description = "UPS: broadcast a notice to every server (wall over ssh)";
    documentation = ["https://github.com/leigh-hackspace/infrastructure-nix-flake/blob/main/docs/ups-and-fleet-shutdown.md"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe' upsWatchdog "ups-watchdog"} ${lib.escapeShellArgs noticeArgs}";
      TimeoutStartSec = 120;
      TimeoutStopSec = 10;
    };
    path = [
      pkgs.coreutils
      pkgs.openssh
      pkgs.procps
    ];
    unitConfig = {
      RefuseManualStart = false;
      DefaultDependencies = false;
      After = "network.target";
    };
  };

  # The drill unit. `--dry-run` is not the operator's judgement call at 03:00, it
  # is a second unit: it cannot be started by an event, because nothing refers to
  # it, and it prints the argv it would run instead of running it.
  systemd.services."${fleetUnit}-dry" = {
    description = "UPS outage drill: print what would be done, do nothing";
    documentation = ["https://github.com/leigh-hackspace/infrastructure-nix-flake/blob/main/docs/ups-and-fleet-shutdown.md"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe' upsWatchdog "ups-watchdog"} ${lib.escapeShellArgs (watchdogArgs ["--dry-run" "--no-poweroff"])}";
      TimeoutStartSec = 60;
    };
    path = [
      pkgs.coreutils
      pkgs.openssh
      pkgs.procps
    ];
    unitConfig = {
      RefuseManualStart = false;
      DefaultDependencies = false;
    };
  };
}
