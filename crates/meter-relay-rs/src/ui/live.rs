//! The Live page body. Everything it shows comes from the shell's `snapshot`
//! and `history` signals; the only local state is `last_update`, the wall
//! clock of the last snapshot received, and the 1 s age clock — both local to
//! this page by definition.

use dioxus::prelude::*;

use crate::pid::PidSnapshot;
use crate::telemetry::{InverterTelemetry, ReserveTelemetry, StatusSnapshot};

use super::chart::PowerChart;
use super::fmt::{fmt, fmt_opt, reserve_badge_class, reserve_detail, reserve_label, utc_hm};
use super::tip::Tip;

/// Power below which an inverter is neither meaningfully charging nor
/// discharging. One constant for every inverter, because the relay normalises
/// them all to the same convention.
const IDLE_BAND_W: f64 = 50.0;

/// Seconds since the last snapshot, advancing on its own clock: the page can
/// sit hidden behind the Diagnostics tab, so the age has to be right again on
/// the way back.
fn age_seconds(last_update: u64, now: u64) -> String {
    if last_update == 0 {
        return "—".into();
    }
    format!("{} s", now.saturating_sub(last_update) / 1000)
}

/// The client wall clock (epoch ms), refreshed every second.
fn use_clock() -> Signal<u64> {
    let now = use_signal(js_now_ms);
    // The hook MUST be called on both passes: #[cfg]-gating use_effect makes
    // the server and client hook lists diverge, which desyncs the hydration
    // node mapping and strands <!--placeholderN--> comments the client waits
    // on forever (live 2026-12-12: mounted-looking SSR text, no EventSource,
    // zero console errors). Only the BODY is wasm-gated.
    use_effect(move || {
        #[cfg(target_arch = "wasm32")]
        {
            // LivePage never unmounts (the shell keeps it mounted, hidden), so
            // the interval lives for the page's life — matching the Solid
            // original's root-scoped onCleanup. dioxus 0.7 use_effect has no
            // destructor return; binding to a name keeps the timer alive.
            let _timer = gloo_timers::callback::Interval::new(1000, {
                let mut now = now;
                move || now.set(js_now_ms())
            });
        }
    });
    now
}

#[cfg(target_arch = "wasm32")]
fn js_now_ms() -> u64 {
    js_sys::Date::now() as u64
}

/// SSR fallback: the relay's own epoch clock in UTC. The client re-renders in
/// the visitor's local timezone the moment it mounts.
#[cfg(not(target_arch = "wasm32"))]
fn js_now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

#[component]
fn Stat(
    label: &'static str,
    value: String,
    unit: Option<&'static str>,
    tip: Option<String>,
) -> Element {
    let unit_text = unit.unwrap_or("");
    rsx! {
        div { class: "stat bg-transparent p-3",
            div { class: "stat-title text-xs",
                {label}
                if let Some(tip) = tip {
                    Tip { text: tip }
                }
            }
            div { class: "stat-value text-2xl",
                {value}
                if !unit_text.is_empty() {
                    span { class: "stat-unit text-sm ml-1", {unit_text} }
                }
            }
        }
    }
}

#[component]
fn Metric(label: &'static str, value: String, tip: Option<String>) -> Element {
    rsx! {
        div { class: "flex items-baseline justify-between gap-2 py-1 text-sm",
            span { class: "text-base-content/70",
                {label}
                if let Some(tip) = tip {
                    Tip { text: tip }
                }
            }
            span { class: "font-mono tabular-nums", {value} }
        }
    }
}

