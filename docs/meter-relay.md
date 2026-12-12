> Archived from AGENTS.md (2026-11-24). The short version lives in AGENTS.md; this file holds the full backstory.

## meter-relay-rs (grafton-router, live)

The solar-inverter meter relay on **grafton-router** (the router itself,
`192.168.49.1`) is built from the Rust crate at `crates/meter-relay-rs` in this
repo — *not* the older TypeScript app in `/home/cjdell/Projects/meter-relay`
(kept for reference only), and no longer from the external checkout at
`/home/cjdell/Projects/meter-relay-rs` (the crate was folded into this repo;
the old checkout is just a backup). The
live `MR_*` credentials used to live in a `.env` in the old Rust checkout; they
are
in sops now and there is no `.env` on the host. It reads the grid meter
over serial Modbus RTU, re-serves those registers to the inverters, nudges them
with per-inverter PIDs so grid export tracks `MR_METER_TARGET_POWER`, charges the
batteries in the Octopus Go window, publishes to Home Assistant + InfluxDB, and
serves a Dioxus fullstack dashboard on `:8484` — since 2026-12-12 the same
Rust crate renders the pages (SSR + a `wasm32` client, daisyUI + Tailwind;
`dx build --fullstack` emits the exe and `public/` in one derivation, no npm,
no crane any more; the old Solid sources survive only in git history) —
`/api/status`, `/api/history`, `/api/events` SSE, `/api/connections`, legacy
`/stats`, with a second `/#/diagnostics` page. From inside our networks the bookmark is
`https://meter.home.chrisdell.info` — an nginx vhost (`services/meter-relay.nix`)
with no login of its own, so its LAN/VLAN10/WireGuard/tailnet allow-list *is* the
access control, and it turns SSE buffering off because the dashboard holds an
`EventSource` open.
**Never `#[cfg]`-gate a hook *call*.** `#[cfg(target_arch = "wasm32")] use_effect`
/ `use_drop` make the server and client hook lists diverge, and the desynced
client silently never fires the effect: the SSR text renders, hydration throws
nothing, and the page sits frozen on "Waiting for telemetry" forever
(live 2026-12-12; ungating the calls and gating only the *bodies* fixed it —
effects never run on the native pass anyway, so the empty native body is free).
Three probe traps hid it: `EventSource` requests are **not** in
`performance.getEntriesByType('resource')` per spec, so "no `/api/events` in
the timing buffer" proved nothing; the Dioxus markup uses `.card` — the
superseded Solid app's `.panel` was a phantom predicate; and a regex over
`outerHTML` for `<!--placeholder` also counts the minified glue's string
literals. Trust `mounted` + the `live` badge (only the wasm client's
`set_onopen` can set it) and a `TreeWalker` over real comment nodes.
And check the **shared types against the live frame**, not just the fixtures:
`battery_power` is `NaN` for AC-measured units (the retired-phantom rule),
`serde_json` writes `NaN` as `null`, and an `f64` field then rejected every
frame naming `solis2` — `invalid type: null, expected f64`, silent inside
`if let Ok(...)`. The wire type is `Option<f64>` now, pinned by
`nan_battery_power_round_trips_as_null`; the fixtures never carried an AC
unit, which is why 184 green tests missed it.
And the responsive classes are another orphan: the markup speaks
`stats-vertical sm:stats-horizontal` / `md:grid-cols-4`, but the
hand-written sheet (kept byte-identical to the Solid original) has zero
`:`-escaped selectors, so desktop rendered the mobile base — one-column
stat stacks at 1280px — until `assets/styles.css` grew the variant rules
with the standard 640/768/1024 gates. Headless verification must set a
desktop viewport (`Emulation.setDeviceMetricsOverride`) and assert
computed `flexDirection`/`gridTemplateColumns`; a text-only check cannot
see a layout collapse. The same orphaning then reached decoration: `card`,
`border`, `rounded`, `shadow-sm`, `gap-*`, `p-*`, `badge-*`, `btn`,
`alert` — the hand-written sheet defines its own vocabulary and none of
those, so cards rendered borderless and flush. Fix (`a1c909b`): a ~6 KB
daisyUI-compatibility layer over the existing theme vars. Two CSS-trap
lessons: **a block comment containing `*/` (e.g. the path-style text
`badge-*/`) terminates the comment early**, and the resulting top-level
junk silently swallows the NEXT rule — `.flex` lost `display: flex` and
no grep for the comment marker finds it (release minifiers strip
comments; assert on selectors, not comments). And a `-1px` join seam
means `first.right - second.left === 1`, never `=== 0`.
The third round exposed the *conditional*-class blind spot: the shell
toggles `class: if page() == Live { "block" } else { "hidden" }`, and a
class-name inventory built from `class: "…"` string literals cannot see
the arms of an `if` — so `.hidden` had no rule and Diagnostics rendered
*underneath* the still-mounted 1415px Live page. Same miss for
`flex-1`'s auto-min-size: an unbreakable
`/dev/serial/by-id/usb-FTDI…-if00-port0` token pinned the page to
404px on a 390px phone (`min-width: 0; overflow-wrap` fix). Probe
lessons: `Page.navigate` to the same URL differing only by the **hash**
does not reload the document (stale CSS survives — use `Page.reload
ignoreCache`); and a `display:none` page that precedes the visible one
makes `querySelector('.stats')` measure 0×0 rects — pick the first
element with `width > 0`. And the scratch instance re-grabs the FTDI
flock on every restart: after ANY scratch launch, kill it before a
`nixos-rebuild switch`, or strict startup discovery refuses the meter
line (`LAST=000` until reaped; relays recover in ~10 s).
The responsive follow-up proved **numbers alone under-report layout**: the
audit is a 6-width x 2-page screenshot matrix (`/tmp/opencode/hb-shots.mjs`)
**read with vision**, plus `scrollWidth == clientWidth` per width. Fixes:
row-mode `.stats > .stat { flex: 1 1 0; min-width: 0 }` (daisyUI's
one-equal-column contract — children default to `min-width: auto` and
summed past the viewport: a 1772px document at 1440 with a scrollbar),
and `container-type: inline-size` on the tile + `clamp(…, N cqi, utility)`
on the strip `stat-value`/`stat-title` — **cqi falls back to the
viewport** when no ancestor declares a container, so a *global*
`.stat-value` clamp silently resized the static `.stat-grid` tiles;
scope the clamp to `.stats > .stat >`. A `322/320`
`getBoundingClientRect` flag can still be optical-zero:
`scrollWidth == 320` + the screenshot prove the 0.5px rect edge never
expands the scroll canvas and clips nothing.
The `stat bg-transparent p-3` **21px** report was a *mode-blind* layout
bug: the per-inverter strip renders up to **eleven** `Stat` tiles —
`Solar`/`Battery V`/`AC V`/`Load`/`SOC`/`Status` are conditional on the
telemetry carrying them — and `flex: 1 1 0` divided a ~542px card into
11 razor tiles (padding + border only: `container-type` contains the
content away). Row mode is now `flex: 1 1 120px` + `flex-wrap: wrap` —
a *specified-length* basis is containment-safe (min/max-content would
be zeroed by `container-type`), so many-tile strips wrap into 2-3 rows
before shrinking, while 4-7-tile strips keep their single row. Proof
pattern for telemetry-conditional modes: **clone the tiles in the live
DOM** to the worst-case count and assert `min(minWidth) >= ~120px`
(`hb-eleven.mjs`) — a scratch instance with dummy telemetry can never
produce that mode naturally.
**The allow-list needs both tailnet families:** `TAILSCALE_SUBNET` is the v4
CGNAT prefix only, and an IPv6-preferred tailnet browser presents the
`fd7a:115c:a1e0::/48` ULA — without `TAILNET_V6_SUBNET` in the list it 403s
on `/`, `/assets/*` and `/api/*`, which looks exactly like a client bug: a
frozen `connecting / Waiting for telemetry` screenshot while every
server-side probe (`application/wasm`, live SSE, 0.2 s `/api/status`) reads
clean (live 2026-12-12; the nginx error log naming the `fd7a:` client is the
tell). `/api/modbus` and `/api/inverter/<id>/target` are POST write
endpoints behind that same allow-list.

- **The endpoint→role mapping is discovered at startup, because the ports are
  not stable.** The inverter-pi (`192.168.49.30`, `ser2net`) bridges three (soon
  four) *identical* CH340 USB adapters with no serial numbers onto TCP
  2000/2001/2002/2003, so `/dev/ttyUSBn` — and therefore which inverter hangs off
  which port — re-enumerates across reboots. `MR_*_PORT`/`MR_STATS_PORT` are
  **hints**; at startup `src/discovery.rs` *listens* (read-only, 3 s, in
  parallel) for each inverter's own meter polls and *probes* only the endpoints
  that stayed silent (the stats bus and the local USB grid meter answer; a line
  with an inverter polling on it is never probed, and a TCP endpoint is never
  classified as the grid meter because an inverter answers the meter's own
  registers too). `MR_DISCOVERY_STRICT=true` (the deployed setting) refuses to
  start when a required connection cannot be placed — an inverter answered with
  another inverter's `MR_<ID>_REVERSE` is driven *backwards* — and
  `MR_DISCOVERY=off` restores the old trust-the-port behaviour.
- **`MR_DISCOVERY_ONLY=1` asks what the wiring looks like without starting the
  service**: it needs no credentials, prints the table, and exits non-zero if a
  required connection is unidentified. Stop `meter-relay` first — `ser2net` is
  `kickolduser: true`, so connecting displaces whatever holds the port.
- **The grid meter's identity is a probe answer, not a path** (since 2026-11-27,
  the day the FT232R carrying it *died on the USB bus fourteen seconds after
  discovery had confirmed it as the meter*). Its relay — whose only candidate
  was the one configured by-id path — re-dialled the dead name for nine hours
  while the plant ran on a frozen meter reading. Two changes came out of that:
  discovery is now offered **every port the kernel lists** (`/dev/serial/by-id`,
  `/dev/serial/by-path`, deduplicated by resolved device — `src/serial.rs`,
  `MR_SERIAL_AUTO`/`MR_SERIAL_DIRS`), so a meter re-plugged into a different
  adapter is found there at the next startup; and if the meter's node is absent
  from the bus for `MR_METER_GONE_AFTER_MS` (default 60 s) while its lane is
  down, the process **exits** with a clear journal line and the systemd restart
  re-runs full startup discovery — the one thing that can re-place the meter,
  since discovery is what chose the endpoint. `MR_SERIAL_EXCLUDE` is
  load-bearing: on grafton-router it names `/dev/otbr-rcp`, because opening the
  Thread border router's radio mid-frame while otbr-agent reads it would break
  the mesh quietly. It matches the *device the link resolves to*, so it follows
  radio swaps and can never veto an adapter that might one day carry the meter.
- **A stale measurement is never served as if it were fresh** (2026-11-27): every
  meter register carries a freshness window — three polls of the most-often-polled
  definition covering it, floored at 5 s (`meter.rs::stale_window_ms`) — and when it
  lapses the *flow* registers (active power and current) **read 0** everywhere the
  plant consumes them: dashboard, Home Assistant, the emulated meter line. The
  rest of the meter deliberately keeps its last believable value: an energy
  **counter** reset to zero in front of an inverter is a worse lie than a slow
  one, and a meter reading 0 VA / 0.00 V while the PID nudges non-zero watts is a
  physically impossible device. That last case is not theoretical — the first
  cut of this policy zeroed too much, three relay restarts in five minutes let a
  Solis cross-check its meter, and **fault 8217 `Meter Select Fail` latched**
  (with the inverter then refusing to act and the relay-side authority estimates
  collapsing to their floors — the 2026-09-26 pattern, from the other side). The
  emulated line also never starts cold: a never-measured voltage is served as a
  believable 230 V (`DEFAULT_GRID_VOLTAGE`), because the inverters poll the meter
  within ~2 s of a relay restart and "45 W at 0.00 V" must never be a thing this
  relay says. The central loop meanwhile **holds** (`ControlLaw::hold()`): feeding
  the made-up 0 W to the PID would chase a grid flow nobody measured, and the
  per-inverter loops keep nudging at the held targets with *live* battery
  readings, so the plant stays put instead of steering by the frozen number —
  which is precisely what the nine hours of 2026-11-27 were doing. `/api/status`
  carries `meter_stale: true`, and the dashboard wears a red
  `meter stale · holding` chip.
