# meter-relay-rs

A Rust port of [`meter-relay`](../meter-relay) with a live web dashboard instead
of console logging.

It lets a plant of solar inverters share a single grid power meter:

- Reads the grid meter over a serial Modbus RTU link and re-serves those
  registers over TCP to each inverter, so all of them still "see" a meter.
- Perturbs the meter's active-power register with a per-inverter PID nudge so
  the grid's active power is driven towards the configured target (this plant:
  0 W — the plant covers the house exactly, `MR_METER_TARGET_POWER`).
- **Allocates by priority, not by ratio.** The plant is a list
  (`MR_INVERTERS`) split into a **primary group** (`MR_<ID>_PRIMARY`) and a
  reserve. The group runs **one lead at a time**: the lead is asked for the
  whole demand up to the authority it has been *observed* to deliver, the
  group's other members pick up only what that cannot cover, and each reserve
  after them is asked only once the loop has demonstrated the group is out of
  authority (the demand sits at the group's limit while the grid is still off
  target, sustained past a wake delay). Release uses
  a wider margin, so the small battery is not cycled for load the main bank can
  carry.
- **Spreads the wear over time, not over units at once** (2026-11-30,
  efficiency first): an operating inverter pays fixed losses whatever it
  carries, so below the lead's authority exactly one inverter runs — and the
  member standing by with nothing to do for a while is put **fully off**
  (`MR_<ID>_SLEEP_STANDBY`, the Solis 43007 remote on/off, woken ahead of its
  next lead turn). The lead
  role walks the group on the clock (`MR_LEAD_ROTATE_MS`, one day on this
  plant) so the main units alternate. The deliberate exception: the night
  (Go-window) charge always runs **every** participating bank at full
  `charge_power` at once — short, cheap power beats fixed losses, and the
  charge regime never sleeps anything.
- **Fills the same order in both directions.** PV surplus the lead cannot
  absorb spills down the list, so the reserve is charged from surplus
  instead of being exported: it exists to cover demand the main bank cannot, and
  the peak-rate import it displaces is worth more than the export it forgoes.
  A reserve at its SOC ceiling is skipped, so this can never hoard an afternoon's
  export; `MR_<ID>_ABSORB_SURPLUS=false` makes any inverter discharge-only.
- Publishes sensor state to Home Assistant and writes control/meter telemetry to
  InfluxDB.
- Serves a **Solid.js + TypeScript dashboard** showing grid power/voltage, every
  inverter's power and the voltages it actually reports, the reserve's state and
  each inverter's learned authority, and the live state of every loop (setpoint,
  error, output, integral and performance metrics) over Server-Sent Events.
