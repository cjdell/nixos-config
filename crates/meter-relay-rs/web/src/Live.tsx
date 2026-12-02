/**
 * The original dashboard, unchanged: the live telemetry readout, the power
 * chart and the control panels.
 *
 * All of its state arrives as props from the shell, which owns the single
 * telemetry subscription (`/api/history` plus the `/api/events` SSE stream) so
 * that the header can show the same connection state on both pages. This file
 * only renders what the shell hands it.
 */
import { createEffect, createSignal, For, onCleanup, onMount, Show } from "solid-js";
import type { Accessor } from "solid-js";
import PowerChart from "./Chart";
import Tip from "./Tip";
import type {
  InverterTelemetry,
  PidSnapshot,
  ReserveStateCode,
  ReserveTelemetry,
  StatusSnapshot,
} from "./types";

export function fmt(value: number, digits = 0): string {
  if (!Number.isFinite(value)) {
    return "—";
  }
  return value.toFixed(digits);
}

/** Formats a reading this device may not report at all. */
export function fmtOpt(value: number | null, digits = 0): string {
  if (value === null || !Number.isFinite(value)) {
    return "—";
  }
  return value.toFixed(digits);
}

/** UTC HH:MM for an epoch-ms instant — the clock the relay's own logs run on. */
export function utcHM(ms: number): string {
  if (!Number.isFinite(ms)) {
    return "—";
  }
  return new Date(ms).toISOString().slice(11, 16);
}

export function Stat(props: { label: string; value: string; unit?: string; tip?: string }) {
  return (
    <div class="stat">
      <div class="stat-label">
        {props.label}
        <Show when={props.tip}>
          <Tip text={props.tip!} />
        </Show>
      </div>
      <div class="stat-value">
        {props.value}
        <Show when={props.unit}>
          <span class="stat-unit"> {props.unit}</span>
        </Show>
      </div>
    </div>
  );
}

export function Metric(props: { label: string; value: string; tip?: string }) {
  return (
    <div class="metric">
      <span class="metric-label">
        {props.label}
        <Show when={props.tip}>
          <Tip text={props.tip!} />
        </Show>
      </span>
      <span class="metric-value">{props.value}</span>
    </div>
  );
}

const RESERVE_LABEL: Record<ReserveStateCode, string> = {
  solis_only: "standing by",
  waking: "needs help",
  reserve: "engaged",
  soc_floor: "at SOC floor",
  charging: "charging",
};

const RESERVE_DETAIL: Record<ReserveStateCode, string> = {
  solis_only:
    "The lead primary inverter is covering the whole demand — below its authority one unit runs, because an operating inverter pays fixed losses whatever it carries. The other group member stands by for overflow, and the lead role swaps hourly to spread the wear. The reserve is not asked for anything.",
  waking:
    "Demand has been beyond the primary group's summed authority (the lead first, the other member on the overflow) for the wake delay. The reserve is about to take the remainder.",
  reserve:
    "The primary group is at the limit it has been observed to deliver, so the reserve is covering the rest of the demand.",
  soc_floor:
    "Every reserve inverter is at or below its state-of-charge floor (MR_<ID>_MIN_SOC) or has stopped reporting, so none of them is discharged. They are refilled in the Octopus Go window.",
  charging:
    "Octopus Go window: every bank is charged from cheap grid energy, capped by the authority each has been observed to accept.",
};