- **It shouts when the plant should not be trusted** (`src/alerts.rs`): a 5 s
  watchdog assembles the problems (stale meter feed, links not online-and-healthy),
  debounces them through `MR_ALERT_GRACE_MS` (60 s — reconnect backoff must never
  page), fires every `notify.*` service listed in `MR_ALERT_HA_SERVICES` — new
  problems, cleared problems, and the whole list again every `MR_ALERT_REPEAT_MS`
  (30 min) while anything stays active — mirrors `sensor.meter_relay_alerts`
  (`"ok"` or the problem list) for automations, and `MR_ALERT_WEBHOOK_URL` (unset)
  can add any generic `{"title","message"}` JSON webhook (ntfy, an HA webhook).
  A relay that cannot start — startup discovery refusing exactly when the meter
  answers nowhere — cannot shout for itself, so the `meter-relay-alert.service`
  `OnFailure=` unit does: one push per ten minutes at most (a strict-mode
  crash-loop exits every ~15 s), and it leaves an outage marker in the shared
  StateDirectory so the first clean run after an outage pushes RECOVERED instead
  of silence. Test it live: `sudo kill -9 $(pidof meter-relay)` — OnFailure fires
  only on failure, not on `systemctl stop`.
- **Every connection reconnects on its own** (250 ms backoff doubling to 10 s).
  A dropped link used to leave the service running on a dead socket forever,
  which is what `/api/connections` and the diagnostics page exist to make
  visible: per connection, the discovered identity (and `mismatch` when it
  disagrees with the configured hint), state, last rx/tx, frame and directional
  counters, timeouts/CRC/exception/IO errors, reconnects and a windowed error
  rate. `src/diagnostics.rs` owns those counters; nothing there is on the control
  path.
- **A new inverter of an already-known model** works from `MR_<ID>_DRIVER` +
  `MR_<ID>_PORT` alone (its port is a candidate automatically; identical
  fingerprints are told apart by the configured port, which is what the hint is
  for). **A new model** also needs its meter-poll fingerprint —
  `MR_<ID>_METER_POLL="4:0:76,4:342:2"`, and a row in `driver_meter_poll()`
  (`src/config.rs`) — measured on the live line with
  `crates/meter-relay-rs/scripts/capture-serial.py`. Capture both of an
  inverter's states if it has them: a Solax with no meter scans for one
  (`fc3 reg 11` at both candidate addresses) and only polls active power
  (`fc4 reg 12`, `fc4 reg 74`) once it has found a meter. A model with no
  fingerprint at all cannot be placed, and strict mode will refuse to start.
- **The plant is a priority list, not two hardcoded inverters.** `MR_INVERTERS`
  orders it (default `solis,solax`) and each entry takes `MR_<ID>_*` overrides,
  so the existing `MR_SOLIS_*`/`MR_SOLAX_*` names still work. Entry 0 is the
  primary actuator; the rest are the reserve. Adding a third inverter is another
  id in the module's `plant` attrset plus `MR_<ID>_DRIVER` pointing at a known
  driver; a genuinely new *model* needs a row in
  `driver_defaults()` (`src/config.rs`) and an arm in
  `inverters::build()` (`src/inverters.rs`). Duplicate ports or slave addresses
  are a startup error.
- **Allocation water-fills in both directions**, so surplus PV the main bank's
  charge taper cannot absorb spills into the reserve instead of being exported
  (it exists to cover demand the main bank cannot, and the peak-rate import it
  displaces beats the 12p export). A reserve at `MR_<ID>_MAX_SOC` is skipped;
  `MR_<ID>_ABSORB_SURPLUS=false` makes an inverter discharge-only. `/api/status`
  now publishes `inverters: [...]` rather than named `solis`/`solax` keys —
  `/stats` and the Home Assistant entity ids are unchanged.

- Module: `hosts/grafton-router/services/meter-relay.nix` (imported by
  `services/default.nix`). **It is the relay's entire configuration** — the
  plant is declared there as an attrset applied via systemd `Environment`, so
  behaviour changes are Nix changes (`nixos-rebuild switch`), not edits on the
  host. The two credentials come from sops through
  `sops.templates."meter-relay.env"` + `EnvironmentFile`: the Home Assistant
  token reuses the existing `home_assistant_token` secret (byte-identical to
  what the old `.env` held), and `meter_relay_influxdb_token` is the relay's own.
  There is deliberately **no `WorkingDirectory` and no `.env`** on the host —
  the process CWD is `/`, so a stray `.env` has nowhere to be picked up from
  (dotenvy survives only as a local-development convenience). The dashboard is
  bundled into the store by the crate's own `nix/package.nix`
  (`buildNpmPackage` + a wrapper exporting `MR_WEB_DIR`) — a frontend change
  needs a rebuild, never a file copy.
- To change one setting, edit the `plant` attrset in that module. Non-secret
  values are visible in `systemctl show meter-relay -p Environment`; the tokens
  are not (they arrive via the rendered `/run/secrets/rendered/meter-relay.env`,
  mode 0400 root).
- **Build:** the crate lives in this repo at `crates/meter-relay-rs`. The root
  flake builds it — `hosts/grafton-router/services/meter-relay.nix` calls its
  `nix/package.nix` via `pkgs.callPackage` with
  `craneLib = inputs.crane.mkLib pkgs` (crane is a `flake.nix` input, no nixpkgs
  follow). There is **no separate `meter-relay-rs` input or `flake.lock` entry
  any more**, so a plain `nixos-rebuild switch --flake .` always builds the
  working tree. Live logs: `journalctl -u meter-relay -f`.
- **No Rust toolchain on grafton-router** (no `cargo`, no `rustc`, no `cc`), so
  the crate cannot be built with a bare `cargo test`. One command supplies
  everything for a fast edit/test loop — `cc` is needed to link build scripts and
  the `udev.dev` output for `tokio-serial`'s `libudev`:

  ```sh
  nix shell nixpkgs#cargo nixpkgs#rustc nixpkgs#pkg-config nixpkgs#stdenv.cc \
    nixpkgs#udev.dev nixpkgs#clippy --command bash -c \
    'cd crates/meter-relay-rs && cargo test && cargo clippy --all-targets -- -D warnings'
  ```

  `web/` needs `npm install` once (network); `npm run typecheck && npm run build`
  then work offline.

### Deploying a change (the step that gets missed)

`scripts/deploy-meter-relay.sh` does all of the below and verifies the result
(`--no-rebuild` evaluates and reports only; it refuses to switch on any host but
grafton-router). By hand:

```sh
cd ~/nixos-config
git status crates/meter-relay-rs     # untracked new files are invisible to Nix
git add -A crates/meter-relay-rs     # at least stage any NEW file — see below
git commit -m "…"                    # optional
# (a standalone `nix build` of the package is in the crate README)
sudo nixos-rebuild switch --flake .
sudo nixos-confirm                   # grafton-router has autoRollback — see the top
systemctl status meter-relay && journalctl -u meter-relay -f
```

- **A configuration-only change needs a rebuild, not a special path.** Editing
  the `plant` attrset changes no Rust code, so the built `ExecStart` is
  unchanged; `scripts/deploy-meter-relay.sh` will stop at "build is unchanged —
  nothing to deploy" and *not* switch — use `./scripts/deploy-meter-relay.sh
  --force`, or by hand `sudo nixos-rebuild switch --flake . && sudo
  nixos-confirm`. There is no restart-only path any more: the old `.env`
  shortcut is gone.
- **Verify the running build, don't assume:** `grep ExecStart
  /etc/systemd/system/meter-relay.service` must show the same store path the
  `nix eval` above printed, and `curl -s http://127.0.0.1:8484/api/status`
  should show the new fields (e.g. the PID `"saturated"` flag and the “at limit”
  badge added 2026-09-22).
- **An inverter can be effectively dead with nothing failing.** The relay learns
  what each inverter actually delivers/accepts and clamps the loop to that
  estimate — and because every rule only revises an estimate *down* to what was
  delivered, an inverter that delivers **nothing** at the command it is given
  gives the estimator no evidence to grow on, so the loop never asks for a
  command big enough to stir it. It sits there for as long as the process runs,
  raising no error and logging nothing; the only symptom is a number sitting
  still. Recognise it by an inverter whose `charge_limit` **and**
  `discharge_limit` are both *exactly* `150` (`= AUTHORITY_MARGIN_W`) with
  `battery_power` 0 while the grid is off target. On 2026-09-26 the Solax reserve
  sat like that for five hours *during the Go window*, at 17% SOC, delivering
  0 W — so the plant charged at 3.6 kW instead of 4.6 kW and the reserve failed
  to refill. Fixed in the relay (see `crates/meter-relay-rs/CONTROL-DESIGN.md`):
  a
  silent plant is now offered a ladder of larger commands every 30 s, and the
  60 W/s authority probe integrates over real time instead of over the PID's
  clamped step — that second one was also why the same window's charge crawled
  at 7 W/s and took 17 minutes to reach its rating. Reasoning, the regression
  table, and the diagnostic one-liner: `crates/meter-relay-rs/CONTROL-DESIGN.md`
  §2 and §7. **A relay restart clears a collapsed estimate** (the
  estimates initialise at the configured rating), which is the stopgap if it
  happens again before a rebuild.
- **A healthy inverter can be throttled by the estimator's own conservatism.**
  Because the central loop's ceiling *is* the learned authority, a plant whose
  charge ramps slower than the estimator's `DELIVERY_PROGRESS_W` (50 W inside the
  3 s confirm window = ~17 W/s) is read as refusing, the estimate collapses to
  `delivered + 150 W`, and the command then sits only ~150 W above the plant —
  so the plant ramps at ~6 W/s and the estimate can never grow faster. On
  2026-10-01 the Solis's `charge_limit` crawled 1.4→3.6 kW at ~6 W/s in **both**
  the Go window and midday PV; because the command tracked the estimate, actual
  `battery_power` tracked it too, and a sunny-cloudy afternoon exported surplus
  it could have stored. Diagnose with `solis_charge_limit` rising a few watts a
  second while the central PID is saturated (`saturated: true`, output ==
  min_output) and the grid exports. Fixed by lowering the progress threshold to
  10 W (`crates/meter-relay-rs/CONTROL-DESIGN.md` §2); the regression is
  `a_slow_charging_plant_is_not_throttled_to_its_own_lag`. A relay restart still
  clears a collapsed estimate as a stopgap.
- **A load step is not a refusal — but the estimator used to think it was
  (fixed 2026-11-30).** With the kitchen running, the load falls and the
  command cuts to a few hundred watts, the inverters start coasting down, and
  then an oven or kettle steps on: the command jumps while delivery is still
  *falling* from the previous, lower command. The refusal clock started on the
  gap, delivery could not beat the peak it was falling *from* within the 3 s
  confirm, and `AuthorityLimit` collapsed to `delivered + 150 W` — **991 W on a
  3.6 kW Solis**, at exactly the moment the house needed it. The plant then
  recovered at 60 W/s (~24 s for that gap) and imported ~2 kW throughout.
  `observe` now restarts the refusal clock when the command rises faster than
  twice the probe rate (`AUTHORITY_STEP_RATE_W_PER_S`, 120 W/s), so a new
  demand gets the same ramp window a startup command gets, while a silent plant
  during the 60 W/s probe still collapses. Replaying that hour's 100 Hz Solis
  trace through the estimator: 27 collapses → 7, all within 130 W of the
  ceiling. Regressions:
  `a_load_step_after_a_coast_down_does_not_collapse_the_estimate`,
  `a_refusal_during_the_probe_still_collapses`.
- **The main bank still has no discharge floor, and `MR_SOLIS_MIN_SOC` will not
  give it one.** The Solis exposes no SOC register, so the relay cannot see the
  pack's state of charge at all (`"percentage": null`); it discharges until the
  JK BMS's own undervoltage protection cuts it off. Setting `MR_SOLIS_MIN_SOC`
  looks like the fix and is inert — it makes the slot *claim* to sense SOC, so it
  seeds at 50 % and then never updates, and the floor compares against that
  constant forever. That is how the bank was walked to 0 % on 2026-09-26 (BMS 2
  raised `Discharging undervoltage` and YaMBMS zeroed the discharge request, so
  the house imported ~1 kW for hours against a saturated PID). Closing it needs
  the BMS's SOC ingested into the relay, not a config knob. See
  `crates/meter-relay-rs/CONTROL-DESIGN.md` §2 "Known gap".

**Failure mode 1 — “I rebuilt but the input still runs the old code.”**
This **no longer applies to meter-relay-rs** (it is built from this repo now),
but it is still the rule for the other `path:` flake inputs (`gc-rust-node`,
`frigate-monitor`, the `llama.cpp` forks). Such an input is frozen at the
`narHash` recorded in `flake.lock`, so `nixos-rebuild switch` happily rebuilds
the *old* snapshot; because the resulting `ExecStart` is unchanged, systemd does
not even restart the unit, and the service keeps running the previous binary
with no warning. `nix flake update <name>` first, then compare the store path.