- **Works out which serial connection is which at startup**, instead of trusting
  the port numbers: the three (soon four) USB adapters on the inverter-pi
  re-enumerate, so the relay listens for each inverter's own meter polls and
  probes the endpoints that stay silent. A second dashboard page
  (`/#/diagnostics`) shows what it decided, with each connection's last activity,
  health and error rate. See ["Which endpoint is
  which"](#which-endpoint-is-which-startup-auto-detection).

Adding hardware is a configuration change: a new inverter is another id in
`MR_INVERTERS` plus a `MR_<ID>_DRIVER`, and the allocator, control law,
telemetry, API and dashboard are all sized by that list. A genuinely new
*model* needs its register map added in two places (`driver_defaults()` in
`src/config.rs`, `inverters::build()` in `src/inverters.rs`); several inverters
may share one driver.

The control design — what was changed after the measurements in
[`CONTROL-REVIEW.md`](CONTROL-REVIEW.md), and why — is written up in
[`CONTROL-DESIGN.md`](CONTROL-DESIGN.md).

## Layout

| Rust                          | TypeScript equivalent        | Purpose                                            |
| ----------------------------- | ---------------------------- | -------------------------------------------------- |
| `src/parser.rs`               | `parser.ts`                  | Modbus RTU framing, CRC16, request/response types  |
| `src/transport.rs`            | `modbus-master.ts`/`-slave-group.ts` | Master (serve requests) and slave (poll) transports |
| `src/registers.rs`            | `modbus-slave-proxy.ts`      | Scheduled register polling + thread-safe cache      |
| `src/meter.rs`                | `meter.ts`                   | Grid meter register map and response rewriting      |
| `src/inverters.rs`            | `solis-inverter.ts`/`solax-inverter.ts` | Inverter register maps and typed getters  |
| `src/pid.rs`                  | `common.ts`                  | PID controller + performance metrics                |
| `src/allocation.rs`           | —                            | Priority split, learned authority, reserve policy   |
| `src/control.rs`              | `controller.ts`              | The control law (one tick) + simulated-plant tests  |
| `src/inverter_controller.rs`  | `common.ts`                  | Per-inverter PID nudge and register rewriting       |
| `src/controller.rs`           | `controller.ts`              | Wiring, connections, control loop, publishing       |
| `src/endpoint.rs`             | —                            | Where a Modbus conversation happens: `serial:` or `tcp://` |
| `src/discovery.rs`            | —                            | Startup auto-detection: listen, probe, decide which endpoint is which |
| `src/diagnostics.rs`          | —                            | Per-connection health, counters and error rates     |
| `src/telemetry.rs`            | —                            | Shared live state + history + SSE broadcast         |
| `src/web.rs`                  | (Express `/stats`)           | HTTP API, SSE, and static dashboard                 |
| `src/home_assistant.rs`       | `home-assistant.ts`          | Home Assistant REST helpers                         |
| `src/influx.rs`               | (inline write clients)       | Batched InfluxDB line-protocol writer               |
| `web/`                        | —                            | Solid.js dashboard (Live + Diagnostics pages)       |
| `scripts/capture-serial.py`   | —                            | Measure a meter line's request fingerprint          |

## Endpoints

| Path           | Description                                            |
| -------------- | ------------------------------------------------------ |
| `/`            | Solid.js dashboard. `/#/diagnostics` is the second page |
| `/api/status`  | Full current telemetry snapshot (JSON)                 |
| `/api/history` | Bounded history of snapshots for the chart (JSON)      |
| `/api/events`  | Server-Sent Events stream of snapshots                 |
| `/api/connections` | Which endpoint is which, plus per-connection health, counters and error rates (JSON, polled by the diagnostics page) |
| `/stats`       | Legacy JSON endpoint, kept compatible with the TS service |

## Which endpoint is which (startup auto-detection)

The remote adapters hang off a Raspberry Pi running `ser2net`, which bridges
three — soon four — **identical CH340 USB-serial adapters** onto TCP ports
(2000, 2001, 2002, 2003). The adapters carry no serial numbers, so Linux names
them `ttyUSB0`, `ttyUSB1`, … in probe order, and **the port-to-inverter mapping
is not stable across reboots**: the port that was the Solis meter line yesterday
can be the stats bus today. Because the Solis reads its meter *reversed*, a
silently swapped pair makes one inverter regulate the wrong way.

So the port numbers in the configuration are **hints, not truth**. At startup,
before anything is served or polled, the relay asks the wires:

1. **Listen** (read-only, in parallel, one window — 3 s by default) on every
   candidate endpoint. An inverter polling its grid meter is a Modbus *master*,
   so a meter-emulation line shows a stream of requests, and the registers it
   asks for are a fingerprint of the make/model. A line whose traffic matches a
   configured driver is that inverter's meter line.
2. **Probe** only the endpoints that stayed silent. The stats bus is silent
   until asked, so read each configured inverter's own power register at its
   slave address: whichever inverter answers identifies the bus. A local serial
   endpoint is asked for the grid meter's voltage register first and only falls
   through to the inverter probes if it does not answer.
3. **Retry** while anything required is still unplaced (an inverter may still be
   booting), then report.

Measured on the live plant (four endpoints, settled in 3.1 s, one attempt):

```text
tcp://192.168.49.30:2000: 3 meter polls: fc4 reg 0 n76 ×3 → solis (confidence 1.00)
tcp://192.168.49.30:2001: 11 meter polls: fc4 reg 12 n2 ×11 → solax (confidence 1.00)
tcp://192.168.49.30:2002: silent, then answered by solis (slave 2, 0 W), solax (slave 1, 2 W) → stats bus
serial:/dev/serial/by-id/usb-FTDI_USB_Serial_Converter_FTB6SPL3-if00-port0@9600: answered 240.7 V to the meter probe → grid meter
```

The same run with `MR_SOLIS_PORT=2001 MR_SOLAX_PORT=2000` (the ports configured
*backwards*, standing in for a shuffled reboot) identifies the same physical
lines and reports the mismatch rather than following the stale hints.

Two ordering details are deliberate. A line already carrying an inverter's own
polls is **never** probed — that would put two masters on one bus for no reason.
And a network endpoint is **never** classified as the grid meter, because an
inverter answers the meter's own registers too (they overlap its map); measured
on the live plant, a probe aimed at the Solax's power register on the USB meter
line got a perfectly valid reply *from the meter*.

| Variable | Meaning |
| --- | --- |
| `MR_DISCOVERY` | `auto` (default) or `off` — `off` trusts the configured ports exactly as the service did before discovery existed |
| `MR_DISCOVERY_STRICT` | Default `true`: refuse to start when a required connection cannot be identified. With `false`, an unverified line is served from its configured port and flagged on the diagnostics page |
| `MR_DISCOVERY_LISTEN_MS` | How long each silent endpoint is listened to (3000) |
| `MR_DISCOVERY_PROBE_MS` | How long a probe waits for a reply (250) |
| `MR_DISCOVERY_ATTEMPTS` | Identify-and-retry rounds (3) |
| `MR_CONNECT_TIMEOUT_MS` | How long opening an endpoint may take (3000) |
| `MR_ENDPOINTS` | Explicit candidate list, replacing the derived one: `192.168.49.30:2000-2003`, `tcp://host:port`, `/dev/ttyUSB2` |
| `MR_SERIAL_DEVICES` | Extra local serial candidates (the configured `MR_SERIAL_DEVICE` is always one) |
| `MR_SERIAL_BAUD` | Line speed for serial endpoints (9600) |
| `MR_<ID>_METER_POLL` | This inverter's meter-poll fingerprint, e.g. `4:0:76,4:342:2`, overriding the driver default |

**Strict mode is on by default on purpose.** An inverter answered with another
inverter's reverse setting is driven backwards, which is worse than not running
at all: the inverters raise their own metering fault and the old generation is
still on disk (`systemd` retries, and `nixos-confirm`/auto-rollback are
untouched).

### Adding an inverter

Append the id to `MR_INVERTERS`, give it `MR_<ID>_DRIVER` and `MR_<ID>_PORT`,
and its port becomes a discovery candidate automatically. Two cases:

- **Same model as one already configured** (a second Solax): its fingerprint is
  identical to the first, so listening cannot tell them apart. The configured
  ports break the tie, which is exactly what they are for. Note the same is true
  for the *stats* slave address — give the new inverter its own.
- **New model**: the relay has never seen its meter polls, so add them. With the
  service stopped (it holds those ports), measure them:

  ```sh
  sudo systemctl stop meter-relay
  nix shell nixpkgs#python3 --command \
    python3 crates/meter-relay-rs/scripts/capture-serial.py --port 2003 --seconds 60
  sudo systemctl start meter-relay
  ```

  The script prints the request patterns it saw and a ready-to-paste
  `MR_<ID>_METER_POLL="…"` line. Put that in the host's Nix, and (so every
  deployment knows the model) in `driver_meter_poll()` in `src/config.rs`.
  Capture it in **both** of the inverter's states if it has them: a Solax with
  no meter scans for one (`fc3 reg 11` at both candidate addresses) and only
  polls active power (`fc4 reg 12`, `fc4 reg 74`) once it has found one.

