use std::borrow::Cow;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{bail, Context};
use tokio::time::MissedTickBehavior;

use crate::allocation::{Allocation, InverterState, ReserveState};
use crate::config::{Config, InverterConfig, TariffSettings};
use crate::control::ControlLaw;
use crate::diagnostics::{ConnectionState, ConnectionStats, Diagnostics, Role};
use crate::discovery::Assignment;
use crate::home_assistant::{HomeAssistant, PRICE_UNIT};
use crate::influx::InfluxWriter;
use crate::inverter_controller::InverterController;
use crate::inverters::{self, Inverter, InverterDriver, PowerSource};
use crate::meter::{Meter, METER_REGS};
use crate::pid::PidController;
use crate::registers::{ModbusSlaveProxy, RegisterCache};
use crate::telemetry::{
    CentralTelemetry, InverterTelemetry, ReserveTelemetry, StatusSnapshot, Telemetry,
};
use crate::transport::{spawn_modbus_master, ModbusSlaveGroup};
use crate::util::{is_octopus_go_time_range, now_ms};

const CONTROL_INTERVAL: Duration = Duration::from_millis(10);
const PUBLISH_INTERVAL: Duration = Duration::from_millis(200);
const METER_INFLUX_INTERVAL: Duration = Duration::from_millis(100);
const HOME_ASSISTANT_INTERVAL: Duration = Duration::from_millis(1_000);
const METRICS_RESET_INTERVAL_MS: u64 = 60 * 60 * 1_000;
const SERIAL_TIMEOUT: Duration = Duration::from_millis(400);
/// Publish the slow control state (authority estimates, reserve decision) at
/// 1 Hz: it changes over seconds, and the Influx `relay` measurement is
/// already written at 100 Hz.
const ALLOCATION_PUBLISH_TICKS: u32 = 5;
/// A battery-power register that has not refreshed for this long is treated as
/// stale: it is excluded from authority learning and flagged on the dashboard.
const POWER_STALE_MS: u64 = 5_000;
/// How often the standby-sleep loop reconciles the devices' power-control
/// registers against what the allocator wants. Slow on purpose: the policy
/// it acts on is built from minute-scale timers, the register is polled every
/// 10 s, and every iteration that disagrees costs one FC6 on the stats bus.
const SLEEP_LOOP_INTERVAL: Duration = Duration::from_secs(5);
/// How often the sun pump asks Home Assistant for the PV window's sun times.
/// The window changes once a day and the allocator tolerates this feed going
/// stale for `SUN_FEED_MAX_AGE_MS` (in `allocation.rs`), so five minutes is
/// plenty; sun.sun publishes on minute-level clocks, not faster.
const SUN_POLL_INTERVAL: Duration = Duration::from_secs(300);
/// The state-of-charge register is polled every 10 s.
const SOC_STALE_MS: u64 = 30_000;

/// One inverter's live plumbing: its configuration, its register cache, the
/// driver that knows how to read it, and the loop that nudges it.
struct InverterRuntime {
    cfg: InverterConfig,
    cache: Arc<RegisterCache>,
    driver: Arc<dyn InverterDriver>,
    controller: Arc<InverterController>,
}

impl InverterRuntime {
    fn id(&self) -> &str {
        self.cfg.id()
    }

    fn name(&self) -> &str {
        &self.cfg.policy.name
    }

    fn fresh(&self, regs: (u8, u16), max_age_ms: u64) -> bool {
        self.cache.is_fresh(regs.0, regs.1, max_age_ms)
    }

    /// This tick's measurement for the allocator. The state of charge is NaN
    /// when the driver has no SOC register, or its register has gone stale, so
    /// the allocator keeps its last known value rather than reading 0% as real.
    fn state(&self) -> InverterState {
        let fresh = self.fresh(self.driver.power_regs(), POWER_STALE_MS);
        let soc = match self.driver.soc_regs() {
            Some(regs) if self.fresh(regs, SOC_STALE_MS) => self.cache.read_i16(regs.0, regs.1),
            _ => f64::NAN,
        };

        InverterState::new(self.controller.target(), self.driver.control_power(), fresh)
            .with_soc(soc)
            .with_asleep(self.driver.is_asleep())
            .with_solar(self.driver.readings().solar_power.unwrap_or(f64::NAN))
    }
}

pub struct Controller {
    cfg: Arc<Config>,
    meter: Arc<Meter>,
    /// The plant, in priority order — index 0 is the primary actuator.
    inverters: Vec<InverterRuntime>,
    law: Arc<Mutex<ControlLaw>>,
    telemetry: Arc<Telemetry>,
    influx: InfluxWriter,
    ha: HomeAssistant,
    use_octopus_go: Arc<AtomicBool>,
    lab_solar_power: Arc<Mutex<f64>>,
    last_metrics_reset: Arc<Mutex<u64>>,
    last_reserve_state: Arc<Mutex<ReserveState>>,
    meter_cache: Arc<RegisterCache>,
    /// Live per-connection health, served to the diagnostics page.
    diagnostics: Arc<Diagnostics>,
    /// Whether the central loop is currently held because the grid meter's
    /// measurement went stale — so the transition is logged once, not per
    /// 10 ms tick.
    meter_hold: AtomicBool,
    /// Whether the `octopus_go` feed is currently unanswered and the loop is
    /// holding the last confirmed toggle — so the hold/resume transition is
    /// logged once, not per 1 s tick.
    go_hold_logged: AtomicBool,
    /// The `octopus_go` value currently on disk (None = never written), so a
    /// confirmed re-read of the same value does not rewrite the file once a
    /// second.
    go_persisted: Mutex<Option<bool>>,
}