#[component]
fn PidPanel(
    title: String,
    pid: PidSnapshot,
    subtitle: Option<&'static str>,
    is_central: Option<bool>,
) -> Element {
    let is_central = is_central.unwrap_or(false);
    let metrics = pid.metrics.clone();
    let integral_tip = if pid.ki == 0.0 {
        "Unused here: this PID is P-only (Ki = 0), so it holds no integral state at all."
            .to_string()
    } else {
        format!(
            "∫error·dt in W·s. It trims out persistent bias; its share of the output right now is Ki × I = {} W. It freezes while the output is at its limit, and its term may use at most the whole live authority.",
            fmt(pid.ki * pid.integral, 0)
        )
    };
    let authority_tip: &str = if is_central {
        "The authority the central loop has right now (W). It is not a fixed clamp: the relay learns what each inverter actually delivers or accepts, and counts a reserve inverter's share only where that inverter is genuinely usable."
    } else {
        "Output clamp on the nudge written into this inverter's view of the meter; the integral may use at most the whole range."
    };
    // Typed locals: rsx prop setters are generic over `Into<T>`, and an
    // inline `if`/`else` of `&str` literals gets inferred to `String` from
    // sibling setters unless the type is pinned here.
    let assign_label: &'static str = if is_central { "Target" } else { "Assigned" };
    let output_label: &'static str = if is_central { "Demand" } else { "Nudge" };

    rsx! {
        div { class: "card bg-base-100 shadow-sm",
            div { class: "card-body p-4",
                div { class: "flex items-center justify-between",
                    h2 { class: "card-title text-base", "{title}" }
                    div { class: "flex items-center gap-2",
                        if pid.saturated {
                            span { class: "badge badge-warning badge-sm", "at limit" }
                        }
                        if let Some(subtitle) = subtitle {
                            span { class: "text-xs text-base-content/60", "{subtitle}" }
                        }
                    }
                }

                div { class: "stats stats-vertical sm:stats-horizontal shadow bg-base-200/50",
                    Stat {
                        label: assign_label,
                        value: fmt(pid.set_point, 0),
                        unit: "W",
                        tip: Some(if is_central {
                            "The grid power the relay is aiming for (MR_METER_TARGET_POWER), in the meter's own sign convention: positive means import, so the 50 W default holds a small export."
                        } else {
                            "Power the allocator assigned to this inverter: the inverters are filled in priority order, each up to its learned authority."
                        }.to_string())
                    }
                    Stat {
                        label: "Error",
                        value: fmt(pid.error, 0),
                        unit: "W",
                        tip: Some(if is_central {
                            "Target minus grid power, with sign. Positive while importing more than the target; the loop ignores the part inside the deadband."
                        } else {
                            "Assigned power minus this inverter's measured battery power."
                        }.to_string())
                    }
                    Stat {
                        label: output_label,
                        value: fmt(pid.output, 0),
                        unit: "W",
                        tip: Some(if is_central {
                            "Total inverter power the relay is requesting, filled in priority order as far as the learned acceptance allows."
                        } else {
                            "The value written into the fake grid meter the inverter reads; the inverter balances its own output against it."
                        }.to_string())
                    }
                    Stat {
                        label: "Integral",
                        value: fmt(pid.integral, 2),
                        unit: "W·s",
                        tip: Some(integral_tip)
                    }
                }

                div { class: "grid grid-cols-2 md:grid-cols-4 gap-x-6 mt-3",
                    Metric {
                        label: "Avg error",
                        value: fmt(metrics.mean_absolute_error, 1),
                        tip: Some(String::from("Mean absolute grid error over the current window (W), reset hourly."))
                    }
                    Metric {
                        label: "RMS error",
                        value: fmt(metrics.root_mean_square_error, 1),
                        tip: Some(String::from("Root-mean-square error over the current window (W)."))
                    }
                    Metric {
                        label: "Peak error",
                        value: fmt(metrics.peak_error, 1),
                        tip: Some(String::from("Largest absolute error seen in the window (W). This replaced an 'overshoot' figure that divided the largest export excursion by a 50 W setpoint and never decayed."))
                    }
                    Metric {
                        label: "In band",
                        value: format!("{}%", fmt(metrics.in_band_percent, 0)),
                        tip: Some(String::from("Share of samples within ±25 W of the target. A better summary of regulation quality than a peak that never decays."))
                    }
                    Metric {
                        label: "Oscillations",
                        value: format!("{}", metrics.oscillation_count),
                        tip: Some(String::from("Target crossings outside the ±25 W band that stayed on the new side for at least 2 s, over the current window — meter noise no longer counts."))
                    }
                    Metric {
                        label: "Slow error",
                        value: fmt(metrics.slow_error, 1),
                        tip: Some(String::from("10 s mean of the error (W) — the bias the integral is still trimming."))
                    }
                    Metric {
                        label: "Roughness",
                        value: fmt(metrics.output_roughness, 2),
                        tip: Some(String::from("RMS change of the output between ticks (W). 41% of the old output variance was derivative noise on the meter's 80 ms refresh; with derivative-on-measurement off by default this is now the vendor loop's own noise."))
                    }
                    Metric {
                        label: "Actuator energy",
                        value: fmt(metrics.actuator_energy_kwh, 2),
                        tip: Some(String::from("∫|output|dt over the window (kWh): the work actually commanded. The old 'total control effort' was a bare sum over 100 Hz samples, so it grew without bound."))
                    }
                }

                div { class: "text-xs text-base-content/60 mt-2",
                    "Kp {pid.kp} · Ki {pid.ki} · Kd {pid.kd} · authority ±{fmt(pid.max_output, 0)} W "
                    Tip { text: authority_tip.to_string() }
                }
            }
        }
    }
}