function PidPanel(props: {
  title: string;
  subtitle?: string;
  pid: PidSnapshot;
  isCentral?: boolean;
}) {
  const metrics = () => props.pid.metrics;

  const integralTip = () =>
    props.pid.ki === 0
      ? "Unused here: this PID is P-only (Ki = 0), so it holds no integral state at all."
      : `∫error·dt in W·s. It trims out persistent bias; its share of the output right now is Ki × I = ${fmt(
          props.pid.ki * props.pid.integral,
        )} W. It freezes while the output is at its limit, and its term may use at most the whole live authority.`;

  const authorityTip = () =>
    props.isCentral
      ? `The authority the central loop has right now (W). It is not a fixed clamp: the relay learns what each inverter actually delivers or accepts, and counts a reserve inverter's share only where that inverter is genuinely usable. Deadband ±${fmt(
          props.pid.deadband,
        )} W.`
      : `Output clamp on the nudge written into this inverter's view of the meter; the integral may use at most the whole range. Deadband ±${fmt(
          props.pid.deadband,
        )} W.`;

  return (
    <div class="panel">
      <div class="panel-head">
        <h2>{props.title}</h2>
        <span class="panel-head-right">
          <Show when={props.pid.saturated}>
            <span class="limit-badge">at limit</span>
          </Show>
          <Show when={props.subtitle}>
            <span class="panel-sub">{props.subtitle}</span>
          </Show>
        </span>
      </div>

      <div class="stat-grid">
        <Stat
          label={props.isCentral ? "Target" : "Assigned"}
          value={fmt(props.pid.set_point)}
          unit="W"
          tip={
            props.isCentral
              ? "The grid power the relay is aiming for (MR_METER_TARGET_POWER), in the meter's own sign convention: positive means import, so the 50 W default holds a small export."
              : "Power the allocator assigned to this inverter: the inverters are filled in priority order, each up to its learned authority."
          }
        />
        <Stat
          label="Error"
          value={fmt(props.pid.error)}
          unit="W"
          tip={
            props.isCentral
              ? "Target minus grid power, with sign. Positive while importing more than the target; the loop ignores the part inside the deadband."
              : "Assigned power minus this inverter's measured battery power."
          }
        />
        <Stat
          label={props.isCentral ? "Demand" : "Nudge"}
          value={fmt(props.pid.output)}
          unit="W"
          tip={
            props.isCentral
              ? "Total inverter power the relay is requesting, filled in priority order as far as the learned acceptance allows."
              : "The value written into the fake grid meter the inverter reads; the inverter balances its own output against it."
          }
        />
        <Stat label="Integral" value={fmt(props.pid.integral, 2)} unit="W·s" tip={integralTip()} />
      </div>

      <div class="metrics">
        <Metric
          label="Avg error"
          value={fmt(metrics().mean_absolute_error, 1)}
          tip="Mean absolute grid error over the current window (W), reset hourly."
        />
        <Metric
          label="RMS error"
          value={fmt(metrics().root_mean_square_error, 1)}
          tip="Root-mean-square error over the current window (W)."
        />
        <Metric
          label="Peak error"
          value={fmt(metrics().peak_error, 1)}
          tip="Largest absolute error seen in the window (W). This replaced an 'overshoot' figure that divided the largest export excursion by a 50 W setpoint and never decayed."
        />
        <Metric
          label="In band"
          value={`${fmt(metrics().in_band_percent, 0)}%`}
          tip="Share of samples within ±25 W of the target. A better summary of regulation quality than a peak that never decays."
        />
        <Metric
          label="Oscillations"
          value={String(metrics().oscillation_count)}
          tip="Target crossings outside the ±25 W band that stayed on the new side for at least 2 s, over the current window — meter noise no longer counts."
        />
        <Metric
          label="Slow error"
          value={fmt(metrics().slow_error, 1)}
          tip="10 s mean of the error (W) — the bias the integral is still trimming."
        />
        <Metric
          label="Roughness"
          value={fmt(metrics().output_roughness, 2)}
          tip="RMS change of the output between ticks (W). 41% of the old output variance was derivative noise on the meter's 80 ms refresh; with derivative-on-measurement off by default this is now the vendor loop's own noise."
        />
        <Metric
          label="Actuator energy"
          value={fmt(metrics().actuator_energy_kwh, 2)}
          tip="∫|output|dt over the window (kWh): the work actually commanded. The old 'total control effort' was a bare sum over 100 Hz samples, so it grew without bound."
        />
      </div>

      <div class="gains">
        Kp {props.pid.kp} · Ki {props.pid.ki} · Kd {props.pid.kd} · authority ±
        {fmt(props.pid.max_output)} W
        <Tip text={authorityTip()} />
      </div>
    </div>
  );
}

/// Power below which an inverter is neither meaningfully charging nor
/// discharging. One constant for every inverter, because the relay normalises
/// them all to the same convention.
const IDLE_BAND_W = 50;

