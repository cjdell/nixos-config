# DATA — plain attrset read by `import`; not a module, defines no options.
#
# The whole interface between the two audiences of an outage, in one file. `./ups.nix` writes these paths from `CMDSCRIPT` and `./ups-alert.nix` reads them and posts them, so the event names, the words, the directories and the unit name have to be one fact (rule 2). A pager that called an event something `upssched` never raised is the same class of drift as a `*.int` name that is in one table and not the other (rule 24).
#
# `events` is one row per event `upssched` can fire. The key is the name `CMDSCRIPT` writes to `eventDir/event`, and the value is the word a reader sees — the pager's name for what happened, in the shape `docs/simplified-technical-english.md` requires. `./ups.nix` asserts that the names it builds are exactly these keys. **The names are this table's and `./ups.nix`'s, not `crates/ups-watchdog`'s:** the crate's `plan.rs` maps its own *reason* words (`outage-grace-expired`, `low-battery`) and its `tests/status.sh` runs `status apc` — it is never handed an `apc-outage`, an `apc-low-battery`, an `apc-shutdown` or an `apc-comm-lost` at all, and an earlier version of this comment credited it with them.
#
# Two kinds of key, and the difference matters when you read a message. An event named by `upssched` (`apc-outage`, `apc-battery-confirmed`, `apc-low-battery`, `apc-shutdown`, `apc-restored`, `apc-comm-lost`, `apc-comm-lost-confirmed`) is a thing that happened. A key the pager answers a *reading* with (`apc-observing`) has no event behind it when the run is a timer run, because `/run` is wiped by a boot — so the pager names the state, and the message says so.
#
# The attrset is `rec` for one reason: `logFile` is `${logDir}/log.csv` and `dropEvent` is `${upsName}-observing`, and a plain attrset cannot name its own attribute — the first deploy of this table died the `gw` switch with `undefined variable 'logDir'`. Everything else is a literal, and the derived values stay derived from the two bases, in one file.
rec {
  unit = "ups-alert";

  # The name `ups-monitor` calls this UPS, and the name `crates/ups-watchdog/tests/status.sh` runs as
  # `status apc`. `./ups.nix` builds its event names from it and asserts that the names it builds are
  # exactly the keys of `events`.
  upsName = "apc";

  # `eventDir` is in `/run` and is wiped by a boot. `stampDir` is the only path in this feature that survives one, and it holds the last state the pager delivered, so an outage that took this box down still reports itself after the box comes back.
  eventDir = "/run/ups-watchdog";
  stampDir = "/var/lib/ups-alert";

  # The permanent record: one CSV line per event, on disk, forever. Neither path above answers the question a supplier complaint asks — `eventDir` is gone after a boot and `stampDir` holds only the last state, so neither can say how many times the mains dropped this month or how long the longest drop lasted. `logFile` is written by `./ups.nix`'s dispatcher, which is the only component that sees the *instant* of a transition, and read by `crates/network-status` (`/ups-events`). 0640 in the dashboard's read-only group: `machines/gw/lease-reader.nix` owns what that group means.
  logDir = "/var/lib/ups-events";
  logFile = "${logDir}/log.csv";

  # The two names that carry a meaning beyond a label: which event opens a mains interval and which
  # closes it. `./ups.nix` binds `evObserving`/`evRestored` to these, `./ups-alert.nix`'s `codeEvent`
  # answers a reading with them, and `./network-status.nix` passes them to `--ups-events-drop` /
  # `--ups-events-restore` so `crates/network-status` holds no copy — the assertion in `./ups.nix`
  # already refuses the day the names it builds are not exactly the keys of `events` below.
  dropEvent = "${upsName}-observing";
  restoreEvent = "${upsName}-restored";

  events = {
    "apc-outage" = "outage"; # the countdown ran: the fleet was told
    "apc-battery-confirmed" = "battery-confirmed"; # the wall's debounce timer (`wallDebounceSeconds` in `./ups.nix`) expired: the mains drop survived it, and this is the event that walls the building
    "apc-low-battery" = "battery-low"; # the runtime is under the cutoff
    "apc-shutdown" = "shutdown"; # the power-off has begun
    "apc-observing" = "battery"; # a reading, not an event: the UPS is discharging
    "apc-restored" = "mains"; # a reading, or the event that cancelled the countdown
    "apc-comm-lost" = "unknown"; # nothing can be known: the UPS cannot be read
    "apc-comm-lost-confirmed" = "comm-lost-confirmed"; # the comm debounce (`commDebounceSeconds` in `./ups.nix`) expired and `upsc` still cannot read the UPS: this is the event that walls the building with `UPS UNREACHABLE`
  };
}