impl Controller {
    pub fn new(cfg: Arc<Config>) -> anyhow::Result<Arc<Self>> {
        let meter_cache = Arc::new(RegisterCache::new());
        let meter = Meter::new(Arc::clone(&meter_cache));

        // One driver, cache and loop per configured inverter. The allocator and
        // the control law are handed the resulting list and never learn how
        // many there are.
        let mut inverters = Vec::with_capacity(cfg.inverters.len());
        for inverter in &cfg.inverters {
            let cache = Arc::new(RegisterCache::new());
            let driver =
                inverters::build(&inverter.driver, Arc::clone(&cache), inverter.power_source)
                    .with_context(|| {
                        format!("building the driver for inverter {:?}", inverter.id())
                    })?;

            // Asking to be measured by the AC port on a driver that has no
            // AC-port register must not quietly fall back to measuring
            // something else: that is the same wrong-signal failure the source
            // switch exists to avoid, only invisible.
            if inverter.power_source == PowerSource::Ac && !driver.supports_ac_power() {
                bail!(
                    "inverter {:?} (driver {:?}) has no AC-port register, so \
                     MR_{}_POWER_SOURCE=ac cannot be honored",
                    inverter.id(),
                    inverter.driver,
                    inverter.id().to_ascii_uppercase()
                );
            }

            // Same contract for the standby sleep: a driver without a remote
            // on/off register cannot sleep, and silently never honoring the
            // flag is exactly the invisible misconfiguration this gate exists
            // to catch.
            if inverter.policy.sleep_standby && driver.power_ctrl().is_none() {
                bail!(
                    "inverter {:?} (driver {:?}) has no remote on/off register, so \
                     MR_{}_SLEEP_STANDBY cannot be honored",
                    inverter.id(),
                    inverter.driver,
                    inverter.id().to_ascii_uppercase()
                );
            }
            if inverter.policy.sleep_standby && !inverter.policy.primary {
                tracing::warn!(
                    inverter = %inverter.id(),
                    "MR_{}_SLEEP_STANDBY is set on a reserve: the standby policy only sleeps \
                     primary-group members, so this flag has no effect",
                    inverter.id().to_ascii_uppercase()
                );
            }

            // Per-inverter loops, P-only: they drive each inverter's own
            // firmware towards the share the allocator assigns.
            let controller = InverterController::new(
                inverter.policy.name.clone(),
                PidController::new(inverter.kp, inverter.ki, inverter.kd, inverter.nudge_limit),
                Arc::clone(&driver) as Arc<dyn Inverter>,
                Arc::clone(&meter),
                inverter.reverse,
                inverter.meter_dialect,
            );

            inverters.push(InverterRuntime {
                cfg: inverter.clone(),
                cache,
                driver,
                controller,
            });
        }

        let law = Arc::new(Mutex::new(ControlLaw::new(cfg.control.clone(), now_ms())));

        let influx = InfluxWriter::new(cfg.influxdb_url.clone(), cfg.influxdb_token.clone());
        let ha = HomeAssistant::new(
            cfg.home_assistant_api.clone(),
            cfg.home_assistant_bearer_token.clone(),
        );

        // Seed the Go-charge gate from disk before any loop starts: a relay
        // restart while Home Assistant is down must still run tonight's
        // charge with the last confirmed toggle (the loop only ever stores a
        // *confirmed* read, so this file is the last answer HA really gave).
        let go_path = octopus_go_path(&cfg.state_dir);
        let go_seed = load_octopus_go(&go_path);
        match go_seed {
            Some(on) => tracing::info!(
                path = %go_path.display(),
                use_octopus_go = on,
                "recovered the octopus_go toggle from disk: the Go charge does not wait for Home Assistant"
            ),
            None => tracing::info!(
                path = %go_path.display(),
                "no stored octopus_go toggle: the Go charge waits for its first confirmed Home Assistant read"
            ),
        }

        let telemetry = Telemetry::new(initial_snapshot(&law, &cfg, go_seed.unwrap_or(false)), 720);

        Ok(Arc::new(Self {
            cfg,
            meter,
            inverters,
            law,
            telemetry,
            influx,
            ha,
            use_octopus_go: Arc::new(AtomicBool::new(go_seed.unwrap_or(false))),
            lab_solar_power: Arc::new(Mutex::new(0.0)),
            last_metrics_reset: Arc::new(Mutex::new(now_ms())),
            last_reserve_state: Arc::new(Mutex::new(ReserveState::PrimaryOnly)),
            meter_cache,
            diagnostics: Diagnostics::new(),
            meter_hold: AtomicBool::new(false),
            go_hold_logged: AtomicBool::new(false),
            go_persisted: Mutex::new(go_seed),
        }))
    }