function InverterPanel(props: { inv: InverterTelemetry }) {
  // Direction is always read from the *measurement the loop uses*, never from
  // the request. The relay's sign convention is positive = discharging for
  // every inverter, whichever register that measurement comes from, so a
  // positive reading is discharging whatever the allocator happened to ask
  // for. Labelling the request instead is how this panel used to show
  // "+153 W absorbing", which is nonsense.
  const measured = () => props.inv.control_power;
  const flow = () => {
    const p = measured();
    if (p > IDLE_BAND_W) {
      return "discharging";
    }
    if (p < -IDLE_BAND_W) {
      return "charging";
    }
    return "idle";
  };

  // The request, kept visibly separate from the reading. A full bank asked to
  // absorb simply does not follow, and that gap is the useful thing to show.
  const askedToAbsorb = () => props.inv.target < -IDLE_BAND_W;
  const refusing = () => askedToAbsorb() && measured() > -IDLE_BAND_W;

  return (
    <div class="panel">
      <div class="panel-head">
        <h2>{props.inv.name}</h2>
        <span class="panel-head-right">
          <span class="panel-sub">
            {props.inv.asleep
              ? "sleeping"
              : props.inv.lead
                ? "lead"
                : props.inv.primary
                  ? "primary"
                  : "reserve"}
          </span>
          <span
            class={`badge ${
              props.inv.asleep
                ? "warn"
                : props.inv.present
                  ? props.inv.stale
                    ? "off"
                    : "ok"
                  : "off"
            }`}
          >
            {props.inv.asleep
              ? props.inv.desired_sleep
                ? "asleep"
                : "waking"
              : props.inv.desired_sleep
                ? "sleeping…"
                : props.inv.present
                  ? props.inv.stale
                    ? "stale"
                    : "online"
                  : "no data"}
          </span>
        </span>
      </div>

      <div class="battery-line">
        <span class="battery-power">{fmt(measured())}</span>
        <span class="battery-unit">W</span>
        <span class={`battery-state ${flow()}`}>{flow()}</span>
        <span class="battery-source">
          {props.inv.power_source === "ac" ? "AC port" : "battery register"}
          <Tip
            down
            text={
              props.inv.power_source === "ac"
                ? "This unit is measured at its AC port because its battery block is the BMS's CAN figure for the whole shared bank, not a measurement of this inverter. No PV and no load on its output, so every AC watt is a battery watt (less conversion loss). This is also the number its control loop steers."
                : "This unit's own battery register — a real shunt measurement of itself — and the number its control loop steers."
            }
          />
        </span>
        <span class="battery-target">
          assigned {fmt(props.inv.target)} W
          <Tip
            down
            text="Power the allocator has assigned to this inverter, slew-limited towards the target rather than stepped. In priority order, each inverter takes what the ones before it could not. Negative = asked to charge, positive = asked to discharge."
          />
        </span>
      </div>

      <Show when={refusing()}>
        <div class="battery-note">
          assigned {fmt(-props.inv.target)} W of absorption it is not taking — a
          full bank tapers to nothing and the surplus moves down the list.
          <Tip
            down
            text="The measured battery power and the assignment disagree. This is normal at high state of charge: the pack's acceptance collapses and the allocator's learned charge authority follows it down, so the remaining surplus is offered to the next inverter in the priority list."
          />
        </div>
      </Show>

      <div class="stat-grid">
        <Stat
          label="Meter override"
          value={fmt(props.inv.last_nudge)}
          unit="W"
          tip="Last nudge sent: the grid power this inverter was told to balance against (its view of the meter is rewritten by the relay)."
        />
        <Stat
          label="Discharge authority"
          value={fmt(props.inv.discharge_limit)}
          unit="W"
          tip="What this inverter has been observed to deliver when asked. It starts at the configured rating and is revised down when the battery cannot follow, then relaxes back up."
        />
        <Stat
          label="Charge authority"
          value={fmt(props.inv.charge_limit)}
          unit="W"
          tip="What this inverter has been observed to accept when charging. At high state of charge this collapses — and the surplus then spills down the priority list to the next inverter."
        />
        <Stat
          label="Meter requests"
          value={fmt(props.inv.request_interval_ms)}
          unit="ms"
          tip="Mean interval between this inverter's Modbus meter requests — how often a new command can reach it."
        />
        <Show when={props.inv.solar_power !== null}>
          <Stat
            label="Solar"
            value={fmtOpt(props.inv.solar_power)}
            unit="W"
            tip="PV array power at the inverter."
          />
        </Show>
        <Show when={props.inv.battery_voltage !== null}>
          <Stat
            label="Battery V"
            value={fmtOpt(props.inv.battery_voltage, 1)}
            unit="V"
            tip="Battery pack voltage."
          />
        </Show>
        <Show when={props.inv.ac_voltage !== null}>
          <Stat
            label="AC V"
            value={fmtOpt(props.inv.ac_voltage, 1)}
            unit="V"
            tip="AC phase voltage at the inverter output."
          />
        </Show>
        <Show when={props.inv.load_power !== null}>
          <Stat
            label="Load"
            value={fmtOpt(props.inv.load_power)}
            unit="W"
            tip="AC power the inverter is delivering to the house."
          />
        </Show>
        <Show when={props.inv.percentage !== null}>
          <Stat
            label="SOC"
            value={fmtOpt(props.inv.percentage)}
            unit="%"
            tip="Battery state of charge. Below MR_<ID>_MIN_SOC this inverter is not discharged; it is refilled in the Go window or from surplus."
          />
        </Show>
        <Show when={props.inv.status !== null}>
          <Stat
            label="Status"
            value={props.inv.status || "—"}
            tip="Inverter status string from its registers."
          />
        </Show>
      </div>
    </div>
  );
}