**Failure mode 2 — `vite build` / rustc says a new file does not exist.**
`error during build: Could not resolve "./Tip" from "src/App.tsx"` was exactly
this: `web/src/Tip.tsx` existed in the checkout but had never been added to git.
**New files must be at least staged (`git add`), or Nix cannot see them.** Nix
reads a flake's own directory through the **git fetcher**, which copies only what
git's index knows: tracked files (modified or not) *and staged ones*. A file
that is merely untracked is absent from `/build/source`, so the build fails on a
module that is plainly there in the working tree. Staging is enough; committing
is tidier. This applies to anything the build reads — `src/*.rs`,
`web/src/*.tsx`, `nix/package.nix`.

Note that because the crate now lives **inside** this repo, this flake *is*
git-filtered: a new file must be staged (failure mode 2) and `.gitignore`d build
junk (`target/`, `web/node_modules/`, `web/dist/`) is **not** copied into the
build. Keep `git status` in the crate clean-ish, so the working tree that Nix
reads corresponds to something reviewable.

### The second Solis joins (2026-11-27 evening) — three-phase dialects and an inert plant entry

The plant was declared **`solis,solax,solis2`** that evening (the order is
`solis,solis2,solax` since the primary group below). The second Solis (an
S6 hybrid, battery pack analogue-connected at 48.9 V, **no battery CAN yet**,
AC wiring *temporary — current-limited*) taught the relay its first lesson
about meter **dialects**:

- Its stats side answers at **slave 3** with exactly the sibling's 33xxx map
  (`MR_SOLIS2_DRIVER = "solis"` works unmodified).
- Its **meter port** speaks the Eastron **SDM630** three-phase input-register
  map, measured by listening to it hunt (`solis2-listen`, 12 s answered
  nothing): `fc4 0x00 n6` phase volts, `fc4 0x0C n6` per-phase active power,
  `fc4 0x18 n6` per-phase reactive, `fc4 0x34 n6` the totals block — total
  P@52/S@56/Q@60 — the last at **~100 Hz while no meter answers**, so the
  old single-phase "pass-through from cache" emulator would have served the
  8217-lesson registers at the wrong addresses, held the nudge at a register
  this inverter never reads, and answered its totals with **zeros**.
- The fix is `MeterDialect` (`meter.rs`): each line declares where
  volts/amps/watts/var/VA/energy sit **in the inverter's space** plus a
  `copies` table (L2/L3 mirror L1; totals mirror the cache). Every position
  carrying active power is a legal nudge point and gets the same value, so a
  bulk read stays internally consistent (sum of phases == total — the
  cross-check that latched 8217 once). `MR_<ID>_METER_DIALECT = "sdm630"`,
  default `eem` = the historical map, byte-identical to before for the two
  live lines (regression-tested).
- The S6's meter line is a **fourth ser2net endpoint, `:2003` → ttyUSB3**,
  and the adapter there is an **FT232R, not a CH341** — the pi's Buildroot
  kernel carries `ftdi_sio.ko` but nothing loaded it (the image auto-loads
  no modules; `/etc/init.d/S02modules` grew a `modprobe ftdi_sio` line next
  to ch341). No buildroot rebuild was ever needed: the `.ko` has been on the
  pi the whole time. The new adapter sits on the LAN9512 hub (`1-1.2`), not
  on the flapping external hub.