    pub async fn run(self: Arc<Self>) -> anyhow::Result<()> {
        let cfg = Arc::clone(&self.cfg);
        let connect_timeout = Duration::from_millis(cfg.discovery.connect_timeout_ms);

        // --- Work out which endpoint actually is which, before trusting any ---
        //
        // The remote adapters re-enumerate, so the configured port numbers are
        // hints at best. Nothing below connects to a named role until this has
        // looked at the wires; see `discovery.rs` for how.
        let layout = if cfg.discovery.mode.enabled() {
            crate::discovery::discover(&cfg, Some(&self.diagnostics)).await
        } else {
            let layout = crate::discovery::configured_layout(&cfg);
            self.diagnostics.set_discovery(layout.report.clone());
            layout
        };

        tracing::info!(
            mode = layout.report.mode,
            attempts = layout.report.attempts,
            duration_ms = layout.report.duration_ms,
            candidates = layout.report.candidates,
            assigned = layout.report.assigned,
            unidentified = layout.report.unidentified,
            "endpoint discovery finished"
        );
        for line in &layout.report.log {
            tracing::info!(target: "meter_relay::discovery", "{line}");
        }

        let missing = layout.unidentified_required();
        if !missing.is_empty() {
            let message = format!(
                "startup discovery could not identify {}: refusing to drive a line whose \
                 polarity would be a guess (an inverter answered with another inverter's \
                 reverse setting is driven backwards). Set MR_DISCOVERY_STRICT=false to \
                 start anyway.",
                missing.join(", ")
            );
            if cfg.discovery.strict {
                anyhow::bail!("{message}");
            }
            tracing::error!("{message}");
        }

        // --- Grid meter over its serial port ---
        let meter_assignment = layout.grid_meter().cloned();
        let meter_stats = self.connection("meter", Role::GridMeter, 0, meter_assignment.as_ref());
        let meter_endpoint = meter_stats.endpoint().cloned().ok_or_else(|| {
            anyhow::anyhow!(
                "no grid meter endpoint is available ({cfg}); startup discovery probed the local \
                 serial ports and none answered a meter voltage read, and the configured device \
                 was not free to fall back to",
                cfg = cfg.serial_device
            )
        })?;
        let meter_group = ModbusSlaveGroup::new(
            meter_endpoint.clone(),
            "Meter",
            SERIAL_TIMEOUT,
            Arc::clone(&meter_stats),
            connect_timeout,
            // The meter's identity is its answers, not its path: if the
            // adapter that discovery chose leaves the USB bus, the node is
            // gone and this process cannot re-place the meter — exiting (with
            // the patience from MR_METER_GONE_AFTER_MS) hands that to the
            // supervised restart's full discovery. Serving the plant from a
            // frozen reading is what the nine hours of 2026-11-27 proved
            // wrong.
            (cfg.meter_gone_after_ms > 0).then(|| Duration::from_millis(cfg.meter_gone_after_ms)),
        );
        ModbusSlaveProxy::new(
            Arc::clone(&meter_group),
            1,
            Arc::clone(&self.meter_cache),
            METER_REGS,
        )
        .init();
        tracing::info!(endpoint = %meter_endpoint, "grid meter connection started");

        // --- Inverter register stats socket, shared by every inverter ---
        let stats_assignment = layout.stats().cloned();
        let stats_connection =
            self.connection("stats", Role::StatsBus, 1, stats_assignment.as_ref());
        let stats_endpoint = stats_connection.endpoint().cloned().ok_or_else(|| {
            anyhow::anyhow!(
                "no stats endpoint is available ({}:{}); discovery found no stats bus and the \
                 configured socket is not free",
                cfg.inverter_host,
                cfg.stats_port
            )
        })?;
        let stats_group = ModbusSlaveGroup::new(
            stats_endpoint.clone(),
            "Stats",
            SERIAL_TIMEOUT,
            Arc::clone(&stats_connection),
            connect_timeout,
            None,
        );
        for inverter in &self.inverters {
            ModbusSlaveProxy::new(
                Arc::clone(&stats_group),
                inverter.cfg.slave,
                Arc::clone(&inverter.cache),
                inverter.driver.telemetry_regs(),
            )
            .init();
        }
        tracing::info!(
            endpoint = %stats_endpoint,
            inverters = self.inverters.len(),
            "stats bus connection started"
        );

        // --- Inverter meter lines: the inverters act as Modbus masters ---
        for (index, inverter) in self.inverters.iter().enumerate() {
            let assignment = layout.meter_line(inverter.id()).cloned();
            let identified = assignment
                .as_ref()
                .map(|assignment| assignment.identified)
                .unwrap_or(false);
            let connection = self.connection(
                inverter.id(),
                Role::MeterEmulator,
                2 + index as u32,
                assignment.as_ref(),
            );

            let Some(endpoint) = connection.endpoint().cloned() else {
                tracing::error!(
                    inverter = inverter.id(),
                    "no endpoint available for this inverter's meter line: it will not be \
                     served, and the inverter will report a metering fault"
                );
                continue;
            };

            if !identified {
                // Strict mode never reaches here (it has already refused to
                // start). With discovery explicitly relaxed, the configured
                // port is served as it was before discovery existed — but the
                // diagnostics page keeps saying it is unverified.
                tracing::warn!(
                    inverter = inverter.id(),
                    endpoint = %endpoint,
                    "serving an unverified meter line because MR_DISCOVERY_STRICT is off"
                );
                connection.set_state(ConnectionState::Unidentified);
            }

            spawn_modbus_master(
                endpoint.clone(),
                inverter.name(),
                inverter.controller.handler(),
                Arc::clone(&connection),
                connect_timeout,
            );
            tracing::info!(
                inverter = inverter.id(),
                endpoint = %endpoint,
                identified,
                meter_dialect = inverter.cfg.meter_dialect.name,
                "inverter meter line connection started"
            );
        }

        {
            let this = Arc::clone(&self);
            tokio::spawn(async move { this.control_loop().await });
        }
        if self
            .inverters
            .iter()
            .any(|inv| inv.cfg.policy.sleep_standby)
        {
            let this = Arc::clone(&self);
            let stats_group = Arc::clone(&stats_group);
            tokio::spawn(async move { this.sleep_loop(stats_group).await });
        }
        if self.inverters.iter().any(|inv| inv.cfg.policy.pv) {
            let this = Arc::clone(&self);
            tokio::spawn(async move { this.sun_loop().await });
        }
        {
            let this = Arc::clone(&self);
            tokio::spawn(async move { this.publish_loop().await });
        }
        {
            let this = Arc::clone(&self);
            tokio::spawn(async move { this.meter_influx_loop().await });
        }
        {
            let this = Arc::clone(&self);
            tokio::spawn(async move { this.home_assistant_loop().await });
        }
        crate::alerts::spawn(
            cfg.alerts.clone(),
            self.ha.clone(),
            Arc::clone(&self.meter),
            Arc::clone(&self.diagnostics),
        );

        crate::web::serve(
            Arc::clone(&self.telemetry),
            Arc::clone(&self.diagnostics),
            cfg.web_port,
            cfg.web_dir.clone(),
            Some(crate::rawmodbus::RawModbus::new(
                Arc::clone(&stats_group),
                cfg.modbus_write_enabled,
            )),
            self.inverters
                .iter()
                .map(|inv| (inv.id().to_string(), Arc::clone(&inv.controller)))
                .collect(),
        )
        .await
    }

