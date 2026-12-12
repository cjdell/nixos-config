use std::borrow::Cow;
#[cfg(not(target_arch = "wasm32"))]
use std::collections::VecDeque;
#[cfg(not(target_arch = "wasm32"))]
use std::sync::{Arc, RwLock};

use serde::{Deserialize, Serialize};
#[cfg(not(target_arch = "wasm32"))]
use tokio::sync::broadcast;

use crate::allocation::{ReserveState, SunWatch};
use crate::pid::PidSnapshot;

/// One inverter's dashboard row.
///
/// Readings are `Option`s because the plant is general: a make/model reports
/// the registers it has. A Solax, for instance, exposes nothing but battery
/// power and state of charge, and saying so is honest — the alternative is the
/// 0.0 this used to publish, which reads as "measured zero" on the dashboard.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct InverterTelemetry {
    /// Stable key, matching the policy id ("solis").
    pub id: String,
    pub name: String,
    /// True while this inverter is in the primary group — the actuator set on
    /// line for every discharge demand.
    pub primary: bool,
    /// True for the group member that **leads** this period: it carries the
    /// demand up to its own authority while the group's other members stand
    /// by (`lead_rotate_ms` — the duty swaps hourly on this plant).
    pub lead: bool,
    /// True while the device is in its remote-off (sleeping) power state, per
    /// its own power-control register (`MR_<ID>_SLEEP_STANDBY`).
    pub asleep: bool,
    /// The standby policy's pending wish: sleep requested but not yet in
    /// force, or wake requested but the device has not come back yet.
    pub desired_sleep: bool,
    /// True for the unit the PV array is wired to (`MR_<ID>_PV`): kept warm
    /// through the whole sun window — a remote-off bridge discards its own
    /// harvest and cannot see the sunrise either — and the standby draw is
    /// only reclaimed at night, dark or no dark.
    pub pv: bool,
    pub present: bool,
    /// True when the registers behind this inverter have stopped refreshing.
    pub stale: bool,
    /// `Option` because the retired-phantom contract publishes `NaN` for
    /// AC-measured units (`inverters.rs`), and `serde_json` serializes
    /// `f64::NAN` as `null` — an `f64` field here rejected every live SSE
    /// frame (`invalid type: null, expected f64`), leaving the dashboard
    /// `live`-badged but frozen on "Waiting for telemetry" (2026-12-12).
    /// The dashboard never reads it: `control_power` is the headline figure.
    pub battery_power: Option<f64>,
    /// What the control loops actually measure this inverter by — its battery
    /// register, or its AC port when that register is the BMS's CAN figure
    /// rather than a measurement of itself (`PowerSource` in `inverters.rs`).
    /// The dashboard's headline number has to be this one: a panel showing a
    /// figure the loop ignores is how solis2, which did nothing all night,
    /// looked like it was charging at solis1's rate (measured 2026-11-28).
    pub control_power: f64,
    /// Which register `control_power` came from, so a panel can name the other
    /// figure instead of silently dropping it.
    ///
    /// `Cow`, not `&'static str`: the server always fills a `'static`
    /// literal (which coerces in), and `Cow` is the wire type that also
    /// `Deserialize`s on the client.
    pub power_source: Cow<'static, str>,
    pub solar_power: Option<f64>,
    pub battery_voltage: Option<f64>,
    pub solar_voltage: Option<f64>,
    pub ac_voltage: Option<f64>,
    pub load_power: Option<f64>,
    /// The unit's own AC-port power (W): `+` = to grid, `-` = from grid.
    pub inverting_power: Option<f64>,
    pub percentage: Option<f64>,
    pub status: Option<String>,
    pub target: f64,
    pub last_nudge: f64,
    /// Power this inverter has been observed to deliver / accept (W).
    pub discharge_limit: f64,
    pub charge_limit: f64,
    /// True while this inverter is being asked to absorb surplus (charge).
    pub absorbing: bool,
    /// Mean interval between this inverter's meter requests (ms).
    pub request_interval_ms: f64,
    pub pid: PidSnapshot,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CentralTelemetry {
    pub grid_power: f64,
    pub grid_voltage: f64,
    pub meter_target: f64,
    pub pid: PidSnapshot,
}