#[component]
fn InverterPanel(inv: InverterTelemetry) -> Element {
    // Direction is always read from the *measurement the loop uses*, never
    // from the request. The relay's sign convention is positive =
    // discharging for every inverter, whichever register that measurement
    // comes from, so a positive reading is discharging whatever the
    // allocator happened to ask for. Labelling the request instead is how
    // this panel used to show "+153 W absorbing", which is nonsense.
    let measured = inv.control_power;
    let flow = if measured > IDLE_BAND_W {
        "discharging"
    } else if measured < -IDLE_BAND_W {
        "charging"
    } else {
        "idle"
    };

    // The request, kept visibly separate from the reading. A full bank asked
    // to absorb simply does not follow, and that gap is the useful thing to
    // show.
    let asking_to_absorb = inv.target < -IDLE_BAND_W;
    let refusing = asking_to_absorb && measured > -IDLE_BAND_W;

    let role = if inv.asleep {
        "sleeping"
    } else if inv.lead {
        "lead"
    } else if inv.primary {
        "primary"
    } else {
        "reserve"
    };
    let (badge, badge_class) = if inv.asleep {
        (
            if inv.desired_sleep {
                "asleep"
            } else {
                "waking"
            },
            "badge-warning",
        )
    } else if inv.desired_sleep {
        ("sleeping…", "badge-warning")
    } else if !inv.present {
        ("no data", "badge-ghost")
    } else if inv.stale {
        ("stale", "badge-warning")
    } else {
        ("online", "badge-success")
    };

    let power_source_ac = inv.power_source == "ac";

    rsx! {
        div { class: "card bg-base-100 shadow-sm",
            div { class: "card-body p-4",
                div { class: "flex items-center justify-between",
                    h2 { class: "card-title text-base", {inv.name.clone()} }
                    div { class: "flex items-center gap-2",
                        span { class: "text-xs text-base-content/60", {role} }
                        span { class: "badge badge-sm {badge_class}", {badge} }
                    }
                }

                div { class: "flex flex-wrap items-baseline gap-x-3 gap-y-1 my-2",
                    span { class: "text-3xl font-bold tabular-nums", {fmt(measured, 0)} }
                    span { class: "text-sm text-base-content/60", "W" }
                    span { class: format!(
                        "badge badge-sm {}",
                        match flow {
                            "discharging" => "badge-success",
                            "charging" => "badge-info",
                            _ => "badge-ghost",
                        }
                    ), {flow} }
                    span { class: "text-xs text-base-content/60",
                        if power_source_ac { "AC port" } else { "battery register" }
                        Tip {
                            down: true,
                            text: if power_source_ac {
                                "This unit is measured at its AC port because its battery block is the BMS's CAN figure for the whole shared bank, not a measurement of this inverter. No PV and no load on its output, so every AC watt is a battery watt (less conversion loss). This is also the number its control loop steers."
                            } else {
                                "This unit's own battery register — a real shunt measurement of itself — and the number its control loop steers."
                            }
                        }
                    }
                    span { class: "text-xs text-base-content/60",
                        "assigned {fmt(inv.target, 0)} W "
                        Tip {
                            down: true,
                            text: "Power the allocator has assigned to this inverter, slew-limited towards the target rather than stepped. In priority order, each inverter takes what the ones before it could not. Negative = asked to charge, positive = asked to discharge."
                        }
                    }
                }

                if refusing {
                    div { class: "alert alert-warning text-sm py-2",
                        "assigned {fmt(-inv.target, 0)} W of absorption it is not taking — a full bank tapers to nothing and the surplus moves down the list. "
                        Tip {
                            down: true,
                            text: "The measured battery power and the assignment disagree. This is normal at high state of charge: the pack's acceptance collapses and the allocator's learned charge authority follows it down, so the remaining surplus is offered to the next inverter in the priority list."
                        }
                    }
                }

                div { class: "stats stats-vertical sm:stats-horizontal shadow bg-base-200/50",
                    Stat {
                        label: "Meter override",
                        value: fmt(inv.last_nudge, 0),
                        unit: "W",
                        tip: Some(String::from("Last nudge sent: the grid power this inverter was told to balance against (its view of the meter is rewritten by the relay)."))
                    }
                    Stat {
                        label: "Discharge authority",
                        value: fmt(inv.discharge_limit, 0),
                        unit: "W",
                        tip: Some(String::from("What this inverter has been observed to deliver when asked. It starts at the configured rating and is revised down when the battery cannot follow, then relaxes back up."))
                    }
                    Stat {
                        label: "Charge authority",
                        value: fmt(inv.charge_limit, 0),
                        unit: "W",
                        tip: Some(String::from("What this inverter has been observed to accept when charging. At high state of charge this collapses — and the surplus then spills down the priority list to the next inverter."))
                    }
                    Stat {
                        label: "Meter requests",
                        value: fmt(inv.request_interval_ms, 0),
                        unit: "ms",
                        tip: Some(String::from("Mean interval between this inverter's Modbus meter requests — how often a new command can reach it."))
                    }
                    if let Some(solar) = inv.solar_power {
                        Stat {
                            label: "Solar",
                            value: fmt_opt(Some(solar), 0),
                            unit: "W",
                            tip: Some(String::from("PV array power at the inverter."))
                        }
                    }
                    if let Some(v) = inv.battery_voltage {
                        Stat {
                            label: "Battery V",
                            value: fmt_opt(Some(v), 1),
                            unit: "V",
                            tip: Some(String::from("Battery pack voltage."))
                        }
                    }
                    if let Some(v) = inv.ac_voltage {
                        Stat {
                            label: "AC V",
                            value: fmt_opt(Some(v), 1),
                            unit: "V",
                            tip: Some(String::from("AC phase voltage at the inverter output."))
                        }
                    }
                    if let Some(v) = inv.load_power {
                        Stat {
                            label: "Load",
                            value: fmt_opt(Some(v), 0),
                            unit: "W",
                            tip: Some(String::from("AC power the inverter is delivering to the house."))
                        }
                    }
                    if let Some(v) = inv.percentage {
                        Stat {
                            label: "SOC",
                            value: fmt_opt(Some(v), 0),
                            unit: "%",
                            tip: Some(String::from("Battery state of charge. Below MR_<ID>_MIN_SOC this inverter is not discharged; it is refilled in the Go window or from surplus."))
                        }
                    }
                    if let Some(status) = &inv.status {
                        Stat {
                            label: "Status",
                            value: if status.is_empty() { "—".into() } else { status.clone() },
                            tip: Some(String::from("Inverter status string from its registers."))
                        }
                    }
                }
            }
        }
    }
}