    /// The diagnostics row for one connection, carrying whatever discovery
    /// concluded about it. `expected_identity` is the *configured* hint, not
    /// the discovered identity, so a line whose port moved shows as a mismatch
    /// on the diagnostics page instead of silently looking correct.
    fn connection(
        &self,
        id: &str,
        role: Role,
        order: u32,
        assignment: Option<&Assignment>,
    ) -> Arc<ConnectionStats> {
        let expected = assignment
            .and_then(|assignment| assignment.hint.as_ref())
            .and_then(|hint| match hint {
                crate::discovery::Hint::Inverter(id) => Some(id.clone()),
                _ => None,
            });

        let stats = ConnectionStats::new(
            id,
            role,
            assignment.and_then(|assignment| assignment.endpoint.clone()),
            expected,
            order,
        );
        if let Some(assignment) = assignment {
            stats.identify(
                assignment.identity.clone(),
                assignment.identification.clone(),
            );
            if !assignment.identified {
                stats.set_state(ConnectionState::Unidentified);
            }
        }
        self.diagnostics.register(stats)
    }

    async fn control_loop(self: Arc<Self>) {
        let mut interval = tokio::time::interval(CONTROL_INTERVAL);
        interval.set_missed_tick_behavior(MissedTickBehavior::Delay);

        loop {
            interval.tick().await;

            let now = now_ms();
            // Zeroed when its window has lapsed (meter.rs) — every consumer
            // of this value sees 0, never the last frozen reading.
            let meter_power = self.meter.get_active_power();
            let meter_stale = !self.meter.feed_fresh();
            if meter_stale != self.meter_hold.load(Ordering::Relaxed) {
                self.meter_hold.store(meter_stale, Ordering::Relaxed);
                if meter_stale {
                    tracing::warn!(
                        "the grid meter feed has gone stale: the central loop now HOLDS its \
                         plant targets (feeding a made-up 0 W to the PID would chase a grid \
                         flow nobody measured); all meter readings read zero until a fresh \
                         measurement arrives"
                    );
                } else {
                    tracing::info!(
                        "the grid meter feed is fresh again: the central loop resumes tracking"
                    );
                }
            }

            let charging =
                self.use_octopus_go.load(Ordering::Relaxed) && is_octopus_go_time_range();

            let states: Vec<InverterState> =
                self.inverters.iter().map(InverterRuntime::state).collect();

            let (allocation, needed, reserve_state) = {
                let mut law = self.law.lock().unwrap();
                law.set_meter_target(self.cfg.meter_target_power);
                law.set_charging(charging);

                let allocation = if charging {
                    // The Go charge is open-loop with respect to the grid
                    // meter (it integrates battery readings), so a stale
                    // meter does not stop it — but the fresh reading still
                    // closes the grid-import governor on the commanded
                    // charge, and a stale one merely freezes it.
                    law.tick_charge(meter_power, !meter_stale, &states, now)
                } else if meter_stale {
                    law.hold()
                } else {
                    law.tick_balance(meter_power, &states, now)
                };
                let needed = law.pid_snapshot().output;
                (allocation, needed, law.allocation().state)
            };

            // Hand each inverter the share the allocator gave it.
            for (inverter, share) in self.inverters.iter().zip(allocation.inverters.iter()) {
                inverter.controller.set_target(share.target);
            }

            {
                let mut last = self.last_reserve_state.lock().unwrap();
                if *last != reserve_state {
                    tracing::info!(
                        state = reserve_state.as_str(),
                        targets = ?allocation.targets(),
                        "reserve state changed"
                    );
                    *last = reserve_state;
                }
            }

            // Line protocol: fields are comma-separated; the first space ends
            // the field set and InfluxDB would read the next field as the
            // timestamp ("bad timestamp" 400s).
            let mut fields = format!("meter_power={meter_power},needed_power={needed}");
            for inverter in &self.inverters {
                fields.push_str(&format!(
                    ",{}_actual_power={},{}_target_power={},{}_nudge={}",
                    inverter.id(),
                    inverter.driver.control_power(),
                    inverter.id(),
                    inverter.controller.target(),
                    inverter.id(),
                    inverter.controller.last_nudge(),
                ));
            }
            self.influx.write(format!("relay {fields} {now}"));
        }
    }

    /// Feed Home Assistant's `sun.sun` sun times to the allocator — the
    /// preferred source for the PV unit's sleep window (`Allocator::pv_watch`
    /// in `allocation.rs`). A successful read always refreshes the feed; a
    /// failed read does nothing at all — the stale feed ages out inside the
    /// allocator and the window falls through to the locally computed tier.
    /// Nothing here can block a decision: the control loop reads the
    /// allocator, never Home Assistant, and this task exists so that a
    /// Home Assistant outage is invisible to the plant.
    async fn sun_loop(self: Arc<Self>) {
        let mut interval = tokio::time::interval(SUN_POLL_INTERVAL);
        loop {
            interval.tick().await;
            let Some((rising_ms, setting_ms)) = self.ha.read_sun_times().await else {
                continue;
            };
            // The std lock is taken and released within this statement —
            // never held across an await, same discipline as every other
            // loop that touches the law.
            self.law
                .lock()
                .unwrap()
                .set_sun_feed(rising_ms, setting_ms, now_ms());
        }
    }

    /// Reconcile the sleeping devices with the allocator's standby policy.
    ///
    /// The allocator only states a wish (`desired_sleep`); this loop is the
    /// only thing that writes the driver's power-control register, and it
    /// decides by comparing the wish against what the **device reports**
    /// (`is_asleep`, fed by the stats poll of that same register) — never
    /// against a remembered intention. A lost or refused write therefore
    /// retries on the next pass, and a sleep the device never entered shows
    /// up in telemetry exactly as what it is: wish unfulfilled, unit producing
    /// on standby. Both directions go through here, including the wake the
    /// rotation schedules ahead of a lead turn.
    async fn sleep_loop(self: Arc<Self>, stats_group: Arc<ModbusSlaveGroup>) {
        let mut interval = tokio::time::interval(SLEEP_LOOP_INTERVAL);
        interval.set_missed_tick_behavior(MissedTickBehavior::Delay);

        loop {
            interval.tick().await;
            let allocation = self.law.lock().unwrap().allocation().clone();

            for inverter in &self.inverters {
                if !inverter.cfg.policy.sleep_standby {
                    continue;
                }
                let Some(ctrl) = inverter.driver.power_ctrl() else {
                    continue;
                };
                let Some(share) = allocation.by_id(inverter.id()) else {
                    continue;
                };
                let physical = inverter.driver.is_asleep();
                if physical == share.desired_sleep {
                    continue;
                }

                let value = if share.desired_sleep {
                    ctrl.off
                } else {
                    ctrl.on
                };
                let action = if share.desired_sleep { "sleep" } else { "wake" };
                match stats_group
                    .write_register(inverter.cfg.slave, ctrl.register, value)
                    .await
                {
                    Ok(ack) => tracing::info!(
                        inverter = %inverter.id(),
                        %action,
                        register = ctrl.register,
                        value,
                        confirmed = ack.confirmed(),
                        "standby policy: wrote remote on/off"
                    ),
                    Err(err) => tracing::warn!(
                        inverter = %inverter.id(),
                        %action,
                        register = ctrl.register,
                        %err,
                        "standby sleep write failed; will retry"
                    ),
                }
            }
        }
    }