- **`MR_SOLIS2_NUDGE_LIMIT = "0"` and all power budgets zero make the entry
  inert** (it was inert 2026-11-27 evening; armed charge-only on the night of
  2026-11-28 — see *The S6 reports the BMS, not itself* below, which found it
  had in fact never acted): the relay serves this line the *honest* grid
  reading (so the S6 stops faulting its meter and everything about
  discovery/telemetry/HA entities can be verified) but has no authority to
  steer it — the nudge on the phantom meter is the relay's *only* control path.
  Arming it later is raising `NUDGE_LIMIT`/`MAX_*`/`CHARGE_POWER`, and **first**
  confirming its meter-power sign convention (`MR_SOLIS2_REVERSE = "true"`
  follows the vendor doc's "+ = to grid", unverified on this model): serve a
  known grid power, read the inverter's own `Meter Active Power` block at
  **33130-33131** (33128 volts / 33129 amps alongside), and check the sign. The
  12-second listen-and-block-read scripts live in `/tmp/opencode/solis2-listen.py`
  style: stop meter-relay, single client per ser2net port, read-only FC04.
- Discovery now distinguishes three meter lines whose polls **share start
  addresses** (both Solises bulk-read from 0x00; the S6's per-phase power
  read sits where the Solax's total-power read sits) purely by register
  COUNTS — `MR_SOLIS2_METER_POLL = "4:0:6,4:12:6,4:18:6,4:52:6"`; the
  shuffled-port regression test is `three_overlapping_meter_lines_place_by_fingerprint_not_by_hint`.

### The S6 reports the BMS, not itself (2026-11-28, the night the phantom was found)

The charge-only arming that night was **wrong about what the S6 was doing**, and
the dashboard was why: solis2's `battery_power` tracked its allocator share to
within a few percent, so the plant looked like three inverters charging. It was
one inverter charging and one inverter **echoing the shared bank's CAN data**.

The proof is arithmetic. `meter_power − house_load − solis1 − solax` with the
house at its measured ~940 W leaves **0 W** for solis2, on every sample of the
Go window (2387−940−1482 = −35, 3388−940−1480−1001 = −33, 3250−940−1184−997 =
+129, …). If solis2 were really moving the 0.7–1.4 kW it reported, the plant
needed 1.8 kW of house load to balance, and the house does not draw that at 01:00.

The register map explains it (`solis_modbus` definitions + the Solis hybrid
protocol):

| register | meaning | solis1 | solis2 |
| --- | --- | --- | --- |
| 33133 / 33134 | battery V / A, **the unit's own** | 51.1 V / 15.0 A | 50.4 V / 13.7 A |
| 33141 / 33142 | battery V / A **from the BMS (CAN)** | 50.94 / 13.5 | 50.94 / 13.5 |
| 33143 / 33144 | BMS charge / discharge current limit | 15.0 / 81.0 | 15.0 / 81.0 |
| 33149-50 | battery power, **S32 magnitude + 33135 direction** | −766 W | +690 W |
| **33151-52** | **Inverting Power — AC port, +to grid/−from grid** | **−866 W** | **−5 W** |

`33141-33144` are **identical on both units** — that is the one CAN stream
YamBMS sends to the whole bank, and the S6's battery block (33133/34/49) is
that stream times its own terminal voltage, not a DC shunt of its own. Note
33143 (15.0 A) is a *charge limit*, not a current: don't read it as one.

Two traps make this worse:

- **33149's sign convention is firmware-dependent.** This firmware reports a
  magnitude and puts the direction in `33135` (0 = charge, 1 = discharge) —
  and `33135` moves, so the relay's `status 0 => -power / 1 => power` rule makes
  the published number flap between −690 and +690 W while nothing changes.
  Upstream hit the same thing (`solis_modbus` PR #579: some S6 firmware reports
  a *signed* value instead, and applying the direction twice flips it).
- **The S6 reads the emulated meter but does not act on it** — it is still in
  its off-grid/bypass state from commissioning (status 4, "Bypass Inverter
  Running"), so no meter nudge can steer it. Until its grid standard / storage
  mode / meter setting are commissioned on the unit, solis2 is *not* an actuator
  no matter what the relay commands.

**What the relay publishes now** (`sensor.<prefix>_inverting_power`, polled
from 33151 n2): the unit's own AC-port power, which is the only per-unit
measurement that is not the BMS. On the HA Overview dashboard both Solises show
that as *actual (AC port)*. ~~The two `battery_power` rows stay, labelled
`battery register` / `battery register (CAN echo)`, because the difference is the
diagnostic.~~ **Retired outright 2026-12-01** (owner call: a figure no part of
the plant acts on does not belong on a dashboard — see the retirement note in
the crate README and `SolisInverter::readings`): AC-source units publish no
battery power at all (the driver returns NaN as the single choke point; the HA
trio `sensor.solis2_battery_power` / `…_charge_power` / `…_discharge_power`
and the dashboard's amber phantom note are gone, and `retire_phantom_battery_entities`
deletes the HA entities older builds created at startup). `inverting_power` is
also in `/api/status` as `inverting_power`. The raw registers remain reachable
for diagnosis over `/api/modbus` (33133/33134/33135/33149).

**solis2 in the HA energy dashboard (2026-12-01).** The battery trio stayed
retired — the dashboard's kWh comes from the AC port instead: the relay splits
the signed inverting power into `sensor.solis2_ac_charge_power` /
`sensor.solis2_ac_discharge_power` (never both non-zero; the sign pin is
`the_ac_split_puts_the_watts_on_the_side_the_port_is_actually_on`), two UI
"Riemann sum integral" helpers integrate those into
`sensor.solis2_ac_charge_energy` / `…_discharge_energy`, and `.storage/energy`
carries a battery row over the pair (`stat_rate` = `sensor.solis2_inverting_power`).
The `_ac_` in the names is load-bearing: these are port measurements, not the
retired register. The same change wired the tariff: `sensor.energy_current_price_per_kwh`
is now `MR_PRICE_IMPORT_DAY` (0.3425, 05:30–00:30) / `MR_PRICE_IMPORT_NIGHT`
(0.094, the same 00:30–05:30 Go window the charge regime uses) and a new
`sensor.energy_export_price_per_kwh` (`MR_PRICE_EXPORT`, 0.12), both with a
`measurement` state class so the recorder keeps price history — a price sensor
without one has no long-term stats at all. `.storage/energy` references them as
`entity_energy_price` / `entity_energy_price_export` (HA renders export cost
through the auto-generated `sensor.meter_export_energy_compensation`); the old
static 8.5p/15p numbers are gone. HA's cost sensor prices each energy delta at
the price entity's *live state*, so the tariff now changes where everything
else changes: a commit to `services/meter-relay.nix`.

**The naming pass (2026-12-01): `sensor.inverter_*` → `sensor.solis1_*`.**
`MR_SOLIS_NAME` had already made every friendly name say Solis1 while the
entity ids still said the bare "Inverter" — ambiguous once a second Solis
existed, and it is what the energy dashboard's battery row and the Lovelace
cards display. `MR_SOLIS_HA_PREFIX` is now `solis1`, the authority entity
follows its lead unit's prefix (published by `publish_reserve` as
`{prefix}_authority`, friendly `{name} Authority`), and the HA side was
renamed in lockstep while the container was stopped: the four Riemann-sum
helpers (config-entry `title`, `options.name`, `options.source`), the entity
registry, `.storage/energy`, `automations.yaml`, the configuration.yaml
voltage-difference template, the Lovelace dashboards, and the recorder's
`statistics_meta` rows — metadata ids move in place, so all kWh history
follows the entities (verified: 3992 kWh of discharge on the renamed
`sensor.solis1_battery_discharge_energy`, not a fresh 0.00). Internal ids
(`solis`), `MR_SOLIS_*` variables and `/api` ids are unchanged. The old REST
entities vanished on the restart by themselves. One trap paid while learning
this: a whole-storage jq must use `|= map(...)` or `walk(...)` — a streaming
`(.data.entities[] | select ... | .entity_id = ...)` program emits *only the
matched rows* and `cat` over a `.storage` file with a JSON stream corrupts
it beyond HA's tolerance (it quarantines the file and starts with an empty
registry: every custom name, area link and one automation gone until the
`/tmp/ha-solis1-rename-backup-*` restore). The two dead
`sensor.inverter_ac_energy_cost*` leftovers were deliberately left alone.

**Read the truth from the AC side.** When a Solis looks like it is charging,
confirm with 33151 (or, for the S6, the balance above) before believing the
battery block. The `Meter Active Power` block (33128-33131) is only the
*external meter* the unit reads — on the S6 it stays near zero while our line is
served, which is itself the tell that the unit is not on-grid.

### The S6 dropped the emulated meter as implausible (2026-11-28 midday)

At 09:54 solis2 went from idle (−43 W) to a **3.2 kW charge** and stopped being
an actuator entirely. It was not a control-loop problem: with the relay serving
it 0 W (kp = 0), −1 kW of export (normal), **+3 kW of import** (kp = −3, nudge
clamped) and finally with the relay stopped and no meter at all, the AC port sat
at −3.22 kW every time. Its own meter block (33257+, where the inverter records
what it read) held **zero** throughout, while solis1's tracked the served watts.

The emulated SDM630 was the reason. Its totals block was mapped with a
4-register stride — total P @52, S @56, Q @60 — while the Eastron layout is
consecutive 4-byte floats: **52 total W, 54 total VA, 56 total VAR, 58 total
PF**. With the nudged watts substituted into 52 and the grid meter's own kVA
left at the other positions, a nudge larger than the house's apparent power
made the meter claim *"1.58 kW through 0 VA at PF 0.00"* — the same class of
physically impossible device as 0.00 V at 45 W, which is what latched fault
8217 once before. The onset fits exactly: solis2 followed while the nudge was
near zero (where W ≈ 0 is consistent with any VA) and fell over the moment the
09:49 demand step pushed the served watts past the house's real kVA.

Two fixes, both in the emulation rather than the loop:

- **The real Eastron totals.** `apparent_power = [18, 54]`,
  `reactive_power = [24, 56]`, `power_factor = [58]`, and
  `copies = (52,12), (54,18), (56,24)`.
- **A self-consistent device** (`MeterDialect::consistent_totals`, sdm630 only):
  apparent power follows the substituted watts (VA = |W|), reactive power is
  zero and PF is ±1 — a purely resistive exchange. The grid meter's own VA/VAR
  cannot be reused once W is substituted, because they describe a different
  active power. The EEM line keeps its historical values untouched.

`modify_response`'s PID step also moved from **per matching register to once per
request**: a read can carry the active-power position twice (per phase and
total), and stepping the loop per register advanced it several times for one
instant — and, on a dialect that derives VA/PF from it, let the derived figures
disagree with the W in the same answer.

Two operational facts learned while diagnosing it, both worth keeping:

- **The S6 obeys the BMS charge interlock.** `switch.yambms_yambms_1_charge_enabled`
  → off stopped the charge in **12 s**; back on resumed it in **11 s**. That is
  how the latch was confirmed, and it is the safe way to park a unit that is
  charging when it should not be.
- **The unit does not send `Meter Select Fail` for this one.** The meter is simply
  dropped (all-zero meter registers) and the inverter falls back to its own
  policy, which here meant charging at its AC limit — much harder to spot than a
  latched fault code, and easy to mistake for a PID problem.
- **The drop is latched inside the inverter, not re-evaluated per poll.** Fixing
  the emulation and restarting the relay did not revive it, and neither did a
  75 s meter outage. A **storage-mode transition** did: writing `43110 = 1`
  (plain Self-Use) took the AC port from −3.2 kW to **+2.65 kW** at the write,
  and restoring the original `51` afterwards left it idle instead of charging.
  That is the remote way to clear this class of state; a power cycle is the
  fallback.


### The phantom closed a positive-feedback loop (2026-11-28, the night of the oscillations)

Arming solis2 with a phantom measurement did not just mislead the dashboard: it
made the plant oscillate. At ~04:18–05:29 the second Solis limit-cycled between
charging and **exporting** at its AC port:

```
time     grid_W  pid_out | solis tgt/batt | solax tgt/batt | solis2 tgt/batt dlim clim
04:22:16    2931       0 | -3540/-3528 |     0/    0 |  -150/ 628.0    0  150
04:22:36    8567       0 | -3600/-3612 |     0/    0 |  -150/4430.0    0  150
04:22:56    2900       0 | -3361/-3235 |     0/    0 |  -150/ 218.0    0  150
04:23:16    3956       0 | -3600/-3379 |     0/    0 |  -150/-4169.0   0  150
```

Measured from the recorder (2 s samples) over the Go window: **±3.9 kW at
solis2's AC port with a ~66 s dominant period, 166 large sign crossings in
4.4 h**, dragging the plant's grid flow between 1.6 and 8.6 kW. solis1 held
−3.6 kW the whole time, which is what excludes the central loop: no 66 s
component in the primary actuator, only in solis2 and in the grid meter that
follows it. (The ~10 s "period" an autocorrelation also finds on solis1 and on
the meter is the poll cadence aliasing, not a loop.) Cross-checked against the
grid meter at 04:38, which is a separate instrument: import 8550 W when solis2's
AC said −3089 W (charging) and 2150 W when it said +2900 W (exporting), with a
~1.15 kW house — the AC register's sign is real, and 33151 was the only signal
telling the truth while the battery block flapped ±6 kW.

Cost, from the same history: **16.21 kWh into the bank** (SOC 44 → 95 %), split
**13.61 kWh solis1 / 4.13 kWh net solis2** (6.42 in, 2.29 kWh *back out*). The
point of the second unit was more charge per night; it delivered a third of its
sibling's and fought the plant for four hours.

The algebra shows why it had to oscillate. The per-inverter loop is P-only on
the *emulated meter*:

```
error  = target − measurement           (both "positive = discharging")
nudge  = clamp(Kp · error, ±nudge_limit)
the nudge REPLACES the meter register the inverter polls, then REVERSE negates it
```

At 01:39, with target −1500 W and the phantom reading −6010 W: error +4510 →
nudge **+1353** → the S6 is shown −1353 W, i.e. *export*, so it stops charging
and dispatches. But that −6010 was mostly **solis1's** work. So every correction
solis1 made arrived at solis2's PID as its own error, solis2 answered at the
nudge limit, its real answer moved the bank, and the bank came straight back at
it. Gain ≥ 1, delay = poll + inverter ramp → the only stable solution left is a
limit cycle. The `clim 150` column is the same story on the allocator side: the
learned-authority governor was told "asked 1500 W, delivered −6669 W", so it
collapsed solis2's charge authority to `AUTHORITY_MARGIN_W` (150 W, the floor)
and re-probed (−1119, −940, −723 …) only to collapse again — which is also why
the allocator never gave it a real share.

**The fix is `MR_<ID>_POWER_SOURCE=ac`** (`PowerSource` in `inverters.rs`): the
control measurement, the allocator's delivery observation *and the freshness
gate* move to the unit's own AC-port register (33151). Complete for this unit
because it has no PV strings and no load on its output, so every AC watt is a
battery watt (less ~8 % conversion). solis1 and the Solax keep `battery` — their
blocks are their own shunts.

**A measurement swap is a sign swap waiting to happen, so the sign is pinned by
tests, not argued** (`inverters.rs`, `inverter_controller.rs`):

- `both_control_sources_agree_on_the_sign_of_one_physical_flow` — for one flow
  direction, both sources must produce the same sign, charging *and*
  discharging. This is the "positive = discharging" contract the loops assume.
- `the_ac_source_is_not_run_through_the_status_word_negation` — the battery
  register's sign comes from `33135` (`status 0 => -power`); the AC register
  carries its own sign, so applying the status rule to it as well would measure
  the opposite and turn the loop positive-feedback with 1500 W behind it.
- `the_freshness_gate_follows_the_selected_source` — gate the register the loop
  reads, or freeze on a live signal / trust a dead one.
- `the_loop_corrects_towards_the_target_on_a_reversed_three_phase_line` — an
  under-charging unit is served *import*, an over-charging one *export*, through
  the live solis2-shaped line (`reverse` on, `sdm630`, total power at 52).
- `a_phantom_battery_figure_never_steers_the_loop` — the two sources are fed
  opposite situations; the served watts must follow the AC one. Fails the moment
  the bank echo is wired back in.

Startup also refuses a source a driver cannot produce: `supports_ac_power()` is
false for the Solax, so `MR_SOLAX_POWER_SOURCE=ac` is a startup error rather
than a silent fallback to measuring something else.

**Verified live 07:12 UTC, 3 minutes after the switch** (1 Hz sampler, solis2
asked for 0 W in balance mode): the PID's own `error` matched `target −
inverting_power` within 50 W (20 W deadband + poll skew) and the phantom by a
margin of 1775 W — the loop is measuring the AC port. solis2 sat on its set
point: **mean 1 W, range −29…+39 W, stdev 21 W** (that is 0.5 % of the ±3.9 kW
it was swinging an hour earlier), grid stdev 50 W against the 948 W the same
sampler recorded pre-fix, and regressing Δ(AC measurement) on the error that
produced the nudge gives **slope +0.57, r +0.45**: the unit moves *towards* the
target. The phantom still reads 1584 W — the bank, unchanged — and now steers
nothing. The charge ceiling is no longer collapsed either: `charge_limit` reads
3600 W, so tonight's window is the first real test of solis2's share.

**The dashboard was the last liar (same morning, 07:20).** An hour after the
switch the relay's own dashboard still showed **both** Solises discharging
~1.8 kW while `sensor.solis2_inverting_power` read 0 W and the BMS agreed with
the AC side: solis1 was discharging 1804 W DC (1579 W AC) and solis2 was idle,
its panel printing the phantom, `battery_power` = 1771 W = the bank. The switch
had moved the *loop*'s measurement and left the *picture* behind, which is the
same failure mode as last night in a different costume: a panel showing a figure
no part of the plant acts on. `/api/status` now carries `control_power` (what the
loops measure) and `power_source` (`battery` | `ac`) per inverter, and every
panel figure — headline number, charging/discharging/idle badge, the "refusing"
note, the reserve sums, the chart series — reads `control_power`. An AC-source
unit says so. ~~shows the phantom as an amber note ("battery register reads
1771 W — that is the shared bank")~~ — that note, and the figure behind it, were
retired everywhere on 2026-12-01 (see "What the relay publishes now" above):
the relay now publishes no battery power for AC-source units at all. Note the AC figure is legitimately **larger** than the DC one
when discharging (1579 W at the wall from 1804 W out of the bank here) — that is
conversion loss, not missing power, and the panel's Tip says which end is which.

**And the page itself could not be trusted to reload.** `ServeDir` answers with
`last-modified: 1970` (Nix normalises store mtimes) and the router sent no
`Cache-Control` and no `ETag`, so every deploy looks identical to a browser and
heuristic freshness hands a 1970-stamped `index.html` about 56 years of
validity: the corrected panel above was live and the page still showed the old
one until a hard refresh. Three classes, three policies (`web.rs`): `/assets/*`
is content-hashed, so `public, max-age=31536000, immutable` — a cached copy can
never be the wrong copy; the entry document and the SPA fallback get `no-cache`
(revalidate every load, the file is ~1 KB); the JSON endpoints get `no-store`,
because a browser-rewound `/api/status` is the same class of lie as a stale
bundle. Verified from the live host: `/`, `/index.html` and an SPA route answer
`no-cache`, `/assets/index-*.js` answers `immutable`, `/api/status` and
`/api/connections` answer `no-store`.

### The primary group: both Solises share the discharge (2026-11-28)

The reserve model assumed **one** primary actuator (`index == 0`). With solis2
wired, commissioned and driven by an honest AC measurement the plant wanted
something else: both Solises on line for every discharge, **dividing it**. The
positional rule could not say that, and water-filling two units on one bank is
the wrong shape anyway — it pours everything into the first and leaves the
second idle until the first runs out, which is the single-unit wear a second
inverter exists to avoid.

So `primary` became a policy flag (`MR_<ID>_PRIMARY`, defaulting to the first
entry so no other host changes) and the allocator now speaks of a **primary
group** and a **reserve group**:

| | |
| --- | --- |
| Within the group | demand **divides in proportion to each member's observed authority** — 2.2 kW through the 3.6 kW and the 3.0 kW unit is 1.2 and 1.0 kW, not 2.2 through the first. *(Superseded 2026-11-30 by the single rotating lead below — the reasoning that made it safe to reverse, and the tests, moved with it.)* |
| Group limit | the **sum** of the members' authority. The wake test compares `needed` against that, so the Solax now wakes past ~6.6 kW instead of past one unit's 3.6 |
| The reserve | water-fills only what the group could not cover; same wake delay and release hysteresis |
| Proportional, not equal | a member whose authority collapses (tapering pack, dead line — the failure the phantom taught us about) automatically carries less instead of being commanded power it cannot deliver |
| No primary at all | `Allocator::new` promotes the first entry: a plant with nothing on line cannot control the grid, and the flag makes that misconfiguration reachable for the first time |
| Telemetry | `ReserveState` codes kept verbatim (`solis_only` now means "the group alone"); `primary` per inverter is in `/api/status`; `sensor.solax_authority` follows the inverter **called** `solax` rather than index 1 — which since the group arrived is the second Solis, so the old positional code would have published solis2's authority under the Solax's entity id, silently, to anything automating on it |

Deployed plant: `solis,solis2,solax`, `MR_SOLIS2_PRIMARY=true`, ceilings **and
nudge limit** at the unit's 3.0 kW rating. The nudge limit matters as much as
the ceiling: it is the inner loop's only lever, so a 1500 W clamp caps the
command no matter what the allocator asks, and the authority learner then reads
the shortfall as the battery refusing power and collapses the unit's limit to
its 150 W floor — last night's signature, self-inflicted.

#### Two start-up bugs the group exposed (same deploy)

Deploying the group made solis2 freeze at **163 W of discharge authority for as
long as it was watched**, meeting every command it was given — and the freeze is
the interesting part, not the collapse:

- **The recovery path was unreachable.** `AuthorityLimit` relaxed its estimate
  back toward the rating only while the loop was *leaning on the estimate*
  (`commanded >= value - 50`). Under water-filling a primary is always asked for
  the whole remaining demand, so that held. Under a **proportional** split a
  member's command is only its share, usually far below its own estimate, so the
  relax could never run: never asked for the power that would prove it had
  recovered, therefore never allowed to recover. Fixed by a second way to earn
  authority — real power flowing (`>= 20 W`) and the command met — and the gate
  is deliberately on **delivery, not command**: gating on the command re-creates
  the same dead zone one level down, because a starved member is asked for little
  *because* its estimate is low. What keeps an over-optimistic climb honest is
  the deficit path, which snaps the estimate to observed delivery 3 s after a
  command stops being met.
- **The collapse itself was a start-up race.** The split hands an inverter its
  demand the instant the relay starts, but that unit's own loop still has to wind
  its nudge up from zero through the S6's meter-driven current control: seconds.
  Measured — 3.0 kW ceiling to the 163 W floor in under 4 s after the restart.
  A `grace_until` window (15 s, restarted when a measurement gap closes, since
  the loops start over there too) treats a gap inside it as a ramp: the stall
  clock is pushed out and the baseline tracked, and **no conclusion is drawn**.
  It is a head start, not a pardon — `a_command_the_plant_has_not_had_time_to_act_on_is_not_a_refusal`
  pins that a plant still refusing at 40 s is collapsed exactly as before.

Both are pinned by tests rather than by reasoning (`a_group_member_asked_for_less_than_
its_authority_still_recovers_it`, `a_command_the_plant_has_not_had_time_to_act_on_is_not_a_
refusal`), and the ordering matters for anyone reading this later: with the earn-floor at
300 W the first test still failed at exactly 300 W, which is what showed the floor was in
the wrong place.

#### What the full bus probe changed

`probe-statsbus.py` (scratch, `/tmp/opencode`) sweeps 33000-33259 (fc4) and
43000-43159 (fc3) on **both** Solises at the same instant and prints where they
differ. It replaced three assumptions:

- **No rated-power register exists on the bus**, and the two units share one
  register map — every difference is a measured quantity, a counter or a
  setting. The ceilings therefore come from the owner's spec (unit 1 = 3.6 kW,
  unit 2 = 3.0 kW, newer revision), *not* from the wire; what actually binds is
  learned per unit plus the BMS broadcast. Saying so in the config beats letting
  a copied 3600 imply a measurement.
- **The pack's limits are identical on both**: 33143/33144 (CCL/DCL) read 81.0 A
  on each — the same CAN value, because the bank has one BMS. At 52 V that is
  4.2 kW, above either rating, so neither unit is BMS-capped at its own ceiling,
  but **the pair is capped by the pack**: 3.6 + 3.0 kW is ~125 A through
  terminals whose DCL is 162 A. Hence tandem discharge is watched as a *bank*
  quantity (the overnight watchdog now alerts above 150 A and on YamBMS
  `dcl_derating_reason`, which is the BMS admitting it cut the inverters).
- solis2's `Max-Grid-Charge-Current` is **30 A** (43074, mirrored at 33247)
  against solis1's **99 A** — a charge cap near 6.9 kW, i.e. not the constraint
  the earlier config comment believed it to be.
- **The phantom, caught in the act**: solis2 idle with its sibling discharging
  1.7 kW, solis2's 33134 read 36.7 A — equal to its own 33142, the BMS's *bank*
  current, to 0.1 A — and its 33149 pair computed 1919 W from that borrowed
  current at its own 52.3 V, while 33151 (AC port) read **0 W**. solis1's 33134
  (37.4 A) matched its own 1963 W at 52.5 V, and its 33151 read 1717 W. The
  battery block is a shunt on one unit and a CAN echo on the other; only the AC
  register tells them apart. "Idle but reading power" is a signature worth
  re-checking whenever a battery figure on this plant looks merely plausible.

### Efficiency: one lead inverter at a time, rotating hourly (2026-11-30)

Owner's decision, same reasoning as moving the grid target to zero: **efficiency
now outranks running both Solises together.** An operating inverter pays its
fixed losses whatever it carries, so 2 kW through one unit is cheaper than
1 kW through each of two — and the proportional split of 2026-11-28 meant the
house *almost never* drew enough to need both. The wear that split existed to
spread is now spread across **time** instead of across units at once.

Balance mode runs a **single lead**:

| | |
| --- | --- |
| Discharge | one member of the primary group **leads**: it carries the whole demand up to the authority it has been *observed* to deliver. The other Solis is second in line and gets only the overflow past that; the Solax stays third, the only reserve, waking past the pair's summed authority as before. Below the lead's authority, exactly one inverter runs — not a trickle through each. |
| Rotation | the lead walks the group on the epoch clock: `group[(now / MR_LEAD_ROTATE_MS) % members]` — one hour each on this plant, so the two Solises swap on the hour (an hour is an epoch hour, so the swap lands on wall-clock hours in this timezone; DST shifts which unit gets the odd hours, never the alternation). It is a pure function of time: a restart mid-hour does not re-shuffle who is leading. A member that has stopped reporting or sits at its SOC floor is skipped; if none report, the rotation falls back over the whole group. |
| The crossover | deliberately **not** a configured 3000 W: the second Solis joins when demand exceeds the lead's *learned* authority — capped at each unit's own rating (3.6 / 3.0 kW) and lowered by whatever that unit has actually demonstrated. That is what "~3000 W" means physically: each inverter's own proven capacity, and the exact number the smaller 3.0 kW unit runs to. |
| Charge — daytime surplus | the same fill order: below the lead's charge acceptance, **one** inverter absorbs (same fixed-loss argument). |
| Charge — the Go window | deliberately **not** rotated: `split_charge` still runs **both** Solises at their full `charge_power` simultaneously — "when charging during the night we will always use both Solis as we need max power" (owner, 2026-11-30). The short cheap window outranks the losses. Pinned by `the_go_window_charges_both_group_members_at_full_rate`. |
| Objective | `MR_METER_TARGET_POWER = "0"` (was `"50"` = a standing 50 W export, meter reading −50 W). The plant now covers the house and exports nothing the house could have stored. Code default moved to 0 with it. |
| Telemetry | `/api/status` carries `lead: true` on the inverter on duty this hour; the dashboard's panel sub-label switches to **lead**, and the reserve panel's "Primary alone" stat became **Lead now** (the authority the demand must exceed before the second Solis joins). The `solis_only` Influx code still means "the group alone". |

Things that interact and were re-checked, not changed:

- **Reserve wake/release** still compares `needed` against the **summed** group
  authority, so the Solax's threshold is unaffected by who leads.
- **The standing member's authority.** An idle follower is never commanded, so
  it cannot collapse (collapse needs an unmet command), and its estimate waits
  intact for its own hour. A member whose estimate *had* collapsed — the
  163 W signature of 2026-11-28 — now gets an hour each day in which it is
  commanded up to the full demand, which is exactly the situation the earn-back
  path needs: `a_collapsed_member_recovers_its_authority_when_it_leads`
  replaces the proportional-split recovery pin.
- **The swap itself is a load step on both sides**: the outgoing unit coasts
  down while the incoming one chases the whole demand from zero. That is the
  shape the step-rate exemption (`AUTHORITY_STEP_RATE_W_PER_S`, the 14:04:38
  trace above) was built for, and the per-unit slew limiters make the
  redistribution a sub-2 s ramp, not a step.

The new semantics are pinned by
`the_primary_group_runs_the_lead_alone_below_its_authority`,
`the_other_group_member_picks_up_only_the_overflow`,
`the_lead_swaps_between_the_groups_members_every_hour`,
`a_lead_that_lost_authority_hands_the_rest_to_the_other_member` and
`the_lead_absorbs_the_surplus_before_the_other_member`.

Reverts, smallest first: `MR_LEAD_ROTATE_MS = "0"` pins the lead to the first
reporting member (the old always-solis1 duty); the grid target is that one
value; the proportional split itself is commit `3d1e6e7`'s `allocation.rs`.

### The idle Solis goes fully off: standby sleep on 43007 (2026-11-30, live same day)

The single-lead rule leaves the other Solis standing by — and standby is not
free: measured at the plant, an idle-but-Generating solis1 pulled **~121 W
from the AC side** (sleeping: ~110 W), and solis2 draws **~40 W from the
bank** even doing nothing. The rotation was hourly, so the sleep experiment
could only have ~45 spare minutes an hour anyway; both facts moved the
rotation to **daily** (`MR_LEAD_ROTATE_MS = "86400000"`, parity flips at
midnight UTC) so a sleeper sleeps for its whole ~23 h off-shift. The Go
window does not fight the swap: charging wakes everything and outranks sleep
by design.

**The mechanism** came from the `solis-modbus` community (issue #476) and was
**proven on this plant before the code shipped**: `43007` holds a remote
on/off switch — write **222 (0xDE) = off, 190 (0xBE) = on**, as decimal
values over FC6 to the inverter's Modbus slave id. The live test (17:36:43Z, solis1 standing by): `43007=222`
→ confirmed, status Generating → **Waiting**, the stats link kept answering
(~0.5 polls/s), solis2 held the house, grid stayed ~0 W, zero journal noise.
`43007=190` at 17:40:13 → back to **Generating by 17:42:31**. So both
directions are Modbus-reachable, the wake takes under a minute, and the
sleep is always undoable from the relay itself. (The remote-dispatch block
44100+ was ruled out first: `34502` capability ≠ 0xAA55.)

| Piece | Where |
| --- | --- |
| Driver contract | `InverterDriver::power_ctrl() -> Option<PowerControl>` (register 43007, on 0xBE, off 0xDE on Solis; `None` on Solax — a plant that sets `MR_<ID>_SLEEP_STANDBY=true` on such a driver **fails at startup**, same contract as `supports_ac_power`). `is_asleep()` reads the **polled** 43007 (it joins `SOLIS_REGS`), so physical state is a cache read, and an unread register reads "not asleep" — the fail-safe direction. |
| Who decides | `Allocator::update_standby` (end of every `split`/`split_charge`). The allocator only states a **wish** (`desired_sleep`); writing Modbus is the controller's job. |
| Sleep is wanted only when | balance mode (never the charge regime), the reserve is neither engaged nor waking, the member is **not the lead**, its next scheduled lead turn is further off than `sleep_after + wake_before + 90 s boot margin`, it has been assigned (effectively) nothing — `|target| < 50 W` — for `MR_STANDBY_SLEEP_AFTER_MS` (10 min live), and **another primary is still reporting**. The last unit up must never sleep. |
| Wake is demanded when | any of those flips — charge, reserve activity, `MR_STANDBY_WAKE_BEFORE_MS` (5 min) + `SLEEP_BOOT_MARGIN_MS` (90 s) before its own lead turn, or the sibling going dark. |
| Who writes | `Controller::sleep_loop` every 5 s: compares wish vs `is_asleep()` and writes the power-control value through the **stats bus** group (`write_register`, FC6, serialized against the poll). Physical state = the device's own register, so a lost/refused write retries and a never-taken sleep shows honestly on telemetry. |
| Rotation guard | a sleeper (or a unit woken less than 90 s ago — registers answer a full minute before the bridge produces) is **not a rotation candidate**, so the swap never hands the house to a dark inverter; the parity is computed on the full group so a mid-period wake cannot renumber everyone else. |
| **The authority hole the experiment exposed** | a *remote-off* unit keeps polling and keeps reporting — it is not `stale`, and its learned 3.6 kW was still being summed into the group authority, so the split would command power it cannot deliver and the Solax would never wake. Fixed in `allocation.rs`: `asleep` threads through `InverterState`, and a sleeper contributes **zero** to `limits()` / `primary_discharge_limit()`, is skipped by the fill, and freezes its authority learner (its first real measurement after a wake re-enters through the start-up grace exactly like a cold start — see `observe`'s `seen` flag). |
| Telemetry | `asleep` + `desired_sleep` on `/api/status` per inverter (allocation and dashboard row); the dashboard panel shows **sleeping** as the role and the badge reads `asleep` / `waking` / `sleeping…` while a transition is pending. |

Pins: `a_standing_primary_sleeps_yields_authority_and_wakes_for_its_turn`
(grace → wish → physical sleep → authority zero → timely wake → woken unit
leads with grace) and `the_charge_regime_and_a_dark_sibling_wake_a_sleeper`
(the two hard overrides).

Revert: `MR_SOLIS_SLEEP_STANDBY`/`MR_SOLIS2_SLEEP_STANDBY = "false"` (a unit
already asleep stays asleep only until the loop notices the wish flipped —
the wake is demanded and written on the next 5 s pass); `MR_LEAD_ROTATE_MS`
back to `"3600000"` restores hourly; `inverters.rs`'s `power_ctrl` is the
43007 constant in one place.

### Battery-refusal dark standby: an empty bank gets no warm bridges (2026-11-30, evening)

Two hours after the sleep feature shipped, the bank ran out and the plant
exposed the gap in it: **the ordinary sleep rules deliberately refuse to
sleep anything while the reserve is engaged or a member is being commanded
load** — protections that are right for a brownout or an overflow, and wrong
for an empty battery. Live at 19:5x: solis1's learned authority collapsed to
**234 W** (the learner's own measurement of "the battery refuses"), solis2
led with **766 W commanded against −49 W delivered**, solax sat at its 20 %
SOC floor, `unmet` pinned at 1441 W — and all three inverters Generating,
warm, ~160 W between them, for hours, until the Go window. The engagement
rule had even *woken* solis1 out of a sleep that was doing fine.

**Dark standby** inverts the rule exactly where the evidence justifies it.
The entry signal is the **measured flow, not the learned authority** — and
the tests earned that distinction: a collapsed estimate does not stay
collapsed, because the loop commands whatever its own estimate says, so
`delivered + margin < commanded` keeps losing the chase and `value` chases
its floor back up at the relax rate, oscillating past any fixed collapse
threshold. Watts are the honest witness. So: when **every sleep-capable
primary** is reporting fresh, awake, and **(almost) zero delivered watts
while `needed` is still asking for power** (≤ 120 W either direction), with
no sun on their PV inputs and the charge regime closed, sustained **5
minutes**, the plant sleeps **everything it can — including the lead and the
last one up**, the two exemptions the ordinary rules insist on. Between
probes nothing wakes; a dead bank needs no warm bridges.

| | |
| --- | --- |
| Probe | one unit per period (`MR_DARK_STANDBY_PROBE_MS`, 30 min live; `0` disables dark standby entirely): the **rotation-parity** unit, so the probe duty alternates along with the shifts. It wakes ~10 min after entering the dark, runs a 3-minute window: ~90 s of boot, then the collapsed loops command it — **at probe scale only (`DARK_PROBE_CAP_W` = 300 W hard cap while the latch holds)** — and read the battery register. The cap exists because the *authority* is not a safe number here: a sleeper's estimate is either frozen at pre-dark or climbing back up the re-probe ladder toward full rating (the ladder's whole job is re-finding capacity on a silent plant), and 2026-11-30 22:16 proved what that means when the probe's bank sag-answered and released the latch: the plant drove **2970 W into the sagging pack** (nudge 913 W, owner watched the voltage drop) before the BMS cut it. 300 W is above the 120 W answer threshold with headroom, and survivable depth-of-discharge even when the answer is a fluke. |
| Answers that end it | **sustained watts** (`delivered_now ≥ 120 W` for 5 s — the raw measurement, not the smoothed authority, which is far too slow for a 3-minute test), **sun** (≥ 50 W on a woken primary's PV input — a dark bridge cannot charge from the sun, and the probe is also how a dark plant notices morning), **a stale probe** (refusal unproven → warm plant is the safe error), or **the Go window opening** (the night charge must find every bank ready — one charge tick clears the latch outright). |
| No answer | the window closes, the wish flips back, and the next probe earns its 30 min. |
| What it can't sleep | the Solax — no documented remote on/off on that make — so an empty bank still leaves the little reserve warm; its standby draw is the remaining waste. |
| Safety | entry requires **fresh** data on every primary (a measurement blackout is never refusal) and every one of them *awake* (the zero must be measured here, not inherited frozen from before a sleep), one answering primary rules it out (`a_plant_that_is_answering_never_goes_dark`), and the whole group must sit at zero watts for a full 5 min (start-up races and BMS blips do not get a plant put to bed). The authority freeze that comes with sleeping a unit is the same one the rotation already trusts, and on release the woken members re-enter through the start-up grace like any wake. |

Pins: `a_refusing_bank_goes_dark_and_even_the_lead_sleeps` (collapse → dark
→ probe → no watts → dark again, **including the 22:16 shape: a ladder that
climbed the sleeper's estimate to rating must still only ever command the
probe 300 W**), `a_probe_that_gets_watts_ends_dark_standby`
(→ the plant commands the woken lead and wakes the sibling),
`the_charge_window_lifts_the_dark_latch`, `a_plant_that_is_answering_never_goes_dark`.

Telemetry: `reserve.dark_standby` on `/api/status`, and the dashboard's
Reserve panel grows a **dark standby** badge — idle on purpose, not idle
because something is broken. Revert: `MR_DARK_STANDBY_PROBE_MS = "0"` (an
already-dark plant wakes on the next tick the latch reads disabled).

**Same evening, 22:16–22:21, two more live lessons** (both shipped in one
follow-up commit before the charge window):

- **22:16 — the probe must command probe scale.** The sagging bank
  sag-answered a probe (≥ 120 W for 5 s → a correct release), the latch
  dropped, and the plant instantly handed solis2 **2970 W** — because what
  a loop commands is its *learned authority*, and a sleeping unit's
  estimate is either frozen at pre-dark or re-climbing the re-probe ladder
  toward full rating (the ladder's entire job is re-finding capacity on a
  silent plant — exactly the wrong instinct against an empty battery).
  Owner watched the pack voltage drop; the relay's force-target API held
  solis2 at 0 while the fix built. Fix: `DARK_PROBE_CAP_W` = 300 W hard cap
  on every sleep-capable primary's discharge (fill, `limits()`,
  `primary_discharge_limit()`, and the telemetry's limit figure) **while
  the latch holds**; pinned by pushing a test sleeper's ladder to 3000 W
  and asserting the probe still only gets 300.
- **22:21 — the latch must be able to re-form around a bridge that died.**
  solis1 vanished from the stats bus while remote-off (every wake write
  timing out) *after* the latch released, and entry then demanded every
  sleeper awake-and-measured — so it could never re-form and the punching
  lead sat warm forever. Both Solises hang off **one BMS**: an awake member
  measured refusing *proves* the refusal for the off ones. Entry now needs
  one **witness** (awake, fresh, zero watts, no sun) plus every other
  sleep-capable member simply *off*; a member deaf on the bus is
  entry-neutral — neither witness nor blocker — which also covers the
  post-restart shape (relay came back up while solis1 was still deaf, 43007
  never read, driver defaulting it AWAKE: an unknown-but-unreachable member
  must not hold the plant warm either); a sleeper's ordinary "wake because
  the reserve is engaged" wish is exempted while that same sleeper is
  unreachable (its absence is already excluded from the limits — babysitting
  it is pure loss, and this stops the 8 s write-retry storm against a dead
  bus), and dark applies the mirror-image exemption (an unreachable member
  is never wished to sleep either — `sleep_loop` re-issues an unverifiable
  wish every tick, so wish and last-known register must agree by
  construction); and the probe-designation fallback prefers **reachable**
  members (`fresh_now`) over the parity unit, so the probe goes to the
  bridge whose wake writes actually land. Pinned by
  `an_unreachable_sleeping_sibling_does_not_block_the_latch_refusing_member_needs`
  and `a_never_read_unreachable_member_is_entry_neutral_and_never_written`.
- **23:3x — recovery, and the lever that got it back.** Two remote attempts:
  restarting the YamBMS CAN gateway (the ESPHome `jk-bms-can` board; feeds
  both Solises one stream — harmless, no effect here), then **isolating the
  battery**: opening `switch.jk_bms_1_discharge_switch` + `…_2_…` in HA for
  60 s at −0.4 A bank current. solis1's stats slave answered again within
  65 s of reclosing. Lesson: **these inverters' comms stacks ride the DC
  side, so the BMS discharge switches are a remote power-cycle for a deaf
  Solis** — safe at near-zero current (the FETs switched 20 W of load),
  leaves the charge FETs alone, and 43007 is not power-fail-latched (came
  up 190 = on, which the allocator picks up as fresh-and-awake with no
  write, since the wish default agrees). The bank told the whole story
  throughout: `requested_discharge_current 0.0 A` against
  `requested_charge_current 80.0 A`, SOC 28 %, zero errors — a real
  refusal, chargeable, never latched.

### Night one live (2026-11-30): an empty bank, a 2970 W mistake, and a deaf Solis brought back remotely

The complete arc of dark standby's first evening, end to end, because
every rung of it was learned live.

**The setup.** Dark standby deployed at ~20:57 and earned its keep within
five minutes: entry at 21:02:45, both Solises to 43007=222, the dashboard
badge lit, the grid holding import — an empty bank finally getting no warm
bridges. The reserve state machine kept probing it honestly: rotation
parity, wake windows, releases on measured watts.

**22:16 — the relay hurt the bank it was protecting.** A probe woke the
lead, the sagging pack sag-answered it (≥120 W for 5 s → a correct
release), the latch dropped — and what the release handed the punching
lead was its **learned authority: 2970 W**. A sleeper's estimate is either
frozen at pre-dark or re-climbing its re-probe ladder toward full rating
(the ladder's entire job is re-finding capacity on a silent plant —
precisely the wrong instinct against an empty battery). The owner watched
the pack voltage drop on the dashboard. The mitigation already in the
crate's API held the line while the fix built: `POST
/api/inverter/solis2/target {"watts":0,"seconds":600}` — force-target,
overrides the inner loop, expires in ten minutes, re-forced at 22:17,
22:19, 22:20 (and every four minutes through two rebuilds afterwards).
Lesson: **the probe must command probe scale.** `DARK_PROBE_CAP_W` = 300 W
now caps every sleep-capable primary's discharge for as long as the latch
holds — fill, both limit APIs, and the telemetry's limit figure.

**22:21 — and the recovery from it hurt the bus.** solis1's wake writes
(the other Solis, still remote-off) began failing at the same moment:
"no echo… the write may or may not have landed", retried every five
seconds, each retry a write plus a read-back plus 400 ms-timeout retries
on a **shared multi-drop RS485** (all three inverters' stats on one
ser2net port). One deaf slave plus a persistent retry loop took the lane's
error rate to 67 %, and solis2's telemetry went stale behind it. The
relay's own alert layer did exactly its job: `meter-relay PROBLEM
(grafton-router) — the Stats bus link … is online with a high error rate`
pushed to HA at 22:34, then rate-limited. Meanwhile the entry rule —
*every* sleep-capable member awake-and-measured — could never re-form with
a deaf member frozen AWAKE-by-default after the restart that followed the
fix, so the plant sat warm on one bridge for the first time dark standby
was live. Three code properties, each pinned by a test, fixed this by
23:25 (`6ab471c` → `d8c1c72` → `69df409`, deployed+confirmed each time):
an **unreachable member is entry-neutral** (can neither witness refusal
nor contradict it); **wishes must be verifiable** (sleep_loop re-issues
any wish that disagrees with the register's last-known value — so an
unreachable unit's wish always *agrees* by construction, and the retry
storm is now structurally impossible, not merely gentled); and the
**probe goes where the writes land** (designation prefers bus-reachable
members, and an unreachable sleeper never swallows the probe window).

**22:4x — the bank testified.** The BMS entities settled every question
about the plant's condition: `requested_discharge_current = 0.0 A` against
`requested_charge_current = 80.0 A`, SOC 28 %, 48.82 V, cells 3.01–3.07 V,
zero errors on both BMSes. The refusal was real, protective, and
chargeable — the bank was never latched, and dark standby's entry premise
held all night from the bank's own mouth.

**23:2x — bringing solis1 back without hands.** solis1's RS485 slave had
gone deaf exactly when the 2970 W sag hit (own code, own responsibility —
the wake path had succeeded twice that evening with ~85 s boots, so the
unit being already abnormal was the variable). The remote lever inventory,
in order: Home Assistant's whole switch namespace — **no plug, no relay**
touching the inverter (the `sensor.inverter_status = "Waiting"` lead was a
red herring: it is meter-relay's *own* stale last publish, the driver's
decode of register value 0); a second comms path — no SolisCloud/local
logger exists; the CAN gateway — `button.yambms_board_restart` (the
ESPHome `jk-bms-can` board feeding both Solises one stream) pressed at
23:20:27, harmless, **no effect**; and finally the one the owner pointed
at — **the battery itself**. Both `switch.jk_bms_[12]_discharge_switch`
opened at −0.4 A (20 W — opening a contactor under no load is gentle),
held 60 s for the bus caps to drain, closed, and **solis1 answered the
stats bus within 65 s of reclosing**: 43007=190 (the register is not
power-fail-latched — it came up on, which the allocator picks up as
fresh-and-awake with no write, since wish and register agree), telemetry
fresh at 48.8 V, ladder re-climbing from its 230 W floor, actually
delivering. **The inverters' comms stacks ride the DC side, so the JK-BMS
discharge switches in HA are a remote power-cycle for a deaf Solis.**
Stats bus back to healthy / 0.0 error rate, grid import 1108 → 808 W, all
three inverters reporting fresh, dark standby re-forming around the
re-learners, and the 00:30 charge — the point of the whole night — now
able to reach both Solises at full rate. (The midnight rotation flip is
overtaken by the charge window releasing the latch outright; the 00:20 and
05:35 watch-automations stay armed either way.)

**What it cost, what it proved.** Zero manual intervention, one bank
sag caused by our own probe and capped within the hour, and a plant that
ended the night darker, safer, and more legible than it would have been
without the feature — the 19:5x shape it exists for (three bridges warm,
refusing 1441 W between them) never recurred after 21:02. The force-target
API and the HA alert push turned a bad hour from an outage into a
watchable repair. And the crate's rule held one more time: every incident
this feature ate became a constant with a name and a test
(`DARK_PROBE_CAP_W`, the witness rule, the no-storm invariant) before
the charge window opened.

### The sleeper that could not be woken (2026-12-01 evening) — standby sleep vs. the reserve

The complaint was "the inverters are not sufficiently responding to demand",
and the status API said it in one line: the central PID pinned at
`max_output: 4996` with the grid **707 W in** — 3496 W of learned Solis1
authority plus the Solax's full 1500 W, and not one watt more available. Peak
error that evening: 2.2 kW. Meanwhile solis2, a 3 kW unit answering the bus in
good health, sat remote-off (`asleep: true, desired_sleep: true`) since 05:40
and would have stayed there until the midnight rotation.

The journal told the rest. The reserve state machine (`waking` → `solis_only`
→ `reserve`) flapped repeatedly through the evening — that was
`update_reserve` doing its job correctly: with the sleeper excluded (by
design) from `primary_discharge_limit`, the group looked like a 3.5 kW plant,
so every excursion past 3.5 kW pulled the Solax in, and every lull released
it. What never happened was the recovery the standby-sleep design promised:
`update_standby` lists "reserve activity" as a **wake-now** override for a
sleeping member — the whole point of engaging the last-resort inverter is
that a standing 3 kW primary should be woken to take the load back.

The override could not fire, and the cause was a guard using availability as
a proxy for reachability:

```rust
let engaged = self.engaged
    && !(self.inverters[index].asleep && !self.inverters[index].authority.available());
```

That guard's intent (the 22:21 shape from the day before) was: a sleeper the
relay **cannot reach at all** — wake writes timing out — must not hold the
plant warm, and must not receive an unverifiable write retried forever. But
`InverterAuthority::observe` marks *every* sleeper `unseen` — that is exactly
how a sleeper's watts leave the group limits — so `authority.available()` is
**false for every sleeper by construction**, reachable or not. The guard was
always true, and `engaged || waking` was dead for sleepers: only the charge
window, the daily rotation, the sibling going dark, or a dark-standby probe
could wake one. So the plant spent the evening capped at lead + Solax while
the missing kilowatt slept thirty centimetres away, the reserve's only role
being to flap around the shrunken group limit.

**The fix** (`update_standby`): reachability is what the *bus* says
(`fresh_now`, the same signal the dark-standby entry test uses), never
authority —

```rust
let unreachable_sleeper =
    self.inverters[index].asleep && !self.inverters[index].fresh_now;
let engaged = self.engaged && !unreachable_sleeper;
let waking = self.wake_since.is_some() && !unreachable_sleeper;
```

A sleeper answering the bus now wakes the moment the reserve is needed; the
22:21 write-storm defence survives unchanged for sleepers that are silent on
the bus. Two tests pin both halves:
`unmet_demand_past_the_awake_group_wakes_the_standing_sleeper` (sleep on the
quiet morning → sustained shortfall → reserve **and** sleeper wake → woken
unit carries the overflow) and
`a_sleeper_off_the_bus_stays_asleep_while_the_reserve_is_engaged`.

**The invariant to keep:** a sleeper is never `authority.available()` — it is
`fresh_now`. Anything written against availability will, for a sleeper, mean
silent forever. And the ordering is load-bearing in both directions: sleepers
contribute zero to the group limit (so the reserve starts early and the plant
never believes in cover it lacks), and reserve activity is a wake trigger
(so "early" is bounded by one wake-boot cycle, not by the clock).

Two leftovers spotted in the same logs, unfixed by choice: HA `404`s reading
`sensor.solis1_authority`/`solax_authority` (the 2026-12-01 naming pass —
reads of the relay's own entities after the rename) and `plug_01_energy_power`
(a plug entity that no longer exists) — both harmless WARN spam at ~1/s, worth
a quiet cleanup.

### Only one bridge has sun: the rotation must never sleep the PV unit (2026-12-02)

The efficiency design of 2026-11-30 has a blind spot the owner caught the
morning of 2026-12-02: **the PV array is wired to solis1 alone**, and the
daily lead rotation makes solis1 the *standing* member on every odd epoch
day — the exact unit the standby policy would then put fully off.

Walk the live odd day with the rules as they were deployed on 2026-12-01:

* solis2 leads from 00:00; solis1 carries only overflow, and UK daytime
  demand rarely passes 3.6 kW, so **solis1's target genuinely sits at zero**
  for hours. The allocator cannot see this differently: a target is a
  battery-discharge command, and PV is physical — it flows through whatever
  bridge is awake, invisible to the water-fill.
* after 10 quiet minutes every sleep gate passes: calm (the plant rides its
  battery), `other_up` (solis2 is reporting), and `far` — the next solis1
  lead turn is **24 h away**, so the "not due to be the lead" defence holds
  all day long. It goes remote-off around dawn, right after the Go window
  closes — the same 05:40 shape the logs recorded for the other unit on
  2026-12-01.
* no wake override ever fires. `charging` is the night; `engaged` is the
  plant running dry, which on a Go-window-charged battery means never in
  summer and after dusk in winter; `due_soon` is tomorrow's midnight;
  `!other_up` is false. And the sun itself is invisible: a remote-off
  inverter answers Modbus but its MPPTs are dead, so **its solar register
  reads nothing and it cannot wake itself**. Every second day, 100 % of the
  harvest.

Dark standby had the mirror-image hole. Its sunrise exit reads
`!slot.asleep && slot.solar >= DARK_STANDBY_SUN_W` — a *sleeper* can never
be that witness — and its probe is the rotation-parity unit, which is just
as likely the unit without panels. A dusk latch could sit straight through
the next morning.

Rotation itself is innocent: a PV unit that is awake-but-second still
harvests, and overflow-filling never touches its PV. **Sleep was the
killer.**

**The fix** (`InverterPolicy::pv`, `MR_<ID>_PV`, set on solis1 in the
module): a PV-connected member is never a sleep candidate **while the sun
window is open** — `update_standby` pins its `desired_sleep` to false
(explicitly, so a restart over a surviving remote-off actually *writes the
wake*), and it is never a dark-standby sleep or probe target inside the
window. It keeps rotating the **lead** role normally — that was never the
problem. Kept warm it is not merely a loss: it is the awake witness whose
refusal the dark *entry* still demands, whose freshness keeps `other_up`
honest, and whose `solar` reading is the sunrise exit dark standby can
actually see. It is also `available()`-true by construction (a warm unit
reports), so nothing else in the estimator machinery needs to know the flag
exists.

### Night is not a harvest: the PV unit sleeps outside the sun window (same day)

The never-sleep rule costs solis1's measured ~121 W AC idle draw through
the whole night, and at night that wattage protects nothing. The owner's
follow-up: *"we know what hours of the day to expect sunlight"* — and the
constraint that shapes the design: *"HA can tell us where the sun is. we
must be careful to have sensible defaults (in general) for when HA is not
available though. MR must still be capable of running independantly if
need be."*

**`Allocator::pv_watch`** is the single source of truth for "must the PV
unit be warm right now", and it is a strict fallback ladder — the absence
of a better source falls through, never overrides:

1. **Home Assistant `sun.sun`** while its feed is fresh (the controller
  's `sun_loop` polls every 5 min; `SUN_FEED_MAX_AGE_MS` = 20 min tolerates
   several missed polls). HA publishes the *next* rising and *next* setting
   — both always in the future at read time — so at the decision instant
   `next_setting < next_rising` means the sun is currently up. That
   ordering trick is also why this tier needs no day-pairing arithmetic,
   and therefore cannot be corrupted by any timezone or DST. A failed read
   never clears the feed; it simply ages, and the ladder falls through on
   its own — a Home Assistant outage is structurally invisible to the
   plant.
2. **Computed from `MR_PV_SUN_LAT`/`MR_PV_SUN_LON`** (`sun_events`): the
   classic sunrise equation (~1–2 min at mid-latitudes), UTC instants, no
   clock or timezone anywhere in it. This is the tier that keeps the
   contract honest: MR decides its own sun hours with HA down or absent.
   Both coordinates or neither — half a pair is a startup refusal, not a
   silent fallback. The `sun_events` unit test pins it against printed
   almanac values (±10 min) for this site in December and June, plus the
   polar edges — those legs caught a real sign error (east longitude
   *subtracts* from the transit day-fraction; invisible at London's −0.12°
   and blatant at Svalbard's 15.6°).
3. **Neither source → the window is fail-safe open.** A sleep decision is
   never made on no sun information at all; plants with neither HA nor
   written-down coordinates behave exactly like the pre-window build (PV
   unit never sleeps). That is the sensible default the owner asked for:
   the *new* behaviour (night sleep) always requires a positive answer
   from a real source.

`MR_PV_SUN_MARGIN_MS` (live: 15 min) pads the computed window on both
sides — it is harvest insurance, and it is what guarantees the bridge is
warm and producing *before* first light (the wake is a register write plus
a ~60 s boot; `standby_wake_before_ms` sits on top). The array still makes
hundreds of W below the horizon line, far above the ~121 W the idle bridge
costs, so the margin is free money in both directions.

Inside the window the PV unit is untouchable — standby policy and dark
standby both, and the window wake fires **even while a dark latch holds**.
That last clause is the one physics rule dark standby never had: a latch
that formed at night (when the PV unit *is* a legal sleep candidate, dark
included) used to have no guaranteed way to notice the morning. The woken
PV unit is now reliably the awake member whose `solar` reading opens the
latch. Outside the window it is an ordinary sleep candidate again — idle
reclaimed, and if the night is dark, dark standby beds it like everyone
else.

The two original tests stay, now named as what they are: the failsafe tier
itself (no feed, no location → the rotation never sleeps the PV unit) and
a daylight dark-latch ending on the warm unit's sun. Five more cover the
window design: the almanac pin above;
`the_pv_unit_sleeps_at_night_and_is_warm_before_sunrise` (sleeps at 01:00Z,
woken inside the margin before dawn, never offered sleep all day on its
off-day, re-joins the ordinary rules after dusk+margin);
`the_ha_sun_feed_outranks_the_failsafe_in_both_directions` (a fresh HA
"night" allows the sleep the failsafe would refuse; a fresh HA "day" holds
it warm with no location configured);
`a_stale_sun_feed_falls_through_to_the_computed_window` (HA is boss while
HA is answering; a stale feed is no feed); and
`dark_standby_never_holds_the_pv_unit_through_sunrise` (night dark takes
the PV unit too → the window pull it out of the latch before sunrise → its
own sun reading ends the dark → no relapse behind the measured sun).

`/api/status` gained a top-level `sun` object (`source: "ha"|"computed"`,
the two window instants; `null` = fail-safe-open), and the dashboard shows
it as a Sun-window KPI, so the PV unit's schedule — and which source is
running the plant's night — is visible without reading code.

### A Home Assistant update stopped the Go charge (2026-12-03 02:00) — no answer is not "off"

The owner's rule, restated after this incident: **meter-relay must survive
Home Assistant not being available.** The sun ladder already honoured it —
three tiers (fresh HA feed → computed almanac → fail-safe open) and
`read_sun_times` returns `None` on *any* trouble precisely so "a Home
Assistant outage can never decide when the harvest bridge sleeps". The
charge regime was the one control gate the sun did not cover: `charging`
is `use_octopus_go && is_octopus_go_time_range()`, and `use_octopus_go`
polled HA's `input_boolean.octopus_go` **every second** — with a read that
returned `false` on any failure.

The HA core update at 02:00:51 proved the consequence in the middle of the
Go window. Journal, `meter-relay`:

```
02:00:52  reserve state changed state="solis_only" targets=[-3556.0, -2983.5, ...]   (charging)
02:00:53  reserve state changed state="reserve"    targets=[2484.0, -718.5, 12.0]    (discharging — charge gate gone)
02:01:26  WARN Home Assistant read failed: ... input_boolean.octopus_go             (last refused read)
02:01:34  reserve state changed state="charging"   targets=[3560.0, 321.0, ...]      (HA back, gate restored)
```

~41 s of stopped charge, and the plant even flipped to *discharge* to chase
the house load, because `read_boolean`'s `false` was indistinguishable from
"the user switched Octopus Go off". The same read also returned `false`
while HA was starting back up and restoring its helpers' states — the
transient `unavailable` state is a real answer HA gives, and it is not
`off`. Cold start was the other half of the bug: `use_octopus_go` booted
as `false`, so a relay restart with HA down silently lost the *night's*
charge, not 41 seconds of it.

The fix is the same tri-state pattern `read_sun_times` already uses.
`read_boolean` now returns `Option<bool>`: `Some` only for the exact states
`on`/`off`, `None` for every flavour of no-answer. The loop **stores
confirmed reads and holds across `None`**, logging the hold and the resume
once each rather than per tick. Holding is *provably* correct here, not a
guess: the only writer of that `input_boolean` is Home Assistant, HA
restores an input_boolean's state across its own restarts, and the only way
for the boolean to change at all is through HA — so while no read is being
answered, the last confirmed answer is still the truth. No expiry, no
staleness tier.

For the cold-start half, the last *confirmed* toggle is persisted to
`/var/lib/meter-relay/octopus-go` (`StateDirectory`, overridable with
`MR_STATE_DIR`), written only when the confirmed value changes, via
tmp+rename so a power cut mid-write cannot leave a torn word. The boot
seeds the gate from that file — both ways, because a confirmed **off**
deserves the same survival as a confirmed on, and a relay must not invent a
charge the user switched off. With no file at all (fresh install) the gate
still starts closed and waits for the first confirmed read, exactly as
before. Junk in the file is ignored with a warning, never guessed at.

Three tests pin it: `an_unanswered_boolean_read_is_not_an_off` (failed
request, `unavailable`, `unknown` — none may read as off),
`the_octopus_go_toggle_survives_a_restart_through_its_state_file` (both
values round-trip, no `.tmp` litter), and `a_junk_octopus_go_state_file_is_no_answer`.

Side note from the same outage: `sensor.plug_01_energy_power` (lab solar,
telemetry only) does still read 0 while HA is down — cosmetic, no control
path consumes it. And the publish/notify failures during the outage were
already survivable, which is why the 41 s of charge loss was the only
mechanical harm the update did.

### Proving the command path, and what solis2 will not do (2026-11-28 afternoon)

Two things were true at once and needed separating: the plant **can** command
solis2, and solis2 **will not** charge from the grid in the mode it accepts.
Both were settled by experiment, not by reading the loop.

#### Two endpoints that end the restart cycle

- **`GET/POST /api/modbus`** — raw Modbus on the stats bus the poll loop already
  owns (`ModbusSlaveGroup` serialises everything behind one lock, so an ad-hoc
  request lands between two polls). Reads are always allowed; writes need
  `MR_MODBUS_WRITE_ENABLED = "true"` because a raw FC6 can change a storage
  mode. Before this, every register probe meant stopping the relay, waiting for
  ser2net to release the port and starting it again — which also drops the
  emulated meter lines and costs the plant its setpoint while you look.
- **`POST /api/inverter/<id>/target {"watts": N, "seconds": S}`** pins one
  line's target for up to 600 s, replacing the allocator's (`GET` reports
  whether a pin is live). The allocator is locked out for the window: two
  writers to one set point means neither can be believed, and a pin the plant
  overwrote every tick would prove nothing. This is the instrument for the
  question "are we actually commanding this unit?".

#### The proof

The relay commands each line by biasing the meter it reads
(`nudge = kp * (target - measured)`); the inverter nulls the bias by
dispatching, so a working line converges on `measured == target`. Pinning
solis2's target and sampling its own AC port (33151, the `PowerSource::Ac`
measurement — never the CAN-echoed battery block):

```
11:25:11  solis2 +1196 / tgt 1186    pin 2500 W applied
11:25:17  solis2 +1842                (6 s)
11:25:30  solis2 +2348
11:25:54  solis2 +2482
11:26:07  solis2 +2498 / tgt 2500     ← 2 W of a 2500 W command
```

and in the other direction, from ~1055 W:

```
11:27:06  solis2 +736    / tgt  854   pin 250 W applied
11:27:18  solis2 +369
11:27:31  solis2 +305
11:27:49  solis2 +260    / tgt  250
```

~20 s to converge, both ways, measured at the unit's own AC port. **The command
path is not the problem**, so a unit that ignores a target is refusing the
*measurement* — which is what the rejected-meter class above was.

#### The mode, the reserve, and the "it charges at full rate" trap

solis2 was found sitting at `43110 = 1` (plain Self-Use) while solis1 sits at
`51` (Self-Use + TOU + Reserve + Allow-Grid-Charge). **Writing 51 or 49 back onto
it did not restore anything** — it instantly put the unit at **−3.2 kW** (its AC
limit), ignoring every target, with `33132` (the applied mode) dutifully
reporting what was written. Writing `1` cleared it in the same second, which is
what made it look like a mode problem.

It is not. The unit was obeying a **Reserved SOC of 80 %** (`43024`), with the
pack at 74–75 %: permanently under its own backup floor, so the moment a mode
let it import it charged flat out to get there. That floor only exists while
**Backup Mode is on** (`43111`), and `43111` on solis2 was 1 — a bare Self-Use
unit that still reserves 80 % for an outage.

**The owner's fix was the right one, and it is a menu setting, not a relay
setting: turn Backup Supply OFF on that inverter.** The `Reserved SOC` row lives
*directly under the Backup Mode switch* on the Self-Use page (S6 manual §5, the
commissioning screens), so switching backup off hides the row as well — that is
why it cannot be found afterwards, and why it is not reachable over Modbus
(`43024` refuses every write; `43027`, the Force-charge Power Limitation, does
too). 80 % is also what the manual's own fresh-unit screen shows, and solis2's
whole settings block is otherwise identical to solis1's — this was the factory
value of a unit commissioned the day before, not a decision anyone made.

With backup off, `43110 = 33` (**Self-Use + Allow Grid Charge**, no reserve, no
TOU) is the coherent value, and it behaves:

```
12:24:56  solis2 +353 / tgt +348   after 43110 = 33        ← no storm
12:26:05  solis2 −801              pin −1500 W applied
12:26:36  solis2 −1483 / tgt −1500 ← charges from the grid, 17 W off
12:27:51  solis2 +2043              pin +2500 W applied
12:28:22  solis2 +2469 / tgt +2500 ← and discharges again
```

So solis2 is now a full participant in both directions: it shares discharge,
absorbs PV surplus, and grid-charges when the relay asks — with the plant's
cheap-window charge spread over both units instead of one.

Two things that are *not* the explanation, recorded so nobody re-tests them:
TOU is not involved (49 storms without it, and both units report V1 firmware,
`33289 = 0`), and the meter emulation is not involved (it is accepted the whole
time — `33132` mirrors every write and the AC port tracks the pin).

#### RC force-charge exists, and is capped by a read-only register

`43135` is a **bitfield** (bit 0 force-charge, bit 1 force-discharge) and
`43136` its power in W. Setting bit 0 does work on solis2 in mode 1 — the AC
port goes from +468 W to −37 W immediately — but the resulting charge is limited
to **`43027` = 50 W**, and `43027` is read-only. So it is a switch, not a
charging channel: useful as a test hook and as an emergency "charge a little",
not for the Go window.

#### A timed-out write is not a failed write

Every Solis FC6 on this bus **times out on the echo and applies anyway** — both
storage-mode writes today returned `timeout` and both landed. The raw API
therefore settles an unanswered write with a **read-back** and reports
`echoed` / `value_now` / `confirmed`; an exception is a definitive refusal (no
retry), and a read-back that disagrees with the request is reported as
unconfirmed, never as success. This is also how "43024 cannot be changed" was
established rather than assumed.

#### The relay can wedge silently, and now has a watchdog

At 11:34 the process pinned one core, stopped accepting HTTP (connections
stacked in the listen backlog) and logged **nothing**; systemd still said
`active`. It was restarted by hand. Root cause not yet identified, so two
defences went in:

- **The frame scanner is bounded**: unmatched bytes used to accumulate in
  `ModbusParser` for ever, and that scan is quadratic in the buffer, so a noisy
  line (or a device answering in a shape the parser rejects) climbs from
  milliseconds to a pinned core — silently, because a scanner that finds
  nothing has nothing to report. Leftovers are now capped at one maximum frame.
- **`meter-relay-watchdog.timer`** probes `/api/status` every 30 s from a
  separate unit, so it does not share the process's fate. It checks the HTTP
  answer **and** the control-loop `ts` (a relay that answers but is not
  controlling fails the probe too), restarts after two consecutive bad probes,
  pushes the same HA notify `meter-relay-alert` uses, and leaves restarts of a
  *non-running* unit to systemd.

### Incident 2026-11-27 pm — the bridge behind the ports (inverter-pi)
While closing out the morning's FTDI loss, the plant died a second time, and the
forensics took hours because **every layer below the relay reported healthy**:
`/api/connections` showed all three ser2net lines `online`, the relay's TCP
sessions were rock-steady (`d_conn=0` churn gone), and the grid meter was
answering 13 polls/s. What was actually down was inverter-pi (`.30`), which is
**not in this flake** and runs a Buildroot appliance image: a Raspberry Pi
(armv6, dropbear, host keys that regenerate → the `REMOTE HOST IDENTIFICATION
HAS CHANGED` warnings on router and zen3 are *normal* after its reboots) with a
USB hub carrying **three serial-numberless CH341 adapters**, `ser2net.yaml`
mapping `2000→ttyUSB0, 2001→ttyUSB1, 2002→ttyUSB2`, and **no NTP** (`date` is
1970; never trust its logs for timing).

Sequence: its USB/serial side died underneath a live system ~11:12–11:15 (the
meter legs of both inverters went silent minutes apart — a shared component,
the hub/bus; TCP still accepted, which is why the relay called it `online`), a
Solis power cycle at 11:19 landed into the dead bridge and latched `Meter COM
Fail`, and a pi reboot at ~12:26 restored the adapters but nothing answered,
because **the relay's own connection to ser2net had been `kill -9`'d earlier by
me during debugging** — ser2net forks a child per connection and *orphans keep
the flock on the serial device*, so the re-exec'd ser2net accepted TCP and
never opened `/dev/ttyUSB0`/`1` behind it. The tell: `ls -l /proc/$(cat
/var/run/ser2net.pid)/fd | grep ttyUSB` showed only `ttyUSB2`. Recovery was
`killall ser2net` (busybox: no `pkill`) **with meter-relay stopped**, then
start both: both inverters resumed polling within seconds and the Solis
cleared `Meter COM Fail` → `Generating` on its own — a latched meter fault
clears the moment the emulated meter answers again, no inverter power cycle
needed once the bridge is truly alive.

Lessons kept load-bearing:

- **`state: online` means a TCP socket exists, nothing else.** A bridge that
  accepts connections and forwards zero bytes is indistinguishable (to the
  relay) from a healthy one — the real liveness signal is `rx_frames` on a
  *master-side* line: on the solis/solax lines the relay is a Modbus **slave**,
  so silence there is the inverters' fault state, while on `stats`/`meter` the
  relay is the master and its own unanswered polls (`d_tx>0, d_rx=0`) name the
  dead leg. **Follow-up gap:** `alerts.rs` watches link *state*, so the
  11:15–13:05 window — hours of a frozen plant — produced no push. An
  "established but silent" rule for master-side lines (no `rx_frames` growth
  for N×poll-interval while `tx` is climbing) is the fix.
- **Never `kill -9` ser2net while a client is connected**; stop the client
  (meter-relay) first, or the orphan children hold the device flocks and the
  replacement accepts-but-doesn't-bridge.
- Both inverters sit behind that one pi/hub. If the pi's TCP stack stays up
  while its USB side dies, everything downstream is silent-but-`online` — check
  `ls /proc/$(cat /var/run/ser2net.pid)/fd` for all expected `ttyUSB*`, and
  `dmesg | grep -cE 'disconnect|now attached'` for hub flapping, **before**
  touching inverters or CTs.
- The pi's own enumeration story is the morning's lesson one layer down: three
  identical CH341s, no `/dev/serial/by-id`, port→`ttyUSBn` is boot-order luck.
  It happened to survive this reboot stable (dmesg probe order followed hub
  ports `.3.1/.3.2/.3.3` → `ttyUSB0/1/2`), but a swap would silently serve the
  Solis's meter frames on the Solax's line. If the appliance config is ever
  touched, map by hub port path (`/sys/bus/usb/devices/1-1.3.x`) instead.