#[component]
fn ReservePanel(reserve: ReserveTelemetry, inverters: Vec<InverterTelemetry>) -> Element {
    // The primary group may hold more than one inverter, and the member that
    // LEADS rotates hourly: ask the telemetry, fall back to group, to
    // position.
    let lead = inverters
        .iter()
        .find(|inv| inv.lead)
        .or_else(|| inverters.iter().find(|inv| inv.primary))
        .or_else(|| inverters.first());
    // What the reserve is *doing*, summed from the measurements rather than
    // from what it was asked for — the two disagree exactly when a bank
    // refuses, and a "what is happening now" panel must report the former.
    // Same rule as the panels: the figure the loops steer by, not whatever
    // the battery register happens to echo.
    let measured_share = inverters
        .iter()
        .filter(|inv| !inv.primary)
        .map(|inv| inv.control_power.max(0.0))
        .sum::<f64>();
    let measured_absorbed = inverters
        .iter()
        .filter(|inv| !inv.primary)
        .map(|inv| (-inv.control_power).max(0.0))
        .sum::<f64>();

    rsx! {
        div { class: "card bg-base-100 shadow-sm",
            div { class: "card-body p-4",
                div { class: "flex items-center justify-between flex-wrap gap-2",
                    h2 { class: "card-title text-base", "Reserve" }
                    div { class: "flex items-center gap-2",
                        span { class: "badge badge-sm {reserve_badge_class(reserve.state)}",
                            {reserve_label(reserve.state)}
                        }
                        if reserve.dark_standby {
                            span {
                                class: "badge badge-warning badge-sm",
                                "dark standby"
                            }
                        }
                        Tip { down: true, text: reserve_detail(reserve.state).to_string() }
                    }
                }

                div { class: "stats stats-vertical sm:stats-horizontal shadow bg-base-200/50",
                    Stat {
                        label: "Reserve output",
                        value: fmt(measured_share, 0),
                        unit: "W",
                        tip: Some(String::from("Power the reserve inverters are delivering right now, measured (positive = discharging). Zero whenever the primary alone can meet the demand."))
                    }
                    Stat {
                        label: "Surplus absorbed",
                        value: fmt(measured_absorbed, 0),
                        unit: "W",
                        tip: Some(String::from("PV surplus the reserve is absorbing right now, measured (negative battery power). This is what keeps the reserve charged for a load spike; a reserve at its ceiling drops to zero and the surplus exports."))
                    }
                    Stat {
                        label: "Grid still short",
                        value: fmt(reserve.unmet, 0),
                        unit: "W",
                        tip: Some(String::from("Demand the engaged inverters could not cover, so it came from the grid. Non-zero only when every inverter is at its limit."))
                    }
                    Stat {
                        label: "Reserve SOC",
                        value: fmt(reserve.soc, 0),
                        unit: "%",
                        tip: Some(String::from("State of charge of the first reserve inverter. Below MR_<ID>_MIN_SOC it is not discharged; it is refilled in the Go window."))
                    }
                    Stat {
                        label: "Total authority",
                        value: fmt(reserve.total_discharge_limit, 0),
                        unit: "W",
                        tip: Some(String::from("What the central loop is allowed to ask for right now: the primary group's learned authority, plus each reserve's only while that reserve is genuinely usable."))
                    }
                    Stat {
                        label: "Lead now",
                        value: fmt(lead.map_or(0.0, |l| l.discharge_limit), 0),
                        unit: "W",
                        tip: Some(lead_authority_tip(lead))
                    }
                    Stat {
                        label: "Charge authority",
                        value: fmt(reserve.total_charge_limit, 0),
                        unit: "W",
                        tip: Some(String::from("How much charging the loop may ask for: every inverter that absorbs surplus, up to the authority each has been observed to accept. Set MR_<ID>_ABSORB_SURPLUS=false to make an inverter discharge-only and take it out of this figure."))
                    }
                }
            }
        }
    }
}