    /// One-shot Home Assistant cleanup: delete the battery-power trio of any
    /// unit whose battery block is a CAN echo rather than a measurement (the
    /// S6). The HA integration here pushes states over REST, so there is no
    /// retained-discovery mechanism to un-publish a retired entity — the
    /// entities a previous build created have to be deleted explicitly, or
    /// they sit there forever showing the shared bank's watts as if they were
    /// this unit's. Idempotent: a 404 is success.
    async fn retire_phantom_battery_entities(&self) {
        for inverter in &self.inverters {
            if inverter.driver.readings().battery_power.is_finite() {
                continue;
            }
            let prefix = inverter.cfg.ha_prefix.as_str();
            let names: [&str; 3] = if inverter.cfg.driver == "solis" {
                [
                    "battery_power",
                    "battery_charge_power",
                    "battery_discharge_power",
                ]
            } else {
                ["power", "charge_power", "discharge_power"]
            };
            for name in names {
                let entity = format!("{prefix}_{name}");
                tracing::info!(
                    entity,
                    "retiring phantom battery entity from Home Assistant"
                );
                self.ha.forget(&entity).await;
            }
        }
    }

    async fn publish_loop(self: Arc<Self>) {
        self.retire_phantom_battery_entities().await;
        let mut interval = tokio::time::interval(PUBLISH_INTERVAL);
        interval.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut publish_tick: u32 = 0;

        loop {
            interval.tick().await;

            let now = now_ms();
            let charging =
                self.use_octopus_go.load(Ordering::Relaxed) && is_octopus_go_time_range();

            let (pid, allocation, engaged, reserve_soc) = {
                let law = self.law.lock().unwrap();
                (
                    law.pid_snapshot(),
                    law.allocation().clone(),
                    law.allocator().engaged(),
                    law.allocator().reserve_soc(),
                )
            };

            self.telemetry.record(StatusSnapshot {
                ts: now,
                central: CentralTelemetry {
                    grid_power: self.meter.get_active_power(),
                    grid_voltage: self.meter.get_voltage(),
                    meter_target: self.cfg.meter_target_power,
                    pid,
                },
                inverters: self.inverter_telemetry(&allocation),
                reserve: ReserveTelemetry {
                    engaged,
                    state: allocation.state,
                    share: allocation.reserve_share,
                    absorbed: allocation.absorbed,
                    unmet: allocation.unmet,
                    soc: reserve_soc,
                    total_discharge_limit: allocation.total_discharge_limit,
                    total_charge_limit: allocation.total_charge_limit,
                    dark_standby: allocation.dark_standby,
                },
                sun: allocation.sun_watch.clone(),
                lab_solar_power: *self.lab_solar_power.lock().unwrap(),
                use_octopus_go: self.use_octopus_go.load(Ordering::Relaxed),
                charging,
                meter_stale: !self.meter.feed_fresh(),
            });

            publish_tick = publish_tick.wrapping_add(1);
            if publish_tick.is_multiple_of(ALLOCATION_PUBLISH_TICKS) {
                let mut fields = format!(
                    "total_discharge_limit={},total_charge_limit={},reserve_share={},absorbed={},unmet={},solax_soc={}",
                    allocation.total_discharge_limit,
                    allocation.total_charge_limit,
                    allocation.reserve_share,
                    allocation.absorbed,
                    allocation.unmet,
                    reserve_soc,
                );
                for inverter in &self.inverters {
                    let (discharge, charge) = allocation
                        .by_id(inverter.id())
                        .map(|share| (share.discharge_limit, share.charge_limit))
                        .unwrap_or((0.0, 0.0));
                    fields.push_str(&format!(
                        ",{}_discharge_limit={},{}_charge_limit={},{}_request_ms={}",
                        inverter.id(),
                        discharge,
                        inverter.id(),
                        charge,
                        inverter.id(),
                        inverter.controller.request_interval_ms(),
                    ));
                }
                self.influx.write(format!(
                    "allocation,state={} {fields} {now}",
                    allocation.state.as_str()
                ));
            }

            let last_reset = *self.last_metrics_reset.lock().unwrap();
            if now.saturating_sub(last_reset) >= METRICS_RESET_INTERVAL_MS {
                self.law.lock().unwrap().reset_metrics();
                for inverter in &self.inverters {
                    inverter.controller.reset_metrics();
                }
                *self.last_metrics_reset.lock().unwrap() = now;
            }
        }
    }

    async fn meter_influx_loop(self: Arc<Self>) {
        let mut interval = tokio::time::interval(METER_INFLUX_INTERVAL);
        interval.set_missed_tick_behavior(MissedTickBehavior::Delay);

        loop {
            interval.tick().await;
            self.influx.write(format!(
                "power,meter=grid power={} {}",
                self.meter.get_active_power(),
                now_ms()
            ));
        }
    }