/// State of the reserve group: whether it is being used, and why.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ReserveTelemetry {
    pub engaged: bool,
    pub state: ReserveState,
    /// Demand the reserve is covering right now (W, discharge).
    pub share: f64,
    /// Surplus the reserve is absorbing right now (W, charge).
    pub absorbed: f64,
    /// Demand the engaged set could not cover (W): what the grid still sees.
    pub unmet: f64,
    /// State of charge of the first reserve inverter (%), for a headline figure.
    pub soc: f64,
    /// Authority the engaged set has, and what the primary alone would have had.
    pub total_discharge_limit: f64,
    pub total_charge_limit: f64,
    /// Battery-refusal dark standby: the whole primary group collapsed and
    /// refused, so even the lead sleeps and the bank is only probed on a
    /// timer (`MR_DARK_STANDBY_PROBE_MS`).
    pub dark_standby: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct StatusSnapshot {
    pub ts: u64,
    pub central: CentralTelemetry,
    /// One entry per inverter, in the plant's priority order.
    pub inverters: Vec<InverterTelemetry>,
    pub reserve: ReserveTelemetry,
    /// The PV sun window as the allocator saw it: which source answered
    /// (`"ha"` | `"computed"`) and with which instants; `null` when neither
    /// did — and then the window is fail-safe-open and the harvest bridge
    /// never sleeps. This is what explains the PV unit's schedule on the
    /// dashboard without guessing, including *why* it differs from a dark
    /// standby story (`reserve.dark_standby`).
    pub sun: Option<SunWatch>,
    pub lab_solar_power: f64,
    pub use_octopus_go: bool,
    pub charging: bool,
    /// The grid meter's own measurement is stale: every meter reading in
    /// this snapshot is 0 and the central loop is holding its targets
    /// (`meter.rs`) rather than tracking a number nobody measured.
    pub meter_stale: bool,
}

impl StatusSnapshot {
    /// The named inverter, or `None` if it is not in the plant.
    pub fn inverter(&self, id: &str) -> Option<&InverterTelemetry> {
        self.inverters.iter().find(|inv| inv.id == id)
    }
}

/// Shared latest telemetry plus a bounded history buffer, with a broadcast
/// channel for Server-Sent Events clients.
#[cfg(not(target_arch = "wasm32"))]
pub struct Telemetry {
    inner: RwLock<StatusSnapshot>,
    history: RwLock<VecDeque<StatusSnapshot>>,
    tx: broadcast::Sender<StatusSnapshot>,
    max_history: usize,
}

#[cfg(not(target_arch = "wasm32"))]
impl Telemetry {
    pub fn new(initial: StatusSnapshot, max_history: usize) -> Arc<Self> {
        let (tx, _) = broadcast::channel(64);
        Arc::new(Self {
            inner: RwLock::new(initial),
            history: RwLock::new(VecDeque::with_capacity(max_history)),
            tx,
            max_history,
        })
    }

    pub fn record(&self, snapshot: StatusSnapshot) {
        {
            let mut inner = self.inner.write().unwrap();
            *inner = snapshot.clone();
        }
        {
            let mut history = self.history.write().unwrap();
            history.push_back(snapshot.clone());
            while history.len() > self.max_history {
                history.pop_front();
            }
        }
        let _ = self.tx.send(snapshot);
    }

    pub fn snapshot(&self) -> StatusSnapshot {
        self.inner.read().unwrap().clone()
    }

    pub fn history(&self) -> Vec<StatusSnapshot> {
        self.history.read().unwrap().iter().cloned().collect()
    }

    pub fn subscribe(&self) -> broadcast::Receiver<StatusSnapshot> {
        self.tx.subscribe()
    }
}