fn lead_authority_tip(lead: Option<&InverterTelemetry>) -> String {
    let name = lead.map_or("The lead", |l| l.name.as_str());
    format!(
        "{name}: the current lead's learned discharge authority — the level the demand must exceed before the group's other member starts carrying the overflow. The lead role swaps hourly to spread the wear."
    )
}

#[component]
pub fn LivePage(
    snapshot: Signal<Option<StatusSnapshot>>,
    history: Signal<Vec<StatusSnapshot>>,
) -> Element {
    let now = use_clock();
    // The shell pushes into `snapshot`; noticing the push here keeps "last
    // update" honest without duplicating the stream.
    // The closure is deliberate, not redundant: use_previous_signal calls it
    // inside its own effect, where reading `snapshot()` is what registers the
    // reactive dependency. (dioxus 0.7's Signal is callable via an inherent
    // method, not `FnMut`, so the handle cannot be passed directly.)
    #[allow(clippy::redundant_closure)]
    let last_update = use_previous_signal(move || snapshot());
    let current = snapshot.cloned();

    let grid_power = current.as_ref().map_or(0.0, |c| c.central.grid_power);

    rsx! {
        div { class: "container mx-auto p-4 space-y-4",
            match &current {
                None => rsx! { div { class: "text-center py-12 opacity-60", "Waiting for telemetry…" } },
                Some(current) => rsx! {
                    // Multiple roots: rsx! wraps them in a Fragment itself.
                    section { class: "stats stats-vertical sm:stats-horizontal shadow bg-base-100 w-full",
                            div { class: "stat",
                                div { class: "stat-title text-xs",
                                    "Grid power"
                                    Tip {
                                        down: true,
                                        text: "Power at the grid meter. Positive = importing from the grid, negative = exporting. The relay drives the inverters to hold this at the target."
                                    }
                                }
                                div { class: format!(
                                    "stat-value text-3xl {}",
                                    if grid_power > 0.0 { "text-error" } else { "text-success" }
                                ), {fmt(grid_power, 0)} " W" }
                                div { class: "stat-desc",
                                    {if grid_power > 0.0 { "importing" } else { "exporting" }}
                                    " · target {fmt(current.central.meter_target, 0)} W"
                                }
                            }
                            div { class: "stat",
                                div { class: "stat-title text-xs",
                                    "Grid voltage"
                                    Tip { down: true, text: "RMS phase voltage at the meter." }
                                }
                                div { class: "stat-value text-3xl", {fmt(current.central.grid_voltage, 1)} " V" }
                                div { class: "stat-desc", "at the meter" }
                            }
                            div { class: "stat",
                                div { class: "stat-title text-xs",
                                    "Lab solar"
                                    Tip {
                                        down: true,
                                        text: "Solar into the lab, read from the Tasmota plug (plug_01_energy_power)."
                                    }
                                }
                                div { class: "stat-value text-3xl", {fmt(current.lab_solar_power, 0)} " W" }
                                div { class: "stat-desc", "Tasmota plug 01" }
                            }
                            div { class: "stat",
                                div { class: "stat-title text-xs",
                                    "Sun window"
                                    Tip {
                                        down: true,
                                        text: "Hours the PV array could be producing — the one bridge with panels is never remote-off inside them (and is woken before first light even under dark standby). Source: Home Assistant's sun.sun while fresh, else computed from the site's coordinates; with neither, the window is fail-safe open and the PV unit never sleeps."
                                    }
                                }
                                match &current.sun {
                                    None => rsx! {
                                            div { class: "stat-value text-3xl", "always open" }
                                            div { class: "stat-desc", "no sun source — PV stays warm" }
                                    },
                                    Some(sun) => rsx! {
                                            div { class: "stat-value text-2xl",
                                                "↑ {utc_hm(sun.next_rising_ms)} ↓ {utc_hm(sun.next_setting_ms)}"
                                            }
                                            div { class: "stat-desc",
                                                {if sun.source == "ha" { "Home Assistant" } else { "computed" }} " · UTC"
                                            }
                                    },
                                }
                            }
                            div { class: "stat",
                                div { class: "stat-title text-xs", "Last update" }
                                div { class: "stat-value text-3xl", {age_seconds(last_update(), now())} }
                                div { class: "stat-desc", "ago" }
                            }
                        }

                        ReservePanel { reserve: current.reserve.clone(), inverters: current.inverters.clone() }

                        div { class: "card bg-base-100 shadow-sm",
                            div { class: "card-body p-4",
                                div { class: "flex items-center justify-between",
                                    h2 { class: "card-title text-base", "Power history" }
                                    span { class: "text-xs text-base-content/60",
                                        "last {history.with(|h| h.len())} samples"
                                    }
                                }
                                PowerChart { history }
                            }
                        }

                        div { class: "grid gap-4 lg:grid-cols-2",
                            PidPanel {
                                title: String::from("Central control loop"),
                                subtitle: Some("keeps grid power at the target"),
                                pid: current.central.pid.clone(),
                                is_central: true,
                            }
                            for inv in &current.inverters {
                                PidPanel {
                                    title: format!("{} PID", inv.name),
                                    subtitle: Some("drives it toward its assignment"),
                                    pid: inv.pid.clone(),
                                }
                            }
                        }

                        div { class: "grid gap-4 lg:grid-cols-2",
                            for inv in &current.inverters {
                                InverterPanel { inv: inv.clone() }
                            }
                        }
                },
            }
        }
    }
}

/// Wall clock of the most recent `Some` snapshot — the Solid original's
/// `createEffect` on the prop, expressed as a memo on the signal.
fn use_previous_signal<T: Clone + 'static>(
    mut get: impl FnMut() -> Option<T> + 'static,
) -> Signal<u64> {
    let last = use_signal(|| 0u64);
    use_effect(move || {
        let mut last = last;
        if get().is_some() {
            last.set(js_now_ms());
        }
    });
    last
}