    async fn home_assistant_loop(self: Arc<Self>) {
        let mut interval = tokio::time::interval(HOME_ASSISTANT_INTERVAL);
        interval.set_missed_tick_behavior(MissedTickBehavior::Delay);

        loop {
            interval.tick().await;

            self.publish_meter().await;
            for inverter in &self.inverters {
                self.publish_inverter(inverter).await;
            }
            self.publish_reserve().await;

            // The hold rule. This input_boolean's only writer is Home
            // Assistant, and HA restores an input_boolean's state across its
            // own restarts — so while no read is being answered, the last
            // confirmed answer is still the truth, provably. Hold it across
            // the outage: the 2026-12-03 HA core update flipped `charging`
            // off for ~40 s because a failed read used to mean "off".
            match self.ha.read_boolean("octopus_go").await {
                Some(use_octopus_go) => {
                    if self.go_hold_logged.swap(false, Ordering::Relaxed) {
                        tracing::info!(
                            use_octopus_go,
                            "Home Assistant answers the octopus_go read again"
                        );
                    }
                    self.use_octopus_go.store(use_octopus_go, Ordering::Relaxed);
                    self.persist_octopus_go(use_octopus_go);
                }
                None => {
                    if !self.go_hold_logged.swap(true, Ordering::Relaxed) {
                        tracing::warn!(
                            holding = self.use_octopus_go.load(Ordering::Relaxed),
                            "Home Assistant does not answer the octopus_go read: holding the last \
                             confirmed toggle — a Home Assistant outage neither starts nor stops \
                             the Go charge"
                        );
                    }
                }
            }

            let lab_solar_power = self.ha.read_float("plug_01_energy_power").await;
            *self.lab_solar_power.lock().unwrap() = lab_solar_power;
        }
    }

    /// Persist the last confirmed toggle so a relay restart during an HA
    /// outage still knows whether the user wants the Go charge. Written only
    /// when the confirmed value actually changes, never per poll.
    fn persist_octopus_go(&self, on: bool) {
        let mut persisted = self.go_persisted.lock().unwrap();
        if *persisted == Some(on) {
            return;
        }
        match store_octopus_go(&octopus_go_path(&self.cfg.state_dir), on) {
            Ok(()) => *persisted = Some(on),
            Err(err) => tracing::warn!(
                err = %err,
                "could not persist the octopus_go toggle: a restart while Home Assistant is \
                 down will not know it"
            ),
        }
    }

    async fn publish_meter(&self) {
        let meter_power = (self.meter.get_active_power() * 100.0).round() / 100.0;

        self.ha
            .send("meter_power", "Meter Power", meter_power, "W")
            .await;

        let import = if meter_power > 0.0 { meter_power } else { 0.0 };
        let export = if meter_power < 0.0 { -meter_power } else { 0.0 };

        self.ha
            .send("meter_import_power", "Meter Import Power", import, "W")
            .await;
        self.ha
            .send("meter_export_power", "Meter Export Power", export, "W")
            .await;

        // Live per-kWh prices. Home Assistant's energy dashboard references
        // these two entities as its import/export price sources, so the
        // tariff lives in this process (the config module) rather than in
        // static numbers buried in the dashboard's storage — which is exactly
        // how the old 8.5p/15p survived two tariff changes.
        let tariff = self.cfg.tariff;
        let import_price = current_import_price(tariff, is_octopus_go_time_range());
        self.ha
            .send(
                "energy_current_price_per_kwh",
                "Energy Current Price Per kWh",
                import_price,
                PRICE_UNIT,
            )
            .await;
        self.ha
            .send(
                "energy_export_price_per_kwh",
                "Energy Export Price Per kWh",
                tariff.export,
                PRICE_UNIT,
            )
            .await;
    }

    /// Publishes what the allocator decided, so the reserve is visible to
    /// automations and to anything watching Home Assistant.
    async fn publish_reserve(&self) {
        let allocation = self.law.lock().unwrap().allocation().clone();

        self.ha
            .send_str(
                "solax_reserve_state",
                "Solax Reserve State",
                allocation.state.as_str(),
                "",
            )
            .await;
        self.ha
            .send(
                "solax_reserve_power",
                "Solax Reserve Power",
                allocation.reserve_share,
                "W",
            )
            .await;
        // The primary group's summed authority. Historically published as the
        // bare `sensor.inverter_authority` — since the 2026-12-01 naming pass
        // it carries the lead unit's own prefix and display name, so HA shows
        // "Solis1 Authority" rather than an anonymous "Inverter". The first
        // plant entry *is* the primary group's first line, so its prefix is
        // the natural namespace; a plant with no inverters cannot exist here.
        if let Some(primary) = self.inverters.first() {
            let entity = format!("{}_authority", primary.cfg.ha_prefix);
            let label = format!("{} Authority", primary.name());
            self.ha
                .send(&entity, &label, allocation.total_discharge_limit, "W")
                .await;
        }

        // The Solax's own authority. That entity id is what the dashboard and
        // any automations have always used, so it follows the inverter *called*
        // solax — not index 1, which since the primary group arrived is the
        // second Solis. A plant without a Solax falls back to its first reserve.
        if let Some(reserve) = allocation
            .inverters
            .iter()
            .find(|inv| inv.id == "solax")
            .or_else(|| allocation.inverters.iter().find(|inv| !inv.primary))
        {
            self.ha
                .send(
                    "solax_authority",
                    "Solax Authority",
                    reserve.discharge_limit,
                    "W",
                )
                .await;
        }
    }