Then check the one thing that decides whether the unit can be driven at all:
**is its battery register a measurement of *itself*?** Feed a per-inverter loop a
figure that already contains the other inverters' work and the loop is positive
feedback with nothing but the nudge limit to stop it — the second Solis (an S6 on
a CAN-managed bank, so `33134` is the bank's current and `33149`'s sign comes
from a status word that moves) limit-cycled **±3.9 kW at ~66 s** overnight
2026-11-28 and dragged the plant's grid flow with it. `MR_<ID>_POWER_SOURCE=ac`
measures that unit by its AC port instead, which is honest and — for a unit with
no PV strings and no load output — complete. Since 2026-12-01 the echo is
**ignored everywhere, not just for steering**: `SolisInverter::readings()`
publishes `battery_power: NaN` for any AC-source unit — one choke point behind
Home Assistant's battery trio, the `/api/status` figure (serialized `null`), and
every dashboard number — and a startup pass deletes the HA entities older builds
created (`retire_phantom_battery_entities`; the REST-pushed integration has no
retained discovery to un-publish them). The registers stay raw-readable over
`/api/modbus` for diagnosis. The switch is only safe because
both registers mean *positive = discharging*; `inverters.rs` pins that in tests
and skips the battery register's status-word negation on the AC branch, because
applying both would flip a loop's feedback positive. Prove it closed-loop after
arming anything new: command a step and watch the measurement move **towards**
the set point, not away from it.

