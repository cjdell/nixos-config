# DATA — plain attrset read by `import`; not a module, defines no options.
#
# The whole interface between the two audiences of an outage, in one file. `./ups.nix` writes these paths from `CMDSCRIPT` and `./ups-alert.nix` reads them and posts them, so the event names, the words, the directories and the unit name have to be one fact (rule 2). A pager that called an event something `upssched` never raised is the same class of drift as a `*.int` name that is in one table and not the other (rule 24).
#
# `events` is one row per event `upssched` can fire. The key is the name `CMDSCRIPT` writes to `eventDir/event`, and the value is the word a reader sees — the pager's name for what happened, in the shape `docs/simplified-technical-english.md` requires. The names themselves are `crates/ups-watchdog`'s (its `plan.rs`, and `tests/status.sh` runs `status apc`), so `./ups.nix` asserts that the names it builds are exactly these keys.
#
# Two kinds of key, and the difference matters when you read a message. An event named by `upssched` (`apc-outage`, `apc-low-battery`, `apc-shutdown`, `apc-restored`, `apc-comm-lost`) is a thing that happened. A key the pager answers a *reading* with (`apc-observing`) has no event behind it when the run is a timer run, because `/run` is wiped by a boot — so the pager names the state, and the message says so.
{
  unit = "ups-alert";

  # The name `ups-monitor` calls this UPS, and the name `crates/ups-watchdog/tests/status.sh` runs as
  # `status apc`. `./ups.nix` builds its event names from it and asserts that the names it builds are
  # exactly the keys of `events`.
  upsName = "apc";

  # `eventDir` is in `/run` and is wiped by a boot. `stampDir` is the only path in this feature that survives one, and it holds the last state the pager delivered, so an outage that took this box down still reports itself after the box comes back.
  eventDir = "/run/ups-watchdog";
  stampDir = "/var/lib/ups-alert";

  events = {
    "apc-outage" = "outage"; # the countdown ran: the fleet was told
    "apc-low-battery" = "battery-low"; # the runtime is under the cutoff
    "apc-shutdown" = "shutdown"; # the power-off has begun
    "apc-observing" = "battery"; # a reading, not an event: the UPS is discharging
    "apc-restored" = "mains"; # a reading, or the event that cancelled the countdown
    "apc-comm-lost" = "unknown"; # nothing can be known: the UPS cannot be read
  };
}