    /// One inverter's readings, published under the entity ids its driver has
    /// always used (see `InverterConfig::ha_prefix`).
    async fn publish_inverter(&self, inverter: &InverterRuntime) {
        let readings = inverter.driver.readings();
        let power = readings.battery_power;
        // A non-finite battery figure means the battery block on this unit is
        // not a measurement of it (the S6's CAN echo — see
        // `SolisInverter::readings`). The trio is not published at all, and
        // `retire_phantom_battery_entities` deletes whatever an older build
        // left in Home Assistant.
        let charge = if power < 0.0 { -power } else { 0.0 };
        let discharge = if power > 0.0 { power } else { 0.0 };

        // A couple of drivers published their power registers under longer
        // names before this generalised; keep them.
        let legacy = inverter.cfg.driver == "solis";
        let prefix = inverter.cfg.ha_prefix.as_str();
        let name = inverter.name();
        let field = |generic: &str, legacy_name: &str| -> String {
            if legacy {
                format!("{prefix}_{legacy_name}")
            } else {
                format!("{prefix}_{generic}")
            }
        };

        let mut numeric: Vec<(String, String, f64, &'static str)> = Vec::new();
        if power.is_finite() {
            numeric.extend([
                (
                    field("power", "battery_power"),
                    format!("{name} Battery Power"),
                    power,
                    "W",
                ),
                (
                    field("charge_power", "battery_charge_power"),
                    format!("{name} Battery Charge Power"),
                    charge,
                    "W",
                ),
                (
                    field("discharge_power", "battery_discharge_power"),
                    format!("{name} Battery Discharge Power"),
                    discharge,
                    "W",
                ),
            ]);
        } else if let Some(inverting) = readings.inverting_power {
            // An AC-measured unit (the S6): the battery trio stays retired —
            // its register is the shared bank's CAN echo — but the AC port is
            // the unit's own measurement, and on that unit every AC watt is a
            // battery watt (no PV, no load output). The energy dashboard
            // needs a directional statistic per battery, so the split of the
            // signed inverting power goes out as two always-positive sensors;
            // the `_ac_` in the names says which port measured them.
            let (ac_charge, ac_discharge) = ac_charge_discharge(inverting);
            numeric.push((
                format!("{prefix}_ac_charge_power"),
                format!("{name} AC Charge Power"),
                ac_charge,
                "W",
            ));
            numeric.push((
                format!("{prefix}_ac_discharge_power"),
                format!("{name} AC Discharge Power"),
                ac_discharge,
                "W",
            ));
        }

        let mut optional = |value: Option<f64>,
                            generic: &str,
                            legacy_name: &str,
                            label: &str,
                            unit: &'static str| {
            if let Some(value) = value {
                numeric.push((
                    field(generic, legacy_name),
                    format!("{name} {label}"),
                    value,
                    unit,
                ));
            }
        };
        optional(
            readings.percentage,
            "percentage",
            "percentage",
            "Percentage",
            "%",
        );
        optional(
            readings.solar_power,
            "solar_power",
            "pv_power",
            "PV Power",
            "W",
        );
        optional(
            readings.solar_voltage,
            "solar_voltage",
            "pv_voltage_2",
            "PV Voltage 2",
            "V",
        );
        optional(
            readings.battery_voltage,
            "battery_voltage",
            "battery_voltage",
            "Battery Voltage",
            "V",
        );
        optional(
            readings.load_power,
            "load_power",
            "output_power",
            "Output Power",
            "W",
        );
        // The unit's own AC-port measurement. Published separately from
        // `battery_power` because on some firmware (the S6) the battery block
        // is the BMS's CAN figure, not a measurement of this inverter.
        optional(
            readings.inverting_power,
            "inverting_power",
            "inverting_power",
            "Inverting Power",
            "W",
        );
        optional(
            readings.ac_voltage,
            "ac_voltage",
            "ac_voltage",
            "AC Voltage",
            "V",
        );

        for (entity, label, value, unit) in numeric {
            self.ha.send(&entity, &label, value, unit).await;
        }

        if let Some(status) = readings.status {
            self.ha
                .send_str(
                    &field("status", "status"),
                    &format!("{name} Status"),
                    &status,
                    "",
                )
                .await;
        }
    }

    fn inverter_telemetry(&self, allocation: &Allocation) -> Vec<InverterTelemetry> {
        self.inverters
            .iter()
            .zip(allocation.inverters.iter())
            .map(|(inverter, share)| {
                let readings = inverter.driver.readings();
                let power_regs = inverter.driver.power_regs();

                InverterTelemetry {
                    id: inverter.id().to_string(),
                    name: inverter.name().to_string(),
                    primary: share.primary,
                    lead: share.lead,
                    asleep: share.asleep,
                    desired_sleep: share.desired_sleep,
                    pv: share.pv,
                    present: inverter.cache.contains(power_regs.0, power_regs.1),
                    stale: !inverter.fresh(power_regs, POWER_STALE_MS),
                    // NaN (the retired-phantom figure) becomes None, matching
                    // what serde_json already puts on the wire as null.
                    battery_power: readings
                        .battery_power
                        .is_finite()
                        .then_some(readings.battery_power),
                    control_power: inverter.driver.control_power(),
                    power_source: Cow::Borrowed(match inverter.cfg.power_source {
                        PowerSource::Battery => "battery",
                        PowerSource::Ac => "ac",
                    }),
                    solar_power: readings.solar_power,
                    battery_voltage: readings.battery_voltage,
                    solar_voltage: readings.solar_voltage,
                    ac_voltage: readings.ac_voltage,
                    load_power: readings.load_power,
                    inverting_power: readings.inverting_power,
                    percentage: readings.percentage,
                    status: readings.status,
                    target: share.target,
                    last_nudge: inverter.controller.last_nudge(),
                    discharge_limit: share.discharge_limit,
                    charge_limit: share.charge_limit,
                    absorbing: share.absorbing,
                    request_interval_ms: inverter.controller.request_interval_ms(),
                    pid: inverter.controller.pid_snapshot(),
                }
            })
            .collect()
    }
}

/// The import price the dashboard should be pricing at right now (GBP/kWh).
/// The cheap window is the Octopus Go window — the same one the battery
/// charge regime runs in, which is the point of the tariff.
fn current_import_price(tariff: TariffSettings, cheap: bool) -> f64 {
    if cheap {
        tariff.import_night
    } else {
        tariff.import_day
    }
}

/// Splits a signed AC-port power (W) into `(charge, discharge)`, both ≥ 0.
/// The convention the plant runs on: positive = to grid = discharging,
/// negative = from grid = charging — the same sign [`Inverter::control_power`]
/// guarantees for either source.
fn ac_charge_discharge(inverting: f64) -> (f64, f64) {
    (inverting.min(0.0).abs(), inverting.max(0.0))
}

/// Where the last *confirmed* Home Assistant `input_boolean.octopus_go`
/// lives: the value that lets a relay restart during an HA outage still run
/// the night's Go charge. `home_assistant_loop` writes it, `Controller::new`
/// reads it.
fn octopus_go_path(state_dir: &str) -> std::path::PathBuf {
    std::path::Path::new(state_dir).join("octopus-go")
}