### Asking without starting

`MR_DISCOVERY_ONLY=1` runs the discovery phase, prints the table, and exits —
non-zero if a required connection could not be identified, so it can gate a
deploy script. It needs no credentials (it touches only the wires and reads
nothing else), and it never serves or controls anything:

```sh
MR_DISCOVERY_ONLY=1 MR_INVERTER_HOST=192.168.49.30 ./target/debug/meter-relay
```

Run it with the service stopped: `ser2net` is configured `kickolduser: true`, so
connecting to an endpoint displaces whoever holds it — a diagnostic run would
otherwise take the running service off its meter lines.

### Connections that drop

Every connection is supervised: it is dialled, and re-dialled with a backoff
(250 ms doubling to 10 s) whenever the link ends, so a `ser2net` idle timeout, an
inverter reboot or an adapter replug is repaired without a restart. The old
behaviour — the read loop ending and the service running on a dead socket
forever — is what the diagnostics page exists to make impossible to miss.

## Configuration

All settings come from `MR_`-prefixed environment variables. **Nothing on a
deployed host configures this binary**: on `grafton-router` the whole plant is
declared in `hosts/grafton-router/services/meter-relay.nix` and applied as
systemd `Environment`, and the four credential variables below are rendered into
an `EnvironmentFile` by sops. Changing behaviour means changing that Nix module
and rebuilding — see `CONTROL-DESIGN.md`.

Credentials (the only variables that are not plain Nix settings):

```
MR_HOME_ASSISTANT_API
MR_HOME_ASSISTANT_BEARER_TOKEN
MR_INFLUXDB_URL
MR_INFLUXDB_TOKEN
```

For local development a `.env` in the working directory is still read, and it
never clobbers variables already present in the environment — that is the only
remaining purpose of the file, and there is deliberately none on the host.