function ReservePanel(props: { reserve: ReserveTelemetry; inverters: InverterTelemetry[] }) {
  // The primary group may hold more than one inverter, and the member that
  // LEADS rotates hourly: ask the telemetry, fall back to group, to position.
  const lead = () =>
    props.inverters.find((inv) => inv.lead) ??
    props.inverters.find((inv) => inv.primary) ??
    props.inverters[0];
  const reserves = () => props.inverters.filter((inv) => !inv.primary);

  // What the reserve is *doing*, summed from the measurements rather than from
  // what it was asked for — the two disagree exactly when a bank refuses, and a
  // "what is happening now" panel must report the former. Each inverter's own
  // panel carries its assignment.
  // Same rule as the panels: the figure the loops steer by, not whatever the
  // battery register happens to echo.
  const measuredShare = () =>
    reserves().reduce((total, inv) => total + Math.max(0, inv.control_power), 0);
  const measuredAbsorbed = () =>
    reserves().reduce((total, inv) => total + Math.max(0, -inv.control_power), 0);

  return (
    <div class="panel reserve-panel">
      <div class="panel-head">
        <h2>Reserve</h2>
        <span class="panel-head-right">
          <span class={`reserve-badge ${props.reserve.state}`}>
            {RESERVE_LABEL[props.reserve.state]}
          </span>
          {props.reserve.dark_standby && (
            <span
              class="badge warn"
              title="The bank refused every command, so the plant put its own bridges to sleep — even the lead — and wakes one on a timer to probe. Idle on purpose."
            >
              dark standby
            </span>
          )}
          <span class="panel-sub">
            <Tip down text={RESERVE_DETAIL[props.reserve.state]} />
          </span>
        </span>
      </div>

      <div class="stat-grid">
        <Stat
          label="Reserve output"
          value={fmt(measuredShare())}
          unit="W"
          tip="Power the reserve inverters are delivering right now, measured (positive = discharging). Zero whenever the primary alone can meet the demand."
        />
        <Stat
          label="Surplus absorbed"
          value={fmt(measuredAbsorbed())}
          unit="W"
          tip="PV surplus the reserve is absorbing right now, measured (negative battery power). This is what keeps the reserve charged for a load spike; a reserve at its ceiling drops to zero and the surplus exports."
        />
        <Stat
          label="Grid still short"
          value={fmt(props.reserve.unmet)}
          unit="W"
          tip="Demand the engaged inverters could not cover, so it came from the grid. Non-zero only when every inverter is at its limit."
        />
        <Stat
          label="Reserve SOC"
          value={fmt(props.reserve.soc)}
          unit="%"
          tip="State of charge of the first reserve inverter. Below MR_<ID>_MIN_SOC it is not discharged; it is refilled in the Go window."
        />
        <Stat
          label="Total authority"
          value={fmt(props.reserve.total_discharge_limit)}
          unit="W"
          tip="What the central loop is allowed to ask for right now: the primary group's learned authority, plus each reserve's only while that reserve is genuinely usable."
        />
        <Stat
          label="Lead now"
          value={fmt(lead()?.discharge_limit ?? 0)}
          unit="W"
          tip={
            (lead()?.name ?? "The lead") +
            ": the current lead's learned discharge authority — the level the demand must exceed before the group's other member starts carrying the overflow. The lead role swaps hourly to spread the wear."
          }
        />
        <Stat
          label="Charge authority"
          value={fmt(props.reserve.total_charge_limit)}
          unit="W"
          tip="How much charging the loop may ask for: every inverter that absorbs surplus, up to the authority each has been observed to accept. Set MR_<ID>_ABSORB_SURPLUS=false to make an inverter discharge-only and take it out of this figure."
        />
      </div>
    </div>
  );
}

/**
 * The Live page body. Everything it shows comes from the shell's `snapshot`
 * and `history` props; the only local state is `lastUpdate`, the wall clock of
 * the last snapshot received, which is local to this page by definition.
 */