fn load_octopus_go(path: &std::path::Path) -> Option<bool> {
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return None,
        Err(err) => {
            tracing::warn!(path = %path.display(), err = %err, "could not read the stored octopus_go toggle");
            return None;
        }
    };
    match text.trim() {
        "on" => Some(true),
        "off" => Some(false),
        other => {
            tracing::warn!(path = %path.display(), value = other, "stored octopus_go toggle is neither on nor off: ignoring it");
            None
        }
    }
}

/// Write then rename, so a power cut mid-write can never leave a torn word
/// that seeds the wrong answer next boot.
fn store_octopus_go(path: &std::path::Path, on: bool) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, if on { "on\n" } else { "off\n" })?;
    std::fs::rename(&tmp, path)
}

fn initial_snapshot(
    law: &Arc<Mutex<ControlLaw>>,
    cfg: &Config,
    use_octopus_go: bool,
) -> StatusSnapshot {
    let (pid, allocation) = {
        let law = law.lock().unwrap();
        (law.pid_snapshot(), law.allocation().clone())
    };

    StatusSnapshot {
        ts: now_ms(),
        central: CentralTelemetry {
            grid_power: 0.0,
            grid_voltage: 0.0,
            meter_target: cfg.meter_target_power,
            pid: pid.clone(),
        },
        inverters: allocation
            .inverters
            .iter()
            .map(|share| empty_inverter(share, pid.clone()))
            .collect(),
        reserve: ReserveTelemetry {
            engaged: false,
            state: ReserveState::PrimaryOnly,
            share: 0.0,
            absorbed: 0.0,
            unmet: 0.0,
            soc: 0.0,
            total_discharge_limit: 0.0,
            total_charge_limit: 0.0,
            dark_standby: false,
        },
        sun: allocation.sun_watch.clone(),
        lab_solar_power: 0.0,
        use_octopus_go,
        charging: use_octopus_go && is_octopus_go_time_range(),
        meter_stale: false,
    }
}

fn empty_inverter(
    share: &crate::allocation::InverterAllocation,
    pid: crate::pid::PidSnapshot,
) -> InverterTelemetry {
    InverterTelemetry {
        id: share.id.clone(),
        name: share.name.clone(),
        primary: share.primary,
        lead: share.lead,
        asleep: share.asleep,
        desired_sleep: share.desired_sleep,
        pv: share.pv,
        present: false,
        stale: false,
        battery_power: None,
        control_power: 0.0,
        // Not a real source: `present: false` is the honest answer here, and a
        // dashboard must not dress a missing inverter up as an idle one.
        power_source: Cow::Borrowed("battery"),
        solar_power: None,
        battery_voltage: None,
        solar_voltage: None,
        ac_voltage: None,
        load_power: None,
        inverting_power: None,
        percentage: None,
        status: None,
        target: 0.0,
        last_nudge: 0.0,
        discharge_limit: 0.0,
        charge_limit: 0.0,
        absorbing: false,
        request_interval_ms: 0.0,
        pid,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The plant publishes these prices as Home Assistant's energy-dashboard
    /// price entities, and the dashboard has to land on the user's tariff:
    /// 34.25p/kWh 05:30-00:30, 9.40p/kWh 00:30-05:30, 12.00p export.
    #[test]
    fn the_published_import_price_follows_the_cheap_window() {
        let tariff = TariffSettings {
            import_day: 0.3425,
            import_night: 0.094,
            export: 0.12,
        };
        assert_eq!(current_import_price(tariff, true), 0.094);
        assert_eq!(current_import_price(tariff, false), 0.3425);
    }

    /// The sign convention behind the solis2 energy split: the AC register is
    /// "+" toward the grid, so a discharging unit fills the discharge leg and a
    /// charging one the charge leg — never both, and never the wrong one.
    #[test]
    fn the_ac_split_puts_the_watts_on_the_side_the_port_is_actually_on() {
        assert_eq!(ac_charge_discharge(2_400.0), (0.0, 2_400.0));
        assert_eq!(ac_charge_discharge(-3_033.0), (3_033.0, 0.0));
        assert_eq!(ac_charge_discharge(0.0), (0.0, 0.0));
    }

    /// The Octopus Go gate must survive a relay restart during an HA outage:
    /// the last *confirmed* toggle lives in the state dir and seeds the gate
    /// at boot, both ways — including an explicit off, so a restart can never
    /// invent a charge the user switched off.
    #[test]
    fn the_octopus_go_toggle_survives_a_restart_through_its_state_file() {
        let dir = std::env::temp_dir().join("meter-relay-octopus-go-roundtrip");
        let path = octopus_go_path(dir.to_str().unwrap());
        let _ = std::fs::create_dir_all(&dir);
        let _ = std::fs::remove_file(&path);

        assert_eq!(load_octopus_go(&path), None, "no file is no answer");

        for on in [true, false, true] {
            store_octopus_go(&path, on).unwrap();
            assert_eq!(load_octopus_go(&path), Some(on));
        }
        // The rename form: no `.tmp` litter may remain beside it.
        assert!(!path.with_extension("tmp").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A torn or junk state file must be ignored, never guessed at — the
    /// gate then simply waits for the first confirmed HA read, as before any
    /// state existed.
    #[test]
    fn a_junk_octopus_go_state_file_is_no_answer() {
        let dir = std::env::temp_dir().join("meter-relay-octopus-go-junk");
        let path = octopus_go_path(dir.to_str().unwrap());
        let _ = std::fs::create_dir_all(&dir);

        for junk in ["", "   ", "onn", "n", "true", "1"] {
            std::fs::write(&path, junk).unwrap();
            assert_eq!(
                load_octopus_go(&path),
                None,
                "invented an answer from {junk:?}"
            );
        }
        // The words HA itself uses are the valid spellings.
        std::fs::write(&path, "on\n").unwrap();
        assert_eq!(load_octopus_go(&path), Some(true));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