Optional overrides (defaults in parentheses): `MR_SERIAL_DEVICE`,
`MR_INVERTER_HOST` (`192.168.49.30`), `MR_STATS_PORT` (2002), `MR_WEB_PORT`
(8484), `MR_WEB_DIR` (`web/dist`), `MR_METER_TARGET_POWER` (0), `MR_PID_KP`
(0.9), `MR_PID_KI` (0.3), `MR_PID_KD` (0), `MR_CONTROL_DEADBAND` (20). The
endpoint-candidate and auto-detection variables are tabulated under
["Which endpoint is which"](#which-endpoint-is-which-startup-auto-detection).

Plant-level reserve hysteresis: `MR_RESERVE_WAKE_ERROR` (120),
`MR_RESERVE_WAKE_DELAY_MS` (1500), `MR_RESERVE_RELEASE_MARGIN` (250),
`MR_RESERVE_RELEASE_DELAY_MS` (30000). The older `MR_SOLAX_WAKE_*` /
`MR_SOLAX_RELEASE_*` spellings are still read as fallbacks.

Primary-group lead rotation: `MR_LEAD_ROTATE_MS` (86400000 = one day) — how
long one member leads before the role walks to the next, counted on the epoch
clock; `0` pins the lead to the first reporting member. The Go-window charge
ignores it: every bank charges at once there.

Standby sleep: `MR_<ID>_SLEEP_STANDBY=true` lets the relay drive a standing-by
primary into the driver's remote-off state (`InverterDriver::power_ctrl`;
Solis: FC6 `43007`, 222=off, 190=on) and wake it again in time for its next
lead turn — `MR_STANDBY_SLEEP_AFTER_MS` (600000) of (effectively) zero
command before sleeping, `MR_STANDBY_WAKE_BEFORE_MS` (300000) plus a fixed
90 s boot margin before the boundary. Never during the charge regime, never
while the reserve is engaged or waking, never the lead, never the last
reporting primary; a sleeper counts as zero authority while it is off.

Battery-refusal dark standby: when the **bank itself** refuses — at least one
sleep-capable primary measured fresh, awake, and (almost) zero delivered
watts while `needed` is still asking it for power, every other sleep-capable
member already off or measured refusing too (shared BMS: one witness proves
the refusal for the sleepers, so a bridge the bus cannot even reach never
blocks the latch), sustained 5 minutes with no sun on awake members' PV
inputs — the rules flip — the plant sleeps even the lead and the last one up,
and wakes the rotation-parity unit every `MR_DARK_STANDBY_PROBE_MS` (1800000;
`0` disables dark standby) for a 3-minute measured probe, **capped to 300 W
while the latch holds** (`DARK_PROBE_CAP_W` — a sleeper's learned authority
is either frozen at pre-dark or re-climbing its re-probe ladder toward full
rating, and that is not a number to command an empty battery with; see the
22:16 trace in `docs/meter-relay.md`). (The entry signal is the measured
watts, not the learned authority: a collapsed estimate relaxes back up
whenever the loop commands to it, so it oscillates; the flow itself is the
witness.) Sustained watts, sun, a stale probe, or the charge window ending
the latch all wake it; a measurement blackout never enters it.

The plant itself is `MR_INVERTERS` (default `solis,solax`, in priority order),
and each entry takes `MR_<ID>_*` overrides — `<ID>` is the id uppercased, so the
existing `MR_SOLIS_*` / `MR_SOLAX_*` names keep working unchanged:

| Variable | Meaning |
| --- | --- |
| `MR_<ID>_DRIVER` | register map/driver to use (`solis`, `solax`); defaults to the id |
| `MR_<ID>_NAME` | display name for the dashboard |
| `MR_<ID>_PRIMARY` | in the primary group — the actuator set on line for every discharge demand, running one rotating lead at a time (defaults to the first entry only) |
| `MR_<ID>_SLEEP_STANDBY` | may be remote-asleep while it stands by with nothing to do (needs a driver with a power-control register; primary group only) |
| `MR_<ID>_PORT` / `_SLAVE` | meter-master port, and Modbus slave address on the stats socket |
| `MR_<ID>_KP` / `_KI` / `_KD` / `_NUDGE_LIMIT` / `_REVERSE` | this inverter's own nudge loop |
| `MR_<ID>_MAX_DISCHARGE` / `_MAX_CHARGE` | learned authority ceilings (W) |
| `MR_<ID>_POWER_SOURCE` | `battery` (default) or `ac` — which of the unit's own registers its loops measure it by. `ac` for an inverter whose battery block is the BMS's CAN figure rather than its own measurement; a driver without an AC-port register refuses it at startup |
| `MR_<ID>_SLEW` | how fast its target may move (W/s) |
| `MR_<ID>_CHARGE_POWER` | open-loop target in the Go window (W) |
| `MR_<ID>_MIN_SOC` / `_MAX_SOC` | don't discharge below / charge above this (%) |
| `MR_<ID>_ABSORB_SURPLUS` | may it take PV surplus the higher-priority inverters cannot? |
| `MR_<ID>_HA_PREFIX` | Home Assistant entity-id prefix (defaults per driver) |
| `MR_<ID>_METER_POLL` | the meter-poll requests this make/model sends, used by startup discovery (`4:0:76,4:342:2`) |

Note that `MR_<ID>_PORT` is a *hint*: the port the relay actually serves this
inverter's meter line on is whatever discovery finds, and the two differ exactly
when the adapters have re-enumerated. The configured value still decides which
endpoint to fall back to, and breaks the tie between two inverters of the same
model — see ["Which endpoint is
which"](#which-endpoint-is-which-startup-auto-detection).

The two-inverter defaults are 3600/3600 W and 4000 W/s for `solis` (port 2000,
slave 2, Kp 0.3, reversed), and 1500/1000 W and 1200 W/s for `solax` (port 2001,
slave 1, Kp 0.5, `MIN_SOC` 15, `MAX_SOC` 95). `MR_SOLAX_MAX_CHARGE` is 2000 in
the deployed configuration — the 1 kW code default left absorbable midday
surplus going to the grid. `CONTROL-DESIGN.md` says what each knob does.

## Running

This crate is part of the `nixos-config` repo and no longer has its own
`flake.nix`. The relay service's NixOS module
(`hosts/grafton-router/services/meter-relay.nix`) builds it by calling
`nix/package.nix` with this repo's nixpkgs and the `crane` flake input.

For development, use a Rust toolchain directly (`cargo run` reads `.env` if
present and serves the dashboard on `:8484`). To build the fully self-contained
binary the service uses (dashboard bundled and pointed at by a wrapper that sets
`MR_WEB_DIR`), run this from the repo root — `--no-link` keeps `nix build` from
dropping a `./result` symlink into the checkout, a stale one is worse than
useless because it points at whatever was built last, not at what is deployed:

```sh
nix build --no-link --impure --expr '
let
  f = builtins.getFlake (toString ./.);
  pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
in pkgs.callPackage ./crates/meter-relay-rs/nix/package.nix {
  craneLib = f.inputs.crane.mkLib pkgs;
}'
```

The Rust build is split with [crane](https://github.com/ipetkov/crane): the
crates.io dependency graph is compiled once and reused, so editing `src/`, the
dashboard, or the Nix files only recompiles this crate rather than all of its
dependencies.

Dashboard development with hot reload and API proxying to `:8484`:

```sh
cd web && npm install && npm run dev
```

## Checks

```sh
cargo test                 # parser, PID, allocator, control law vs a simulated
                           # plant, meter rewriting, transport reconnection,
                           # endpoint parsing, discovery decisions, web API
cargo clippy --all-targets -- -D warnings
cd web && npm run typecheck && npm run build
```

The discovery rules are unit-tested against the real plant's fingerprints — the
usual layout, the shuffled one, a stale hint, a silently swapped pair, two
identical inverters, a spare port — so a change to the scoring shows up as a
failing test rather than as a swapped inverter at dusk. Verifying the *wiring*
itself needs the hardware: `MR_DISCOVERY_ONLY=1` (above) or the diagnostics page
at `/#/diagnostics`.