export default function LivePage(props: {
  snapshot: Accessor<StatusSnapshot | null>;
  history: Accessor<StatusSnapshot[]>;
}) {
  const [lastUpdate, setLastUpdate] = createSignal(Date.now());
  const [now, setNow] = createSignal(Date.now());

  // The shell pushes into `snapshot`; noticing the push here keeps "last
  // update" honest without duplicating the stream.
  createEffect(() => {
    if (props.snapshot()) {
      setLastUpdate(Date.now());
    }
  });

  // The page can now sit hidden behind the Diagnostics tab, so its local clock
  // has to advance on its own for the age to be right on the way back.
  onMount(() => {
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    onCleanup(() => window.clearInterval(timer));
  });

  const inverters = () => props.snapshot()?.inverters ?? [];

  const gridTone = () => {
    const power = props.snapshot()?.central.grid_power ?? 0;
    return power > 0 ? "import" : "export";
  };

  return (
    <>
      <Show when={props.snapshot()} fallback={<div class="loading">Waiting for telemetry…</div>}>
        {(current) => (
          <>
            <section class="kpis">
              <div class={`kpi ${gridTone()}`}>
                <div class="kpi-label">
                  Grid power
                  <Tip down text="Power at the grid meter. Positive = importing from the grid, negative = exporting. The relay drives the inverters to hold this at the target." />
                </div>
                <div class="kpi-value">{fmt(current().central.grid_power)} W</div>
                <div class="kpi-sub">
                  {current().central.grid_power > 0 ? "importing" : "exporting"} · target{" "}
                  {fmt(current().central.meter_target)} W
                </div>
              </div>
              <div class="kpi">
                <div class="kpi-label">
                  Grid voltage
                  <Tip down text="RMS phase voltage at the meter." />
                </div>
                <div class="kpi-value">{fmt(current().central.grid_voltage, 1)} V</div>
                <div class="kpi-sub">at the meter</div>
              </div>
              <div class="kpi">
                <div class="kpi-label">
                  Lab solar
                  <Tip down text="Solar into the lab, read from the Tasmota plug (plug_01_energy_power)." />
                </div>
                <div class="kpi-value">{fmt(current().lab_solar_power)} W</div>
                <div class="kpi-sub">Tasmota plug 01</div>
              </div>
              <div class="kpi">
                <div class="kpi-label">
                  Sun window
                  <Tip
                    down
                    text="Hours the PV array could be producing — the one bridge with panels is never remote-off inside them (and is woken before first light even under dark standby). Source: Home Assistant's sun.sun while fresh, else computed from the site's coordinates; with neither, the window is fail-safe open and the PV unit never sleeps."
                  />
                </div>
                <Show
                  when={current().sun}
                  fallback={
                    <>
                      <div class="kpi-value">always open</div>
                      <div class="kpi-sub">no sun source — PV stays warm</div>
                    </>
                  }
                >
                  {(sun) => (
                    <>
                      <div class="kpi-value">
                        ↑ {utcHM(sun().next_rising_ms)} ↓ {utcHM(sun().next_setting_ms)}
                      </div>
                      <div class="kpi-sub">
                        {sun().source === "ha" ? "Home Assistant" : "computed"} · UTC
                      </div>
                    </>
                  )}
                </Show>
              </div>
              <div class="kpi">
                <div class="kpi-label">Last update</div>
                <div class="kpi-value">
                  {lastUpdate() ? `${Math.max(0, Math.round((now() - lastUpdate()) / 1000))} s` : "—"}
                </div>
                <div class="kpi-sub">ago</div>
              </div>
            </section>

            <section class="panels two">
              <ReservePanel reserve={current().reserve} inverters={inverters()} />
            </section>

            <section class="panel chart-panel">
              <div class="panel-head">
                <h2>Power history</h2>
                <span class="panel-sub">last {props.history().length} samples</span>
              </div>
              <PowerChart history={props.history()} />
            </section>

            <section class="panels">
              <PidPanel
                title="Central control loop"
                subtitle="keeps grid power at the target"
                pid={current().central.pid}
                isCentral
              />
              <For each={inverters()}>
                {(inv) => (
                  <PidPanel
                    title={`${inv.name} PID`}
                    subtitle={`drives ${inv.name} toward its assignment`}
                    pid={inv.pid}
                  />
                )}
              </For>
            </section>

            <section class="panels">
              <For each={inverters()}>{(inv) => <InverterPanel inv={inv} />}</For>
            </section>
          </>
        )}
      </Show>
    </>
  );
}
