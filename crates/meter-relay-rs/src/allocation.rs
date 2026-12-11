//! Priority allocation of the central demand across the plant's inverters.
//!
//! The plant is a **priority-ordered list** of inverters, split into a *primary
//! group* (`InverterPolicy::primary`, `MR_<ID>_PRIMARY`) and a *reserve group*
//! (everyone else). Nothing here knows how many inverters there are or what they
//! are called — the policy for each one lives in [`InverterPolicy`], and the
//! order of that list *is* the priority order. Adding a third inverter is a
//! config change, not a rewrite. A group may hold more than one inverter, and
//! when it does **one member leads at a time** — the wear a group used to
//! spread across units is now spread across *hours* (see *Discharge*).
//!
//! `CONTROL-REVIEW.md` measured the old fixed 2:1 split as the structural
//! defect: the small battery was asked for a third of *every* demand, so it was
//! either saturated or empty for most of the day. The rule here is a priority
//! (water-filling) split instead, and it runs in **both directions** with the
//! same shape:
//!
//! * **Discharge.** One member of the primary group **leads**: it carries the
//!   whole demand up to the authority it has been *observed* to deliver, and
//!   only what the lead cannot cover is filled into the group's other members,
//!   in list order. Below the lead's authority exactly one inverter runs — an
//!   operating inverter pays its fixed losses whatever it carries, so from
//!   2026-11-30 (efficiency first) one unit at 2 kW is preferred over two at
//!   1 kW. The lead role **rotates** between the group's members every
//!   `lead_rotate_ms` (`MR_LEAD_ROTATE_MS`, default one hour) on the epoch
//!   clock, so each unit leads in turn instead of every unit working every
//!   evening, and a member that has stopped reporting is skipped — a dead
//!   line must not be handed the whole demand while a healthy one stands by.
//!   The reserve joins in only once the loop has demonstrated the group cannot
//!   cope: the central PID must be sitting at the group's limit with the grid
//!   still off target, sustained past a short confirmation delay.
//!   It stays in until the demand has fallen back comfortably inside the group's
//!   own authority (hysteresis), or it reaches its state-of-charge floor.
//!
//! * **Charge.** Walk the same fill order — the group's lead first, then the
//!   group's other members, then the reserve; each inverter absorbs what is
//!   left of the surplus, up to the authority it has been observed to *accept*
//!   and its own state-of-charge ceiling. Inverters with `absorb_surplus =
//!   false` are skipped. This is what keeps the reserve usable as a *discharge* reserve:
//!   the main bank takes the surplus first, and only what it cannot absorb (a
//!   near-full pack tapering to a few hundred watts) spills down the list into
//!   the reserve, so the reserve is full when a load spike needs it. It is also
//!   self-limiting: a full reserve's acceptance collapses and it stops being
//!   asked, which is the same learned-authority mechanism the discharge side
//!   uses.
//!
//!   Note the deliberate trade-off: surplus absorbed by the reserve is surplus
//!   not exported at 12p/kWh. `absorb_surplus = false` restores pure export for
//!   an inverter (see §4.6 of the review, which argues for export on tariff
//!   grounds alone); the reserve exists to cover demand the main bank cannot, so
//!   the default here is to keep it charged.
//!
//! * **Standby.** A primary-group member standing by with (effectively)
//!   nothing to do for `standby_sleep_after_ms` is put fully off through the
//!   driver's remote on/off, and battery-refusal *dark standby* extends that
//!   even to the lead. One exemption is physics, not policy: the unit the PV
//!   array is wired to (`InverterPolicy::pv`) is never a sleep candidate
//!   **while the sun window is open** — remote-off would discard its harvest,
//!   and a sleeper cannot see the sunrise. At night it sleeps like anyone
//!   else, and the window itself keeps it warm before dawn even under a dark
//!   latch, so the always-awake PV unit is what ends the dark at sunrise.
//!
//! Authority is learned, not assumed. Each inverter carries one estimate per
//! direction, revised down when it is asked for its limit and delivers less
//! (a tapering battery near full, a pack that is empty) and allowed to relax
//! back up slowly once it delivers what it is asked for. The central loop's
//! output clamp is set from those estimates every tick: that is what removes
//! the windup the review measured at midday, where the loop asked for a mean
//! -1861 W of charge against 179 W of actual acceptance and stayed pinned.

use std::borrow::Cow;

use serde::{Deserialize, Serialize};

/// Tolerated gap between requested and delivered power before an authority
/// estimate is revised downwards (W).
const AUTHORITY_MARGIN_W: f64 = 150.0;
/// The least power that must actually be flowing for "it kept up" to count as
/// evidence, so a direction nobody is using cannot drift upwards on its own
/// noise. Deliberately near the noise floor and **not** a floor on the command:
/// gating on the command re-creates the dead zone this is here to close, one
/// level down — a starved member is asked for little *because* its estimate is
/// low, so 300 W would have left it frozen at 163 W all the same. The safety
/// against climbing past what a unit can do is not this floor: it is the
/// deficit path, which snaps the estimate to the observed delivery 3 s after a
/// command stops being met, and the grace window only covers the very first
/// command of a run.
const AUTHORITY_EARN_MIN_W: f64 = 20.0;
/// How long after the relay (re)starts, or after a measurement gap closes, a
/// gap between command and delivery is treated as a ramp rather than a refusal.
/// The central split hands an inverter its demand immediately, but that unit's
/// own loop has to wind its nudge up from zero through the inverter's
/// meter-driven current control, which takes seconds. Measured 2026-11-28: the
/// first command after a restart took solis2 from its 3.0 kW ceiling to the
/// 163 W floor in under 4 s.
const AUTHORITY_GRACE_MS: u64 = 15_000;
/// How fast a collapsed authority estimate may probe back up (W/s).
const AUTHORITY_RELAX_W_PER_S: f64 = 60.0;
/// A command that rises faster than this is a **new demand**, not the estimate's
/// own probe, and the refusal clock is restarted for it (W/s).
///
/// This is the fix for the 2026-11-30 field failure, which is what a kitchen
/// actually looks like: the load falls, the central loop cuts the command to a
/// few hundred watts and the inverters start coasting down; then the oven or
/// kettle steps on, the command jumps towards full authority while the delivery
/// is still *falling* from the old, lower command. The old rule started the
/// refusal clock the moment the gap appeared, the delivery could not exceed the
/// peak it was falling *from* inside the confirm window, and the estimate
/// collapsed to `delivered + 150 W` — measured at 991 W on a 3.6 kW unit,
/// 2.6 kW of authority lost at exactly the moment the house needed it. It then
/// clawed back at `AUTHORITY_RELAX_W_PER_S`, which is 24 s for that gap, so the
/// grid imported ~2 kW throughout (14:04:38→14:05:24). Replaying the hour's
/// 100 Hz command/measurement traces through this rule cuts the meaningful
/// collapses from 27 to 7 (the 7 are all near the ceiling, ≤130 W low).
///
/// The threshold must stay clearly **above** `AUTHORITY_RELAX_W_PER_S`: the
/// estimate's own probe raises the command at exactly that rate, and a plant
/// that refuses during the probe must still collapse (see
/// `a_refusal_during_the_probe_still_collapses`). At 2× the probe rate a real
/// step (hundreds of W/s) is unmistakable.
const AUTHORITY_STEP_RATE_W_PER_S: f64 = 2.0 * AUTHORITY_RELAX_W_PER_S;
/// Delivery must rise by at least this much inside a deficit run for the gap to
/// count as the plant *catching up* rather than refusing (W).
///
/// This is the fix for the field failure of 2026-09-23. The estimate's own
/// upward probe (60 W/s) trails the real Solis by ~200 W, which a flat 150 W
/// margin read as refusal: every probe collapsed the estimate to what had
/// already been delivered, the central loop was clamped to that fraction of the
/// configured rating, and the grid imported ~1 kW for minutes while a 3.6 kW
/// bank sat at ~1 kW. A refusal is a gap that stops closing; a gap that is
/// closing is the plant following a moving command. Requiring delivery to be
/// stationary separates the two without tolerating a genuine refusal.
///
/// It must be small enough that *any* real ramp counts as progress. The first
/// value, 50 W, demanded ~17 W/s inside the 3 s confirm window and so read a
/// slow-but-live charge as a refusal: on 2026-10-01 the Solis's learned charge
/// limit crawled from ~1.4 kW to its 3.6 kW rating at ~6 W/s (seven minutes) in
/// both the Go window and midday PV. Because the command is the estimate, the
/// collapse pinned the command ~150 W above the plant, and the plant could then
/// only ramp as fast as that small gap drove it — a self-limiting ratchet, not
/// the inverter's own soft-start. See `a_slow_charging_plant_...` and
/// `a_load_step_does_not_collapse_the_estimate`: 10 W is above the smoothed
/// battery-power noise floor and below a 6 W/s ramp's progress in the window.
const DELIVERY_PROGRESS_W: f64 = 10.0;
/// After a downward revision, wait this long before probing upwards again (ms).
const AUTHORITY_HOLD_MS: u64 = 20_000;
/// A command within this distance of an estimate counts as leaning on it (W).
const PROBE_BAND_W: f64 = 50.0;
/// A deficit must persist this long before the estimate is revised down (ms).
/// Long enough to ride out the plant's own step response (the inverters' loops
/// take a fraction of a second; the measured authority table shows ~0.98
/// tracking once settled) and slow enough that a genuine refusal - a full
/// battery taking 100 W of a 3.6 kW request - still collapses the estimate
/// within a few seconds.
const AUTHORITY_CONFIRM_MS: u64 = 3_000;
/// A plant asked for power that delivers *none at all* has not refused — it has
/// not acted. A command below a device's minimum start power produces exactly
/// this, and since growth needs the plant to answer, an estimate collapsed onto
/// such a device can never grow: the device is asked for a command too small to
/// stir it, for as long as the process runs. This is the reserve on 2026-09-26,
/// found with both its limits pinned at `AUTHORITY_MARGIN_W` and delivering
/// zero for five hours (W).
const AUTHORITY_SILENT_W: f64 = 1.0;
/// How often a silent plant is offered a larger command (ms).
const AUTHORITY_REPROBE_MS: u64 = 30_000;
/// The least each silent re-probe adds to the ladder (W). The ladder also
/// doubles, so a handful of probes covers the range from the margin floor to
/// any rating without a long tail once the plant starts answering.
const AUTHORITY_REPROBE_STEP_W: f64 = 500.0;
/// How far the loop's demand must be from the primary-only limit to count as
/// "asking for everything the primary has" (W).
const NEAR_LIMIT_W: f64 = 50.0;
/// Smoothing applied to *both* the command and the measurement before they are
/// compared. Smoothing them together matters: comparing a smoothed measurement
/// against a raw command would read every command step as a deficit and
/// collapse the estimate on every load change.
const SMOOTHING_TAU_S: f64 = 0.5;
/// A commanded charge smaller than this is reported as idle rather than as
/// "absorbing surplus" (W).
const ABSORBING_DEADBAND_W: f64 = 1.0;
/// A learned state of charge is not allowed to fall outside this range (%).
const SOC_MIN_PERCENT: f64 = 0.0;
const SOC_MAX_PERCENT: f64 = 100.0;
/// State of charge assumed for an inverter that reports one but has not been
/// read yet. Neutral rather than zero: the floor is a safety net for the
/// battery, not a data-availability check.
const SOC_UNKNOWN_SEED: f64 = 50.0;
/// A `sleep_standby` member counts as "asked for nothing" below this command
/// (W). Comfortably above the measurement noise the loops hold at zero and
/// comfortably below anything the plant would miss if the unit went dark.
const STANDBY_IDLE_W: f64 = 50.0;
/// The wake value's promise, in ms: measured on the S6 (43007 = 0xBE,
/// 2026-11-30) the unit was back to "Generating" inside ~60 s of the write;
/// the rotation treats anything under this as not yet dependable and starts
/// the wake this much earlier on top of `standby_wake_before_ms`.
const SLEEP_BOOT_MARGIN_MS: u64 = 90_000;
// --- Battery-refusal dark standby (2026-11-30) ------------------------------
// Warm standby pays off while the battery might yet answer. Once the plant
// has proven it will not — every sleep-capable primary **measured at (almost)
// zero delivered watts while actually commanded**, sustained, with the grid
// still pulling demand nobody can serve — the plant is not waiting for a
// transition, it is waiting for *charge*, and keeping the bridges lit
// (~121 W AC-side on solis1, ~40 W from the bank on solis2, measured
// 2026-11-30) buys nothing at all. So the plant goes dark: it sleeps even
// the lead, which the ordinary rules exempt, and wakes the rotation-parity
// unit now and then to test the bank with measured power. An answer, a
// patch of sun, the charge window, or a stale probe wake everything through
// the same paths the rotation already trusts.
//
// Deliberately the entry signal is the **measured flow, not the learned
// authority**, even though a collapsing authority looks like the same story.
// It is not: a collapsed unit tracks its own floor up — `value` relaxes at
// `AUTHORITY_RELAX_W_PER_S` while the loop's command merely follows the
// estimate (the earn-back path of 2026-11-28), so the deficit condition
// `delivered + margin < commanded` keeps losing its own chase and `value`
// oscillates above any fixed collapse threshold. Watts are the witness;
// the authority is just the loop's bookkeeping about them.
/// Measured battery power (W, either direction) that still counts as
/// "delivering nothing": above the standby noise a refusing Generating unit
/// measured (84 W on solis1 once is the record; battery registers idle near
/// zero), below the smallest real command the collapsed loops make (~150 W).
const DARK_STANDBY_RECOVER_W: f64 = 120.0;
/// How long the whole sleep-capable group must sit at zero watts before the
/// plant believes it. A start-up race or a BMS current-limit blip does not
/// get the plant putting its bridges to bed; a dead bank does not lie for
/// five straight minutes.
const DARK_STANDBY_CONFIRM_MS: u64 = 5 * 60 * 1_000;
const DARK_STANDBY_ANSWER_MS: u64 = 5_000;
/// PV power (W) on a woken primary that ends dark standby: the sun is out,
/// and a dark bridge cannot charge anything with it.
const DARK_STANDBY_SUN_W: f64 = 50.0;
/// Demand (W) that says the house still wants battery power; without it
/// there is nothing being refused and nothing to prove.
const DARK_STANDBY_NEED_W: f64 = 250.0;
/// How long a probe stays awake (ms) — wake (~90 s boot margin) plus a
/// sustained measurement.
const DARK_STANDBY_PROBE_HOLD_MS: u64 = 180_000;
/// The hard ceiling (W) on any sleep-capable primary's discharge while the
/// dark latch holds. The probe must ask the bank for **probe-scale** power,
/// never for its rating: the authority the loop would otherwise hand it is
/// either frozen at pre-dark values (sleepers are not observed) or walking
/// back UP the re-probe ladder toward full rating (a ladder's job is to
/// re-find capacity on a silent plant — which is exactly the wrong thing to
/// do to an empty battery). Measured 2026-11-30 22:16: a probe whose battery
/// sag-answered released the latch and the plant immediately commanded 2970 W
/// into the sagging bank (nudge 913 W) — the owner saw the pack voltage drop.
/// 300 W is above the 120 W answer threshold with room for the BMS to open
/// fully if the bank really is back, and a depth-of-discharge the bank
/// survives without complaint even if it is not.
const DARK_PROBE_CAP_W: f64 = 300.0;

/// Deadband of the charge-side **grid-import governor** (W). While the
/// measured grid power sits within this band of `MR_MAX_GRID_IMPORT` the
/// commanded charge is neither trimmed nor restored, so loop noise around the
/// cap does not make the night charge saw.
const IMPORT_GOAL_HYSTERESIS_W: f64 = 300.0;
/// How fast the governor backs the charge **off** (fraction of full charge per
/// second) while the grid is over `MR_MAX_GRID_IMPORT`. Deliberately faster
/// than the restore rate: staying under the ceiling outranks charging fast.
const IMPORT_CHARGE_DOWN_PER_S: f64 = 0.05;
/// How fast the governor **restores** the charge toward full (fraction per
/// second) once headroom returns — the "bring it back up when able" half.
const IMPORT_CHARGE_UP_PER_S: f64 = 0.02;

/// What one inverter is doing this tick, as the allocator sees it.
#[derive(Clone, Copy, Debug)]
pub struct InverterState {
    /// Power the allocator last asked this inverter for (W, positive = discharge).
    pub commanded: f64,
    /// Measured battery power (W, positive = discharge).
    pub delivered: f64,
    /// Whether that measurement is fresh enough to learn from.
    pub fresh: bool,
    /// Measured state of charge (%), or NaN when this device has no SOC
    /// register, or its register has gone stale. NaN keeps the last known
    /// value rather than treating 0% as real.
    pub soc: f64,
    /// True while the device sits in its remote-off (sleeping) power state:
    /// reachable on the bus, producing nothing. Only meaningful for a driver
    /// with a power-control register; everyone else reports `false`.
    pub asleep: bool,
    /// PV power (W) this inverter's input is producing, NaN when the make has
    /// no PV sensing. Dark standby reads it: a dark bridge cannot put the
    /// sun's work into a battery.
    pub solar: f64,
}

impl Default for InverterState {
    fn default() -> Self {
        Self::new(0.0, 0.0, false)
    }
}

impl InverterState {
    pub fn new(commanded: f64, delivered: f64, fresh: bool) -> Self {
        Self {
            commanded,
            delivered,
            fresh,
            soc: f64::NAN,
            asleep: false,
            solar: f64::NAN,
        }
    }

    /// Attaches a state-of-charge reading (%). Pass NaN for "not reported".
    pub fn with_soc(mut self, soc: f64) -> Self {
        self.soc = soc;
        self
    }

    /// Whether the device is in its remote-off (sleeping) power state, as the
    /// controller observed it from the driver's power-control register. A
    /// sleeping inverter answers Modbus but produces nothing, so the allocator
    /// treats it as a measurement gap: no authority learning, no demand.
    pub fn with_asleep(mut self, asleep: bool) -> Self {
        self.asleep = asleep;
        self
    }

    /// Attaches this inverter's PV power (W). Pass NaN for "no PV sensing".
    pub fn with_solar(mut self, solar: f64) -> Self {
        self.solar = solar;
        self
    }
}

/// Static policy for one inverter.
///
/// The order of these in [`AllocatorConfig::inverters`] *is* the plant's
/// priority order, and [`InverterPolicy::primary`] says which group it belongs
/// to. Order then decides only who fills first *within* a group that has to
/// spill over, and which reserve is reached first.
#[derive(Clone, Debug)]
pub struct InverterPolicy {
    /// Stable key used by the JSON API, InfluxDB field names and Home
    /// Assistant entity ids (e.g. "solis"). Must be unique in the plant.
    pub id: String,
    /// Human-readable name for the dashboard (e.g. "Solis").
    pub name: String,
    /// Largest discharge this inverter may be asked for (W).
    pub max_discharge: f64,
    /// Largest charge this inverter may be asked for (W).
    pub max_charge: f64,
    /// Maximum rate of change of this inverter's target (W/s).
    pub slew_w_per_s: f64,
    /// Grid-charging target during the Go window (W, positive magnitude).
    pub charge_power: f64,
    /// Not discharged at or below this state of charge (%); `None` = no SOC
    /// sensing, so no floor.
    pub min_soc: Option<f64>,
    /// Not charged at or above this state of charge (%); `None` = no SOC
    /// sensing, so no ceiling.
    pub max_soc: Option<f64>,
    /// May this inverter absorb surplus PV that higher-priority inverters
    /// cannot take? `false` means it is discharge-only outside the Go window.
    pub absorb_surplus: bool,
    /// Put this inverter to **sleep** (driver `power_ctrl` off-value) while it
    /// stands by in balance mode, and wake it again before its next lead turn
    /// (`MR_<ID>_SLEEP_STANDBY`). Primary-group members only; needs a driver
    /// with a remote on/off register, enforced at startup. The Go window never
    /// sleeps anything: the night charge runs every bank at full rate.
    pub sleep_standby: bool,
    /// The **PV array is wired to this unit** (`MR_<ID>_PV`). A PV-connected
    /// unit is never a sleep candidate while the **sun window** is open —
    /// standby policy nor dark standby may write its remote-off between
    /// dawn-minus-margin and dusk-plus-margin ([`Allocator::pv_watch`] is the
    /// window's source of truth: Home Assistant first, computed from
    /// [`AllocatorConfig::pv_solar_location`] second, "always open" as the
    /// no-information failsafe). The physics (owner's lesson, 2026-12-02): a
    /// remote-off bridge kills its MPPTs, so the *daylit* hours it sleeps are
    /// harvest thrown away — and with the daily lead rotation the PV unit
    /// *is* the standing member on its off-day, idle at target ≈ 0 from dawn
    /// (its next lead turn is 24 h away, so `far` is true all day), while
    /// none of the wake overrides knows the sun is up: the charge regime
    /// comes at night and the plant stays calm on the battery. It also
    /// cannot report the sun — a sleeper's solar register reads nothing —
    /// so it cannot wake itself. Outside the window (night) it sleeps like
    /// any other member and its idle draw is reclaimed; the window wake,
    /// unlike the rotation wake, fires even while a dark latch holds, which
    /// makes it the awake witness whose `solar` reading is what dark
    /// standby's sunrise exit can actually see. It still rotates the **lead**
    /// role normally; being second while awake never touched its harvest.
    pub pv: bool,
    /// Is this inverter in the **primary group** — the actuator set that is on
    /// line for every discharge demand? One member of the group **leads** at a
    /// time and carries the demand up to its own authority; the group's other
    /// members pick up only what the lead cannot cover. Everyone outside the
    /// group is the reserve and joins only when the group's summed authority
    /// runs out (`MR_<ID>_PRIMARY`). The loader defaults it to the first entry,
    /// so a plant that never mentions it behaves exactly as it did when a
    /// single primary was the whole design; [`Allocator::new`] also promotes
    /// the first entry if nothing is marked, because a plant with no actuator
    /// on line cannot control anything.
    pub primary: bool,
}

impl InverterPolicy {
    /// A policy with the mechanism defaults and no SOC sensing.
    pub fn new(id: &str, name: &str) -> Self {
        Self {
            id: id.to_string(),
            name: name.to_string(),
            max_discharge: 1_500.0,
            max_charge: 1_000.0,
            slew_w_per_s: 1_200.0,
            charge_power: 1_000.0,
            min_soc: None,
            max_soc: None,
            absorb_surplus: true,
            // A hand-built policy is a reserve until a plant says otherwise.
            primary: false,
            sleep_standby: false,
            pv: false,
        }
    }

    fn senses_soc(&self) -> bool {
        self.min_soc.is_some() || self.max_soc.is_some()
    }
}

/// Policy inputs for the allocator. Everything here is a decision someone might
/// reasonably want to change; the mechanism constants above are not.
#[derive(Clone, Debug)]
pub struct AllocatorConfig {
    /// Grid error beyond the deadband that shows the primary has run out of
    /// authority and the reserve is needed (W).
    pub wake_error_w: f64,
    /// How long that error must persist before the reserve is engaged (ms).
    pub wake_delay_ms: u64,
    /// The reserve is released once the demand has been this far inside the
    /// primary's own authority (W).
    pub release_margin_w: f64,
    /// How long the demand must stay there before releasing (ms).
    pub release_delay_ms: u64,
    /// How long one member of the primary group leads before the role rotates
    /// to the next member (ms). The period is counted on the epoch clock
    /// (`now_ms()` is Unix time), so the swap lands on the same wall-clock
    /// boundary every day and a restart mid-period does not re-shuffle who is
    /// leading. `0` pins the lead to the first reporting member. The Go-window
    /// charge ignores this entirely: `split_charge` runs every bank at once
    /// because the cheap window is short and filling the bank at full rate
    /// outranks one inverter's fixed losses (owner's decision, 2026-11-30).
    pub lead_rotate_ms: u64,
    /// How long a `sleep_standby` member must have been assigned (effectively)
    /// nothing before the relay asks the driver to put it to sleep
    /// (`MR_STANDBY_SLEEP_AFTER_MS`).
    pub standby_sleep_after_ms: u64,
    /// How long before a sleeper's next scheduled lead turn the relay writes
    /// the wake value. The measured wake on the S6 (43007, 2026-11-30)
    /// resumes Generating inside ~60 s; this margin plus
    /// `SLEEP_BOOT_MARGIN_MS` is what guarantees an incoming lead is actually
    /// producing when the rotation hands it the demand
    /// (`MR_STANDBY_WAKE_BEFORE_MS`).
    pub standby_wake_before_ms: u64,
    /// Site coordinates for the **computed sun window** — the offline fallback
    /// tier behind Home Assistant's `sun.sun` (`MR_PV_SUN_LAT` /
    /// `MR_PV_SUN_LON`, both or neither). They only ever serve one question:
    /// during which hours could the PV unit's array produce, so it must not be
    /// remote-off then. `None` removes the computed tier — and with no HA feed
    /// either, the PV unit falls back to never sleeping at all (see
    /// [`Allocator::pv_watch`]).
    pub pv_solar_location: Option<(f64, f64)>,
    /// Lead/lag padding on every side of the sun window
    /// (`MR_PV_SUN_MARGIN_MS`). The window answers "could there be harvest",
    /// not "is there sun right now", so the padding is the harvest insurance:
    /// it is what guarantees the PV unit is warm and producing *before* first
    /// light (the wake is a register write plus a ~60 s boot, and
    /// `standby_wake_before_ms` is a separate, smaller lead on top) and that
    /// it is not judged asleep while the sky is still bright.
    pub pv_sun_margin_ms: u64,
    /// How often battery-refusal **dark standby** wakes one primary to probe
    /// the bank (`MR_DARK_STANDBY_PROBE_MS`). Once every sleep-capable
    /// primary's authority has collapsed to the floor and the demand is
    /// still being refused, the plant sleeps even the lead — warm standby
    /// behind a dead bank is pure loss — and this is how often the probe
    /// checks whether that is still true. `0` turns dark standby off.
    pub dark_standby_probe_ms: u64,
    /// Hard ceiling on the plant's **combined AC power** in either direction
    /// (W, magnitude), `MR_MAX_AC_POWER`. `0` disables the cap.
    ///
    /// This is a breaker-protection limit, not a battery one: every unit's AC
    /// current sums at the shared coupling point, so it is the plant's *total*
    /// AC flow — not any one inverter — that trips the circuit. It was added
    /// after the 32 A AC breaker tripped on the night of 2026-12-02/03, during
    /// the Octopus Go charge, when every bank charged at its own `charge_power`
    /// at once and their import exceeded the breaker. Both directions are
    /// clamped (a thermal breaker cares about the magnitude, not the sign).
    ///
    /// The clamp lives in [`Allocator::limits`] (so the central PID is never
    /// allowed to *command* past it, which would otherwise read as the battery
    /// refusing power and collapse the authority learner) *and* in
    /// [`Allocator::split_charge`] (the open-loop Go charge does not consult
    /// `limits`, so its summed `charge_power` is capped there directly).
    pub max_ac_power: f64,
    /// Hard ceiling on the plant's **grid import** (W, positive = import),
    /// `MR_MAX_GRID_IMPORT`. `0` disables the cap.
    ///
    /// This bounds only the import direction: the grid power the plant may
    /// *pull* at the coupling point (house demand the plant covers by
    /// charging, plus the open-loop Go charge). Export (discharge) is left to
    /// [`Self::max_ac_power`], so a plant can still push its full breaker
    /// budget to the grid while never drawing more than this from it.
    ///
    /// Like [`Self::max_ac_power`] it clamps the *commanded* charge — in
    /// [`Allocator::limits`] (so the central PID's output clamp is bounded and
    /// the authority learner never sees a phantom refusal) *and* in
    /// [`Allocator::split_charge`] (the open-loop Go charge does not consult
    /// `limits`). The effective import cap is the tighter of the two, so
    /// `MR_MAX_AC_POWER` and `MR_MAX_GRID_IMPORT` compose without conflict.
    pub max_grid_import: f64,
    /// The plant, in priority order; `InverterPolicy::primary` marks the
    /// primary group within it.
    pub inverters: Vec<InverterPolicy>,
}

impl Default for AllocatorConfig {
    fn default() -> Self {
        Self {
            wake_error_w: 120.0,
            wake_delay_ms: 1_500,
            release_margin_w: 250.0,
            release_delay_ms: 30_000,
            lead_rotate_ms: 60 * 60 * 1_000,
            standby_sleep_after_ms: 10 * 60 * 1_000,
            standby_wake_before_ms: 5 * 60 * 1_000,
            pv_solar_location: None,
            // 15 min of harvest insurance on each side of the window: at this
            // site latitude the array still makes hundreds of W below the
            // horizon line, far above the ~121 W the idle bridge costs.
            pv_sun_margin_ms: 15 * 60 * 1_000,
            dark_standby_probe_ms: 30 * 60 * 1_000,
            // No AC breaker cap unless a host names one: a plant wired across
            // circuits that can each carry their own unit needs no such limit.
            max_ac_power: 0.0,
            // No grid-import cap unless a host names one: a plant whose
            // import is bounded only by its own AC breaker needs no separate
            // import ceiling (see AllocatorConfig::max_grid_import).
            max_grid_import: 0.0,
            inverters: vec![
                // The large main bank: primary actuator in both directions.
                InverterPolicy {
                    max_discharge: 3_600.0,
                    max_charge: 3_600.0,
                    slew_w_per_s: 4_000.0,
                    charge_power: 4_000.0,
                    min_soc: None,
                    max_soc: None,
                    absorb_surplus: true,
                    primary: true,
                    ..InverterPolicy::new("solis", "Solis")
                },
                // The small reserve: discharge-only outside the Go window, but
                // it does absorb the surplus the main bank cannot take, so it
                // has charge to give when a load spike needs it.
                InverterPolicy {
                    max_discharge: 1_500.0,
                    max_charge: 1_000.0,
                    slew_w_per_s: 1_200.0,
                    charge_power: 1_000.0,
                    min_soc: Some(15.0),
                    max_soc: Some(95.0),
                    absorb_surplus: true,
                    ..InverterPolicy::new("solax", "Solax")
                },
            ],
        }
    }
}

impl AllocatorConfig {
    /// The policy for `id`, mutably — the concise way for callers and tests to
    /// retune one inverter without restating the whole plant.
    ///
    /// # Panics
    /// If no inverter in the plant has that id.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn policy_mut(&mut self, id: &str) -> &mut InverterPolicy {
        self.inverters
            .iter_mut()
            .find(|policy| policy.id == id)
            .unwrap_or_else(|| panic!("no inverter {id:?} in the plant"))
    }
}

/// Why the reserve is (not) contributing. Serialised for the dashboard and the
/// Influx tag, so the codes are part of the API. The four original spellings
/// are kept verbatim (even though "solis_only" now means "the primary group
/// alone", and a group may hold two inverters) so existing InfluxDB/Grafana
/// queries keep matching historical data.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReserveState {
    /// The primary group alone can meet the demand; the reserve is standing by.
    #[serde(rename = "solis_only")]
    PrimaryOnly,
    /// The group is at its limit and the grid is still off target; the wake
    /// confirmation timer is running.
    Waking,
    /// The reserve is supplying the part of the demand the group cannot.
    Reserve,
    /// The reserve is unusable: at or below its floor, or not reporting.
    SocFloor,
    /// Grid charging (Octopus Go window).
    Charging,
}

impl ReserveState {
    /// Snake-case code, as used in the JSON API and as an InfluxDB tag.
    pub fn as_str(&self) -> &'static str {
        match self {
            ReserveState::PrimaryOnly => "solis_only",
            ReserveState::Waking => "waking",
            ReserveState::Reserve => "reserve",
            ReserveState::SocFloor => "soc_floor",
            ReserveState::Charging => "charging",
        }
    }
}

/// Authority the engaged actuator set can deliver right now (W, magnitudes).
#[derive(Clone, Copy, Debug, Serialize)]
pub struct ActuatorLimits {
    pub discharge: f64,
    pub charge: f64,
}

/// One inverter's share of one tick's allocation, as published to telemetry.
#[derive(Clone, Debug, Serialize)]
pub struct InverterAllocation {
    /// Matches [`InverterPolicy::id`].
    pub id: String,
    pub name: String,
    /// Power the allocator asked this inverter for (W, positive = discharge).
    pub target: f64,
    pub discharge_limit: f64,
    pub charge_limit: f64,
    /// State of charge this inverter last reported (%), 0.0 when it has none.
    pub soc: f64,
    /// True while this inverter is in the primary group — the actuator set on
    /// line for every discharge demand.
    pub primary: bool,
    /// True for the primary-group member that **leads** this period: the one
    /// carrying the demand up to its own authority while the group's other
    /// members stand by for the overflow (`lead_rotate_ms`).
    pub lead: bool,
    /// True while the device sits in its remote-off (sleeping) power state,
    /// per the driver's power-control register. False on a make without one.
    pub asleep: bool,
    /// The standby policy's wish: true = this member should be asleep, false
    /// = should be awake, and the device has not caught up to it yet — a
    /// pending register write the controller reconciles.
    pub desired_sleep: bool,
    /// True for the unit the PV array is wired to (`MR_<ID>_PV`): the standby
    /// policy keeps it permanently warm, because a remote-off bridge discards
    /// its own harvest and cannot see the sunrise either.
    pub pv: bool,
    /// True while this inverter is being asked to absorb (charge).
    pub absorbing: bool,
}

/// One tick's allocation, as published to telemetry.
#[derive(Clone, Debug, Serialize)]
pub struct Allocation {
    /// Per-inverter shares, in the plant's priority order.
    pub inverters: Vec<InverterAllocation>,
    pub state: ReserveState,
    pub total_discharge_limit: f64,
    pub total_charge_limit: f64,
    /// The demand the reserve group is covering (W, discharge only).
    pub reserve_share: f64,
    /// The surplus the reserve group is absorbing (W, charge only).
    pub absorbed: f64,
    /// Battery-refusal dark standby: every sleep-capable primary collapsed
    /// and refused, so the plant sleeps even the lead and only probes the
    /// bank on a timer (`MR_DARK_STANDBY_PROBE_MS`).
    pub dark_standby: bool,
    /// The PV sun window as the allocator saw it this tick: which tier
    /// answered (`"ha"` | `"computed"`) and with which instants; `null` when
    /// neither did — and then the window is fail-safe-open, i.e. the PV unit
    /// never sleeps. The dashboard reads this to explain the PV unit's
    /// schedule without guessing.
    pub sun_watch: Option<SunWatch>,
    /// The demand the engaged set could not cover (W): grid error left over.
    pub unmet: f64,
}

impl Allocation {
    /// This inverter's share, or `None` if it is not in the plant.
    pub fn by_id(&self, id: &str) -> Option<&InverterAllocation> {
        self.inverters.iter().find(|inv| inv.id == id)
    }

    /// This inverter's target (W), or 0.0 if it is not in the plant.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn target(&self, id: &str) -> f64 {
        self.by_id(id).map(|inv| inv.target).unwrap_or(0.0)
    }

    /// Targets in priority order.
    pub fn targets(&self) -> Vec<f64> {
        self.inverters.iter().map(|inv| inv.target).collect()
    }
}

/// A learned limit for one direction of one inverter.
#[derive(Clone, Copy, Debug)]
struct AuthorityLimit {
    /// Never exceed the configured rating.
    ceiling: f64,
    /// Best estimate of what this inverter can actually deliver (W).
    value: f64,
    /// When the current run of "asked for this, did not deliver it" started.
    deficit_since: Option<u64>,
    /// Do not probe upwards before this time.
    hold_until: u64,
    /// What the plant had delivered when the current deficit run began. While
    /// delivery keeps rising past this the gap is the plant following a moving
    /// command, not a refusal.
    deficit_baseline: f64,
    /// The command seen on the previous tick, for spotting a *step* (a new
    /// demand) as opposed to the estimate's own slow probe.
    prev_commanded: f64,
    /// Until this time a gap is a ramp, not a refusal (see AUTHORITY_GRACE_MS).
    grace_until: u64,
    /// Highest command the re-probe ladder has reached since the plant last
    /// answered. Independent of `value`, which the collapse logic may pull back
    /// to the floor between probes — that is what lets a stranded estimate
    /// climb out instead of re-trying the same too-small command forever.
    reprobe_high: f64,
    /// Do not re-probe a silent plant before this time. Pushed forward while
    /// the plant is answering, so a probe only follows sustained silence.
    reprobe_at: u64,
}

impl AuthorityLimit {
    fn new(ceiling: f64) -> Self {
        Self {
            ceiling,
            value: ceiling,
            deficit_since: None,
            hold_until: 0,
            deficit_baseline: 0.0,
            prev_commanded: 0.0,
            grace_until: 0,
            reprobe_high: 0.0,
            reprobe_at: 0,
        }
    }

    fn limit(&self) -> f64 {
        self.value
    }

    /// Start a grace window: called when this direction is observed for the
    /// first time, which is also exactly when the central split has just handed
    /// the plant a demand its inner loop has not had time to act on yet.
    fn start_grace(&mut self, now: u64) {
        self.grace_until = now + AUTHORITY_GRACE_MS;
        self.deficit_since = Some(now);
    }

    /// Offers a silent plant a command one rung further up the ladder. The
    /// normal collapse logic takes the estimate straight back down if the plant
    /// still does not answer, so the cost of a wrong guess is a brief
    /// over-command rather than a standing one.
    fn escalate(&mut self, now: u64) {
        let from = self.reprobe_high.max(self.value);
        self.reprobe_high = (from * 2.0)
            .max(from + AUTHORITY_REPROBE_STEP_W)
            .min(self.ceiling);
        self.value = self.reprobe_high;
        self.deficit_since = Some(now);
        self.hold_until = 0;
        self.reprobe_at = now + AUTHORITY_REPROBE_MS;
    }

    /// One tick of "asked for `commanded`, delivered `delivered`", both as
    /// magnitudes in this direction and both smoothed the same way.
    ///
    /// A gap that stops closing means the plant cannot do what it is being
    /// asked, and the estimate is revised down to what it actually delivered.
    /// A gap that is still closing is the plant following a moving command -
    /// or a plant that is merely slower than the probe - so the probe
    /// continues. Either way a plant that keeps up is assumed to have headroom,
    /// so the estimate relaxes back towards the configured rating, slowly and
    /// only while the loop is actually leaning on it, so an idle direction does
    /// not drift upwards unattended.
    fn observe(&mut self, commanded: f64, delivered: f64, now: u64, dt: f64) {
        // Inside the grace window the plant is still chasing a command it was
        // only just handed: keep the stall clock pushed out and track where its
        // delivery has got to, but draw no conclusion from the gap.
        if now < self.grace_until {
            self.deficit_since = Some(now);
            self.deficit_baseline = delivered;
        }

        // A command that rose materially faster than the estimate's own probe
        // is a *new demand* (a load step, or the split moving this unit's
        // share), not a refusal of the old one: the plant has not had time to
        // act on it yet, and may still be coasting down towards the previous,
        // lower command. Give it a fresh stall clock, exactly as a command at
        // startup does. Threshold is a rate so it is independent of the tick
        // size; see AUTHORITY_STEP_RATE_W_PER_S for the field failure.
        let rising = commanded - self.prev_commanded;
        self.prev_commanded = commanded;
        if rising > AUTHORITY_STEP_RATE_W_PER_S * dt {
            self.deficit_since = Some(now);
            self.deficit_baseline = delivered;
        }

        // Delivery making progress towards the command means the plant is
        // catching up, not refusing: restart the stall clock. A plant trailing
        // a moving command will keep doing this, so the probe continues; only a
        // delivery that stops moving is evidence of a refusal.
        if delivered > self.deficit_baseline + DELIVERY_PROGRESS_W {
            self.deficit_baseline = delivered;
            self.deficit_since = Some(now);
        }

        let leaning_on_it = commanded >= self.value - PROBE_BAND_W;

        // A silent plant needs a way out. Everything else here can only revise
        // the estimate *down* to what was delivered, and the loop then asks for
        // no more than that, so a device that will not act on what it is asked
        // is never asked for anything it *would* act on. Walk the estimate up a
        // rung at a time until either the plant answers (and the ordinary probe
        // takes over from a real measurement) or the ceiling is reached.
        //
        // Escalating is only ever a *permission* in balance mode - the split
        // still caps each inverter at what the demand needs - so the only place
        // it raises an actual command is the open-loop Go-window charge, which
        // is the case that must not be left asking for a command too small to
        // act on.
        let silent = commanded > AUTHORITY_SILENT_W && delivered <= AUTHORITY_SILENT_W;
        if silent {
            if leaning_on_it && now >= self.reprobe_at {
                self.escalate(now);
            }
        } else {
            // The plant is answering, so the ladder may start again from here.
            self.reprobe_high = self.value;
            self.reprobe_at = now + AUTHORITY_REPROBE_MS;
        }

        if delivered + AUTHORITY_MARGIN_W < commanded {
            let since = *self.deficit_since.get_or_insert(now);
            if now.saturating_sub(since) >= AUTHORITY_CONFIRM_MS {
                self.value = (delivered + AUTHORITY_MARGIN_W).clamp(0.0, self.ceiling);
                self.hold_until = now + AUTHORITY_HOLD_MS;
                // Keep confirming: a further collapse may follow.
                self.deficit_since = Some(now);
                self.deficit_baseline = delivered;
                // A stalled delivery is no evidence for more authority.
                return;
            }
        } else {
            self.deficit_since = None;
            self.deficit_baseline = delivered;
        }

        // `value` may have moved on the escalation above, so re-read it.
        //
        // Two ways to earn authority back. The first is the original: the loop
        // is asking for everything the estimate allows, so it is a good moment
        // to see whether that is still true. The second is what a **primary
        // group** needs — a member's command is only its *share* of the demand,
        // usually well below its own estimate, so leaning alone left a collapsed
        // member starved for good: never asked for the power that would prove it
        // had recovered, so never allowed to recover (2026-11-28: solis2 sat at
        // the 163 W floor for as long as you watched it, meeting every command
        // it was given). Meeting a real command is the demonstration itself.
        let leaning_on_it = commanded >= self.value - PROBE_BAND_W;
        let earning_it =
            delivered >= AUTHORITY_EARN_MIN_W && delivered + AUTHORITY_MARGIN_W >= commanded;
        if (leaning_on_it || earning_it) && now >= self.hold_until {
            self.value = (self.value + AUTHORITY_RELAX_W_PER_S * dt).min(self.ceiling);
        }
    }
}

/// Per-inverter authority estimates in both directions.
#[derive(Clone, Copy, Debug)]
pub struct InverterAuthority {
    discharge: AuthorityLimit,
    charge: AuthorityLimit,
    commanded: f64,
    delivered: f64,
    seen: bool,
}

impl InverterAuthority {
    pub fn new(discharge_ceiling: f64, charge_ceiling: f64) -> Self {
        Self {
            discharge: AuthorityLimit::new(discharge_ceiling),
            charge: AuthorityLimit::new(charge_ceiling),
            commanded: 0.0,
            delivered: 0.0,
            seen: false,
        }
    }

    /// True while this inverter is reporting fresh measurements. A device that
    /// has stopped answering must not be handed demand, however healthy its
    /// last reading looked.
    pub fn available(&self) -> bool {
        self.seen
    }

    pub fn discharge_limit(&self) -> f64 {
        self.discharge.limit()
    }

    pub fn charge_limit(&self) -> f64 {
        self.charge.limit()
    }

    fn observe(&mut self, state: InverterState, now: u64, dt: f64) {
        if !state.fresh || state.asleep {
            // No usable measurement — or a sleeping device, which answers the
            // bus but produces nothing: change nothing rather than collapsing
            // to whatever a stale or absent register happens to read, and mark
            // the unit unseen so the first real measurement after the wake
            // starts the grace window exactly like a start-up does. (A sleep
            // never arrives with a nonzero command — the allocator stops
            // asking before the sleep is requested — so the frozen estimate
            // cannot be an unmet command waiting to look like a refusal.)
            self.seen = false;
            return;
        }

        let alpha = (dt / SMOOTHING_TAU_S).min(1.0);
        if !self.seen {
            self.commanded = state.commanded;
            self.delivered = state.delivered;
            self.seen = true;
            // First usable measurement of this run — or the first after a gap,
            // where the same argument applies because the loops are starting
            // over from whatever the device happens to be doing.
            self.discharge.start_grace(now);
            self.charge.start_grace(now);
        } else {
            self.commanded += alpha * (state.commanded - self.commanded);
            self.delivered += alpha * (state.delivered - self.delivered);
        }

        self.discharge
            .observe(self.commanded.max(0.0), self.delivered.max(0.0), now, dt);
        self.charge.observe(
            (-self.commanded).max(0.0),
            (-self.delivered).max(0.0),
            now,
            dt,
        );
    }
}

/// One inverter's live state: its policy, its learned authority, and the target
/// being slewed towards.
struct InverterSlot {
    policy: InverterPolicy,
    authority: InverterAuthority,
    target: f64,
    soc: f64,
    last_soc: f64,
    absorbing: bool,
    /// Physical power state as last reported by the device (the controller's
    /// read of the driver's power-control register), not a wish.
    asleep: bool,
    /// When this member was first seen awake after a sleep. Its registers
    /// answer long before the bridge produces, so for `SLEEP_BOOT_MARGIN_MS`
    /// after this the rotation treats the unit as still booting.
    wake_seen_at: Option<u64>,
    /// When this member first started being assigned (effectively) nothing;
    /// `None` while it carries load. Drives the sleep grace.
    idle_since: Option<u64>,
    /// What the allocator wants the physical state to be; the controller
    /// reconciles the device (and only the device's own register reading
    /// clears it). Surfaced on the allocation so the dashboard can show a
    /// pending transition.
    desired_sleep: bool,
    /// The last raw delivered-power measurement, even from a sleeping or
    /// stale device. The dark-standby probe reads it directly: the authority
    /// learner's smoothing is far too slow for a 3-minute test window.
    delivered_now: f64,
    /// Whether the most recent observation arrived fresh — reachable on the
    /// bus, as distinct from reporting. A remote-off unit is asleep AND
    /// fresh; a unit that vanished from the bus entirely (2026-11-30 22:21:
    //  solis1 mid-latch-release, every wake write timing out) is asleep but
    /// NOT fresh, and must not be chosen as the probe when a sibling still
    /// answers.
    fresh_now: bool,
    /// PV power (W) from the last observation; NaN when the make has no PV
    /// register.
    solar: f64,
}

impl InverterSlot {
    fn new(policy: InverterPolicy) -> Self {
        let authority = InverterAuthority::new(policy.max_discharge, policy.max_charge);
        // A device that senses SOC starts from a neutral guess rather than
        // "unknown": the floor is a battery safety net, not an availability
        // check, and an unread floor must not block the reserve for the first
        // poll interval.
        let soc = if policy.senses_soc() {
            SOC_UNKNOWN_SEED
        } else {
            f64::NAN
        };

        Self {
            policy,
            authority,
            target: 0.0,
            soc,
            last_soc: soc,
            absorbing: false,
            asleep: false,
            wake_seen_at: None,
            idle_since: None,
            desired_sleep: false,
            delivered_now: 0.0,
            fresh_now: false,
            solar: f64::NAN,
        }
    }

    /// Fresh measurements *and* enough charge to be discharged — and awake: a
    /// sleeping inverter answers the bus but produces nothing, so it must not
    /// be handed demand, a lead turn, or a line of the group authority the
    /// central loop believes it has.
    fn discharge_available(&self) -> bool {
        if !self.authority.available() || self.asleep {
            return false;
        }
        match self.policy.min_soc {
            Some(floor) => self.soc > floor,
            None => true,
        }
    }

    /// Willing and able to absorb surplus right now.
    fn can_absorb_charge(&self) -> bool {
        if !self.policy.absorb_surplus || !self.authority.available() || self.asleep {
            return false;
        }
        match self.policy.max_soc {
            Some(ceiling) => self.soc < ceiling,
            None => true,
        }
    }

    fn set_soc(&mut self, soc: f64) {
        if soc.is_finite() {
            self.soc = soc.clamp(SOC_MIN_PERCENT, SOC_MAX_PERCENT);
        }
    }
}

/// How long the Home Assistant sun feed may go unrefreshed before the
/// allocator stops believing it. The controller's pump polls every 5 min, so
/// this tolerates several missed polls (a Home Assistant restart, a hiccup
/// on the REST API) before the PV window falls back to the computed tier —
/// and it is deliberately finite: a feed frozen at last night's values must
/// not hold the PV unit asleep through a sunrise.
const SUN_FEED_MAX_AGE_MS: u64 = 20 * 60 * 1_000;

/// What Home Assistant's `sun.sun` said at the instant the controller last
/// heard it. `next_rising`/`next_setting` are the two "next" instants HA
/// publishes (always in the future at read time); the pair's *ordering* at
/// the decision instant says whether the sun is currently up — before a
/// sunrise, `rising < setting`; between sunrise and sunset, the setting
/// comes first — which is exactly why no day-pairing arithmetic (or
/// timezone, or DST) is needed anywhere in this path.
#[derive(Clone, Copy, Debug)]
struct SunFeed {
    next_rising_ms: u64,
    next_setting_ms: u64,
    seen_ms: u64,
}

/// The effective PV sun window as the dashboard sees it: which tier answered
/// the question this tick, and with which instants.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct SunWatch {
    /// `"ha"` — Home Assistant's `sun.sun`; `"computed"` — the sunrise
    /// equation from `MR_PV_SUN_LAT/LON`; never a value when neither tier
    /// answered (then the window is fail-safe-open and `Allocation::sun_watch`
    /// is `null`).
    ///
    /// `Cow`, not `&'static str`: the server fills a `'static` literal (which
    /// coerces in), and `Cow` is the wire type that also `Deserialize`s on the
    /// client.
    pub source: Cow<'static, str>,
    pub next_rising_ms: u64,
    pub next_setting_ms: u64,
}

/// Today's sunrise/sunset (UTC epoch ms) for a site, by the standard
/// sunrise-equation approximation (Wikipedia / NOAA): ~1–2 min accuracy at
/// mid-latitudes, far inside `pv_sun_margin_ms`. The inputs are a
/// Julian-day transform and trig — no clock, no timezone, no DST anywhere:
/// the window's *instants* are what matter, and epoch ms is the only clock
/// the plant runs on.
///
/// Polar edges, handled explicitly because silence would be a bug:
/// sun never rises → `Some((0, 0))`, a window that is never open (no
/// harvest to protect, sleep allowed); sun never sets → the window simply
/// contains the instant that asked (± a day) — there is no horizon crossing
/// to name, and containing `now` is the only contract `pv_watch` relies on.
pub(crate) fn sun_events(lat_deg: f64, lon_deg: f64, now_ms: u64) -> Option<(u64, u64)> {
    const DAY_MS: f64 = 86_400_000.0;
    const JD_UNIX_EPOCH: f64 = 2_440_587.5;
    const JD_J2000: f64 = 2_451_545.0;
    // Observer's-horizon depression for a sunrise/sunset limb contact:
    // 0.833° = atmospheric refraction (~34') + the sun's apparent radius (~16').
    const HORIZON_DEG: f64 = -0.833;

    let jd = now_ms as f64 / DAY_MS + JD_UNIX_EPOCH;
    // Days since J2000 counted to the solar noon nearest `now` — one day's
    // drift at midnight is harmless: the returned pair still brackets the
    // only daylight interval any single `now` can belong to.
    let n = (jd - JD_J2000 + 0.0008).round();
    // East-positive longitude: the sun crosses the meridian *earlier* the
    // further east you stand (15.6°E ⇒ solar noon ≈ 10:57Z, not 13:02Z — the
    // sign here was caught by the polar-day leg of the almanac test, where
    // a window centred on the wrong noon stops covering the midnight hours).
    let j_star = n - lon_deg / 360.0;
    // Mean anomaly and the equation-of-centre correction: the classic form
    // states these in *degrees* with degree-scaled coefficients, so the
    // radians conversion happens exactly once, after the ecliptic longitude.
    let m_deg = 357.5291 + 0.98560028 * j_star;
    let m = m_deg.to_radians();
    let c_deg = 1.9148 * m.sin() + 0.0200 * (2.0 * m).sin() + 0.0003 * (3.0 * m).sin();
    // 180° = mean-longitude offset, 102.9372° = perihelion longitude.
    let lambda = (m_deg + c_deg + 180.0 + 102.9372).to_radians();
    let j_transit = JD_J2000 + j_star + 0.0053 * m.sin() - 0.0069 * (2.0 * lambda).sin();
    let decl = (lambda.sin() * 23.44_f64.to_radians().sin()).asin();
    let lat = lat_deg.to_radians();
    let cos_w0 =
        (HORIZON_DEG.to_radians().sin() - lat.sin() * decl.sin()) / (lat.cos() * decl.cos());
    if cos_w0 > 1.0 {
        return Some((0, 0)); // polar night
    }
    // Midnight sun: there is no horizon crossing to report, and any pair
    // anchored to a transit is a fiction that the day-snap above can place
    // off by a day at the wrong hour. The only promise pv_watch relies on
    // is that each `now` falls inside its own window — so return exactly
    // that: a window containing the instant that asked, ± a full day.
    if cos_w0 < -1.0 {
        let asked = now_ms as f64;
        return Some((
            (asked - DAY_MS).max(0.0) as u64,
            (asked + DAY_MS).max(0.0) as u64,
        ));
    }
    let w0 = cos_w0.acos();
    let rise = (j_transit - w0 / std::f64::consts::TAU - JD_UNIX_EPOCH) * DAY_MS;
    let set = (j_transit + w0 / std::f64::consts::TAU - JD_UNIX_EPOCH) * DAY_MS;
    Some((rise.max(0.0) as u64, set.max(0.0) as u64))
}

/// The allocator: decides who supplies or absorbs what, and learns what each
/// inverter can actually deliver.
pub struct Allocator {
    cfg: AllocatorConfig,
    inverters: Vec<InverterSlot>,
    engaged: bool,
    wake_since: Option<u64>,
    release_since: Option<u64>,
    /// Index into `inverters` of the primary-group member that leads the
    /// current `lead_rotate_ms` period. Recomputed on every `split`, so the
    /// rotation follows the clock and not the process: a restart mid-period
    /// hands the demand back to the same unit that was leading.
    lead: usize,
    /// Whether the last planning tick ran in the charge (Go-window) regime.
    /// The standby policy reads it: the night charge never sleeps anything.
    charging: bool,
    /// Set while battery-refusal **dark standby** is in force: some sleep-capable
    /// primary's authority collapsed and stayed collapsed, so the plant sleeps
    /// even the lead and only a scheduled probe tests whether that is still
    /// true. The value is the instant it began, which anchors the probe clock.
    dark_standby: Option<u64>,
    /// When *every* sleep-capable primary was first seen collapsed together;
    /// `DARK_STANDBY_CONFIRM_MS` of this enters dark standby.
    collapse_since: Option<u64>,
    /// Which probe window we are inside (`(now - dark_since) / probe period`),
    /// so the probe's evidence resets when a new window opens.
    probe_window: u64,
    /// When the probe unit first held a battery answer, for the sustain test.
    probe_ok_since: Option<u64>,
    /// Demand the last `split_*` call could not cover.
    unmet: f64,
    /// Home Assistant's last sun reading, fed by the controller's pump. A
    /// stale or absent feed falls through in [`Allocator::pv_watch`].
    sun_feed: Option<SunFeed>,
    /// The sun window's verdict at the last `update_standby`: must the PV
    /// unit be warm right now? Recomputed every tick (both `split` and
    /// `split_charge` route through `update_standby`).
    pv_warm: bool,
    /// Which tier answered that verdict, for the dashboard (`Allocation`).
    sun_watch: Option<SunWatch>,
    /// The charge-side **grid-import governor**'s current charge allowance, as
    /// a fraction of the full AC-capped night-charge desire (`0.0`..`1.0`).
    /// `1.0` = charge at full rate; the governor walks it down while the
    /// measured grid power is over `MR_MAX_GRID_IMPORT` and back up when
    /// headroom returns. Held (never integrated) on a stale meter, and reset
    /// to `1.0` on every charge-regime entry.
    charge_import_headroom: f64,
}

impl Allocator {
    pub fn new(mut cfg: AllocatorConfig) -> Self {
        assert!(
            !cfg.inverters.is_empty(),
            "the plant must have at least one inverter"
        );

        // A plant with no primary group would put nobody on line for a
        // discharge demand: the grid would sit off target while the allocator
        // waited for a reserve that is gated on `engaged`, which nothing can
        // set. Promote the first entry — that is what the positional rule this
        // flag replaced used to guarantee.
        if !cfg.inverters.iter().any(|policy| policy.primary) {
            cfg.inverters[0].primary = true;
        }

        Self {
            inverters: cfg
                .inverters
                .iter()
                .cloned()
                .map(InverterSlot::new)
                .collect(),
            lead: cfg
                .inverters
                .iter()
                .position(|policy| policy.primary)
                .unwrap_or(0),
            cfg,
            engaged: false,
            wake_since: None,
            release_since: None,
            charging: false,
            dark_standby: None,
            collapse_since: None,
            probe_window: 0,
            probe_ok_since: None,
            unmet: 0.0,
            // No feed, no answer yet: the failsafe is "the window is open",
            // which keeps the PV unit warm until a real source says otherwise.
            sun_feed: None,
            pv_warm: true,
            sun_watch: None,
            // The night charge always starts at full rate; the governor trims
            // it only once the measured grid power climbs toward the cap.
            charge_import_headroom: 1.0,
        }
    }

    /// The plant's policies, in priority order.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn policies(&self) -> &[InverterPolicy] {
        &self.cfg.inverters
    }

    pub fn engaged(&self) -> bool {
        self.engaged
    }

    /// State of charge (%) of the first usable reserve inverter, for telemetry.
    pub fn reserve_soc(&self) -> f64 {
        self.inverters
            .iter()
            .filter(|slot| !slot.policy.primary)
            .map(|slot| slot.soc)
            .find(|soc| soc.is_finite())
            .unwrap_or(0.0)
    }

    /// True while the reserve may be used at all: at least one inverter in it
    /// is reporting fresh measurements and is above its own floor.
    pub fn reserve_available(&self) -> bool {
        self.inverters
            .iter()
            .filter(|slot| !slot.policy.primary)
            .any(InverterSlot::discharge_available)
    }

    /// Whether this plant has a reserve group at all.
    fn has_reserve(&self) -> bool {
        self.inverters.iter().any(|slot| !slot.policy.primary)
    }

    /// What the primary group can be asked for between them (W). With one
    /// member this is exactly the old single-primary limit. Sleepers count as
    /// zero: they answer the bus but produce nothing, and the wake test in
    /// `update_reserve` comparing `needed` against this figure must therefore
    /// see the group shrink while a member is asleep — the honest signal that
    /// the reserve may be needed.
    fn primary_discharge_limit(&self) -> f64 {
        self.inverters
            .iter()
            .filter(|slot| slot.policy.primary && !slot.asleep)
            .map(|slot| self.slot_discharge_limit(slot))
            .sum()
    }

    /// Pick the period's lead from the primary group and cache it. The role
    /// walks the group on the epoch clock (`now_ms()` is Unix time, so with a
    /// one-hour period the swap lands on the top of the hour and each member
    /// leads every second hour), which is what spreads the wear now that only
    /// one group member runs below its authority.
    ///
    /// The parity is computed on the **full group**, not the reporting pool:
    /// if it were `now % pool.len()` instead, a member merely *waking* would
    /// renumber everyone and could hand the lead to the new arrival mid-period
    /// — while it is still booting. With full-group parity a mid-period change
    /// in the pool can only mean the parity's member is unavailable, and then
    /// the current lead keeps going. The pool still applies twice: sleepers and
    /// units inside `SLEEP_BOOT_MARGIN_MS` of their wake are not candidates
    /// (they answer the bus long before they produce), and when the parity's
    /// member is excluded the fallback is the old positional pick, which
    /// prefers a working member over a missing one.
    fn rotate_lead(&mut self, now: u64) {
        if self.cfg.lead_rotate_ms == 0 {
            // No rotation: pin the lead to the first reporting member.
            let group: Vec<usize> = (0..self.inverters.len())
                .filter(|index| self.inverters[*index].policy.primary)
                .collect();
            let pool = self.candidate_pool(&group, now);
            if let Some(&first) = pool.first() {
                self.lead = first;
            }
            return;
        }
        let group: Vec<usize> = (0..self.inverters.len())
            .filter(|index| self.inverters[*index].policy.primary)
            .collect();
        if group.is_empty() {
            return;
        }
        let pool = self.candidate_pool(&group, now);
        if pool.is_empty() {
            // Nothing usable is reporting; the lead stays wherever it was —
            // a measurement blackout must not scatter the role.
            return;
        }
        let epoch = now / self.cfg.lead_rotate_ms;
        let parity = (epoch % group.len() as u64) as usize;
        let wanted = group[parity];
        if pool.contains(&wanted) {
            self.lead = wanted;
        } else {
            self.lead = pool[(epoch as usize) % pool.len()];
        }
    }

    /// The members of `group` the rotation may choose right now: reporting,
    /// above their floor, awake, and outside their boot window. Falls back to
    /// the whole group only when nothing qualifies, so a blackout cannot
    /// strand the role on nobody.
    fn candidate_pool(&self, group: &[usize], now: u64) -> Vec<usize> {
        let booting = |index: usize| {
            self.inverters[index]
                .wake_seen_at
                .is_some_and(|woke| now.saturating_sub(woke) < SLEEP_BOOT_MARGIN_MS)
        };
        let pool: Vec<usize> = group
            .iter()
            .copied()
            .filter(|index| self.inverters[*index].discharge_available() && !booting(*index))
            .collect();
        if pool.is_empty() {
            // Nothing dependable is reporting. Under dark standby everybody
            // IS asleep, and the fallback still has to tell a reachable
            // sleeper (whose wake writes land — it can be the probe) from a
            // bridge that left the bus entirely; routing the probe to the
            // unreachable one strands the plant dark with nobody testing
            // the bank (2026-11-30 22:21).
            let reachable: Vec<usize> = group
                .iter()
                .copied()
                .filter(|index| self.inverters[*index].fresh_now)
                .collect();
            if reachable.is_empty() {
                group.to_vec()
            } else {
                reachable
            }
        } else {
            pool
        }
    }

    /// The sleep-capable members of the primary group — everything dark
    /// standby can put to bed, and the set whose combined refusal proves the
    /// bank itself is out rather than one line being down. A `pv` member is
    /// deliberately **still in this set**: dark standby may only bed it while
    /// the sun window is closed (night), and the window wake pins its wish
    /// to awake *even under the latch* — so at sunrise the PV unit is the
    /// awake member whose `solar` reading the exit reads, which is what
    /// makes the exit reachable at all (a sleeper reports no sun).
    fn sleep_capable(&self) -> Vec<usize> {
        (0..self.inverters.len())
            .filter(|index| {
                self.inverters[*index].policy.primary
                    && self.inverters[*index].policy.sleep_standby
            })
            .collect()
    }

    /// What `slot` may actually be handed for discharge this tick: its
    /// learned authority, except that while the dark latch holds, a
    /// sleep-capable primary gets only **probe scale**. The authority a
    /// sleeping unit carries is either frozen at its pre-dark value
    /// (sleepers are not observed) or climbing back up the re-probe ladder
    /// toward its full rating (a ladder's whole job is to re-find capacity
    /// on a silent plant) — and either one is a command an empty battery
    /// should never be given: 2026-11-30 22:16, a probe whose bank
    /// sag-answered released the latch and the plant drove 2970 W into the
    /// sag (nudge 913 W) before the BMS cut it again.
    fn slot_discharge_limit(&self, slot: &InverterSlot) -> f64 {
        let limit = slot.authority.discharge_limit();
        if self.dark_standby.is_some() && slot.policy.primary && slot.policy.sleep_standby {
            limit.min(DARK_PROBE_CAP_W)
        } else {
            limit
        }
    }

    /// Whether the periodic probe of a dark plant is open right now: one
    /// window per `dark_standby_probe_ms`, starting one period after the
    /// dark instant (the collapse that got us here is itself a measurement —
    /// the first re-test earns its wait).
    fn probe_open(&self, now: u64) -> bool {
        let Some(since) = self.dark_standby else {
            return false;
        };
        let period = self.cfg.dark_standby_probe_ms;
        if period == 0 {
            return false;
        }
        let elapsed = now.saturating_sub(since);
        let k = elapsed / period;
        k >= 1 && elapsed - k * period < DARK_STANDBY_PROBE_HOLD_MS
    }

    /// Leave dark standby, waking everything through the ordinary wish path.
    fn leave_dark(&mut self, why: &str) {
        tracing::info!(reason = why, "dark standby over — waking the primaries");
        self.dark_standby = None;
        self.collapse_since = None;
        self.probe_window = 0;
        self.probe_ok_since = None;
    }

    /// The battery-refusal state machine. Entry needs **positive proof of
    /// refusal**: at least one sleep-capable primary measured fresh, awake,
    /// and (almost) zero delivered watts while `needed` is still asking it
    /// for power, and every other sleep-capable member already off or
    /// measured refusing too (shared bank — one witness proves the refusal
    /// for the sleepers, which is what lets the latch re-form around a
    /// sibling the bus cannot even reach). Nothing being absorbed (no sun
    /// on awake members' PV inputs), not the charge regime, all of it
    /// sustained past `DARK_STANDBY_CONFIRM_MS`. A measurement brownout is
    /// deliberately not refusal: a witness needs fresh data, and a probe
    /// whose unit goes stale leaves immediately — a warm plant is the safe
    /// error.
    ///
    /// Once dark, the latch holds on its own schedule. It ends for: the
    /// charge window (the night must find every bank ready to take its
    /// share), the probe measuring the battery answer (`delivered_now`, not
    /// the smoothed authority — the test window is minutes and the smoother
    /// is minutes too), sun appearing on a woken unit, or the probe going
    /// blind. Between probes nothing wakes: the whole point is that a dead
    /// bank needs no warm bridges.
    fn tick_dark_standby(&mut self, now: u64, needed: f64) {
        let sleepers = self.sleep_capable();
        if let Some(since) = self.dark_standby {
            let period = self.cfg.dark_standby_probe_ms.max(1);
            let elapsed = now.saturating_sub(since);
            let window = elapsed / period;
            if window != self.probe_window {
                self.probe_window = window;
                self.probe_ok_since = None;
            }
            let probe_open = self.probe_open(now);
            let answering = probe_open
                && sleepers.iter().any(|index| {
                    let slot = &self.inverters[*index];
                    !slot.asleep && slot.delivered_now >= DARK_STANDBY_RECOVER_W
                });
            if probe_open {
                self.probe_ok_since = if answering {
                    Some(self.probe_ok_since.unwrap_or(now))
                } else {
                    None
                };
            }
            let sun = sleepers.iter().any(|index| {
                let slot = &self.inverters[*index];
                !slot.asleep && slot.solar >= DARK_STANDBY_SUN_W
            });
            let answered = self
                .probe_ok_since
                .is_some_and(|ok| now.saturating_sub(ok) >= DARK_STANDBY_ANSWER_MS);
            let blind = probe_open
                && sleepers.iter().any(|index| {
                    let slot = &self.inverters[*index];
                    !slot.asleep && !slot.authority.available()
                });
            if self.charging {
                self.leave_dark("the charge window opened");
            } else if answered {
                self.leave_dark("the probe measured the battery answering");
            } else if sun {
                self.leave_dark("the sun is out — a dark bridge cannot charge from it");
            } else if blind {
                self.leave_dark("the probing unit's measurements went stale — refusal unproven");
            }
            return;
        }

        if self.cfg.dark_standby_probe_ms == 0 || sleepers.is_empty() || self.charging {
            self.collapse_since = None;
            return;
        }
        // Both Solises share ONE bank (one BMS, one CAN stream), so an awake
        // member measured refusing is evidence for the sleeping ones too —
        // and a sleeping member the bus cannot even reach (the 22:21 shape:
        // solis1 vanished from the stats bus while the latch was off, so the
        // "everything awake and measured" entry could never re-form and the
        // punching lead stayed warm indefinitely) needs no measurement to
        // justify leaving it off. Entry therefore asks for: at least one
        // WITNESS measured refusing this minute, and every other member
        // either already off or refusing too.
        let mut witness = false;
        let all_refuse = sleepers.iter().all(|index| {
            let slot = &self.inverters[*index];
            if slot.asleep {
                true
            } else if slot.authority.available()
                && slot.delivered_now.abs() <= DARK_STANDBY_RECOVER_W
                // No PV to lose. NaN (a make with no PV register) reads as
                // "no sun": only a *measured* sun forbids the dark.
                && (!slot.solar.is_finite() || slot.solar < DARK_STANDBY_SUN_W)
            {
                witness = true;
                true
            } else if !slot.fresh_now {
                // Unreachable on the bus: it can neither witness refusal nor
                // contradict it, and it is already contributing zero to the
                // limits. This is also the post-restart shape — solis1
                // vanished from the stats bus mid-latch and the relay then
                // restarted with 43007 never read, so the driver defaulted
                // it AWAKE; a bridge that answers nobody must not hold the
                // plant warm merely because its true state is unknown. No
                // write storm follows: sleep_loop only writes when the
                // register's last-known value differs from the wish, and an
                // unreachable unit's wish stays false.
                true
            } else {
                false
            }
        });
        let demanding = needed >= DARK_STANDBY_NEED_W;
        if all_refuse && witness && demanding {
            let since = *self.collapse_since.get_or_insert(now);
            if now.saturating_sub(since) >= DARK_STANDBY_CONFIRM_MS {
                self.dark_standby = Some(now);
                self.probe_window = 0;
                self.probe_ok_since = None;
                tracing::info!(
                    probe_period_ms = self.cfg.dark_standby_probe_ms,
                    needed_w = needed,
                    "battery refusing across the whole primary group — dark standby, sleeping every bridge"
                );
            }
        } else {
            self.collapse_since = None;
        }
    }

    /// True if the full-group rotation parity puts `index` in the lead at any
    /// epoch boundary within `horizon` ms of `now` — including this one.
    /// Predicted on the whole group, never the reporting pool: the wake
    /// decision must not depend on the availability of the very member it is
    /// trying to get ready.
    fn leads_within(&self, index: usize, now: u64, horizon: u64) -> bool {
        let period = self.cfg.lead_rotate_ms;
        if period == 0 {
            // No rotation: this member leads exactly when it already does,
            // and the sleep rules exempt the lead directly.
            return false;
        }
        let group: Vec<usize> = (0..self.inverters.len())
            .filter(|i| self.inverters[*i].policy.primary)
            .collect();
        let Some(pos) = group.iter().position(|i| *i == index) else {
            return false;
        };
        let n = group.len() as u64;
        let k0 = now / period;
        let k1 = now.saturating_add(horizon) / period;
        (k0..=k1).any(|k| (k % n) as usize == pos)
    }

    /// Must the PV-connected unit be warm right now, and which source says
    /// so — the fallback ladder for the whole plant, and the only place the
    /// ladder lives. The tiers are strict: the absence of a better source
    /// falls through to the next, and the absence of *every* source is the
    /// safe answer **warm** — a sleep decision is never made on no sun
    /// information at all (plants with neither HA nor a written-down site
    /// location behave exactly like the pre-window build: the PV unit never
    /// sleeps).
    ///
    /// 1. **Home Assistant `sun.sun`**, fresh within `SUN_FEED_MAX_AGE_MS`.
    ///    HA publishes the *next* rising and the *next* setting — always both
    ///    in the future at read time — so at the decision instant
    ///    `next_setting < next_rising` means the sun is currently **up**
    ///    (setting is the next event) and otherwise the next event is the
    ///    rise. Warm = up, or within `pv_sun_margin_ms` of that coming
    ///    sunrise. No day-pairing arithmetic is needed for that — which is
    ///    exactly why no timezone or DST can corrupt this path either. The
    ///    dusk side needs no padding in this tier: HA flips the pair at the
    ///    event, and the evening sleep is dominated by
    ///    `standby_sleep_after_ms` of genuine idleness anyway.
    /// 2. **Computed from `pv_solar_location`** ([`sun_events`]): pure
    ///    astronomy, no service involved — MR stays capable on its own. The
    ///    margin applies on **both** sides here, since a computed window has
    ///    no event flip to lean on.
    /// 3. Neither → the window is fail-safe **open**.
    fn pv_watch(&self, now: u64) -> (bool, Option<SunWatch>) {
        let margin = self.cfg.pv_sun_margin_ms;
        if let Some(feed) = self.sun_feed {
            if now.saturating_sub(feed.seen_ms) <= SUN_FEED_MAX_AGE_MS {
                let up_now = feed.next_setting_ms < feed.next_rising_ms;
                let warm = up_now || feed.next_rising_ms <= now.saturating_add(margin);
                return (
                    warm,
                    Some(SunWatch {
                        source: Cow::Borrowed("ha"),
                        next_rising_ms: feed.next_rising_ms,
                        next_setting_ms: feed.next_setting_ms,
                    }),
                );
            }
        }
        if let Some((lat, lon)) = self.cfg.pv_solar_location {
            if let Some((rise, set)) = sun_events(lat, lon, now) {
                // The polar-night sentinel (0, 0) lands in no `now` here:
                // a window that closed in 1970 is closed.
                let warm =
                    now.saturating_add(margin) >= rise && now <= set.saturating_add(margin);
                return (
                    warm,
                    Some(SunWatch {
                        source: Cow::Borrowed("computed"),
                        next_rising_ms: rise,
                        next_setting_ms: set,
                    }),
                );
            }
        }
        (true, None)
    }

    /// Hand the allocator Home Assistant's `sun.sun` instants — the
    /// controller's pump calls this on every successful read. It is *not*
    /// cleared on a failed read: an aging feed simply passes
    /// `SUN_FEED_MAX_AGE_MS` and the ladder falls through on its own, so a
    /// Home Assistant that is down for the evening cannot even flicker the
    /// PV unit's sleep decision while the computed tier is healthy.
    pub fn set_sun_feed(&mut self, next_rising_ms: u64, next_setting_ms: u64, seen_ms: u64) {
        self.sun_feed = Some(SunFeed {
            next_rising_ms,
            next_setting_ms,
            seen_ms,
        });
    }

    /// The standby-sleep policy: decide what the **physical** power state of
    /// every `sleep_standby` group member should be. The allocator only
    /// states the wish — writing the driver's power-control register is the
    /// controller's job — and the wish is cleared only by the device's own
    /// register reading back, so a refused or lost write retries instead of
    /// being believed.
    ///
    /// Sleep is offered only where it is safe and actually worth it:
    ///
    /// * **not the lead and not due to be**: the unit's next scheduled lead
    ///   start must be further off than `sleep_after + wake_before + boot
    ///   margin`, so nothing ever sleeps when the clock is about to ask it
    ///   for the house;
    /// * **the plant calm**: balance mode, and no reserve engaged or waking —
    ///   when the plant is leaning on its authority the standing member is
    ///   the second hand and stays warm;
    /// * **actually idle**: assigned (effectively) nothing, sustained past
    ///   `standby_sleep_after_ms` — an overflow share clears the clock the
    ///   moment load demands it;
    /// * **not the last one up**: another group member remains reporting.
    ///
    /// And wake is demanded early: charge regime, reserve activity, an own
    /// lead turn approaching, no other member reporting, or simply holding
    /// the lead each wake a sleeper at once. The wake is a register write
    /// whose physical effect (resume Generating) takes a minute — that is
    /// exactly why every rule above keeps `SLEEP_BOOT_MARGIN_MS` plus
    /// `standby_wake_before_ms` in hand.
    ///
    /// One member is exempt while the sun window is open: a unit with the PV
    /// array on its input ([`InverterPolicy::pv`]) is not a sleep candidate
    /// between dawn-minus-margin and dusk-plus-margin under either policy
    /// (remote-off would discard its harvest — 2026-12-02, see the field's
    /// doc); at night it re-joins the ordinary rules, the wake-before-dawn
    /// included. [`Allocator::pv_watch`] is the window's source of truth.
    fn update_standby(&mut self, now: u64, needed: f64) {
        // The sun window is recomputed every tick: the PV exemption below and
        // the dashboard's `Allocation::sun_watch` both read it.
        let (warm, watch) = self.pv_watch(now);
        self.pv_warm = warm;
        self.sun_watch = watch;

        // The dark latch decides before any per-slot wish is computed, so a
        // charge window or an answering probe flips every wish on the same
        // tick it is noticed.
        self.tick_dark_standby(now, needed);
        let dark = self.dark_standby.is_some();
        let probe_open = self.probe_open(now);
        for index in 0..self.inverters.len() {
            if !self.inverters[index].policy.sleep_standby {
                continue;
            }
            if self.inverters[index].policy.pv && self.pv_warm {
                // The sun-window exemption (see InverterPolicy::pv and the doc
                // above): the wish is pinned to awake, never merely skipped —
                // if the plant restarted over a remote-off that survived from
                // an older config, `sleep_loop` reads this false and writes
                // the wake value, so the window also *repairs* the physical
                // state before first light. At night (`!pv_warm`) a PV member
                // is an ordinary sleep candidate: nothing is harvested in the
                // dark, and the idle draw is worth reclaiming.
                self.inverters[index].desired_sleep = false;
                continue;
            }
            let idle_now = self.inverters[index].target.abs() < STANDBY_IDLE_W;
            self.inverters[index].idle_since = if idle_now {
                Some(self.inverters[index].idle_since.unwrap_or(now))
            } else {
                None
            };

            let wake_margin = self.cfg.standby_wake_before_ms + SLEEP_BOOT_MARGIN_MS;
            let due_soon = self.leads_within(index, now, wake_margin);
            let other_up = (0..self.inverters.len()).any(|i| {
                i != index
                    && self.inverters[i].policy.primary
                    && !self.inverters[i].asleep
                    && self.inverters[i].authority.available()
            });
            // An asleep member the relay cannot reach at all (wake writes
            // timing out — the 22:21 shape: solis1 vanished from the stats
            // bus while dark standby was off) must not hold the rest of the
            // plant warm. Its unavailability already keeps it out of the
            // limits and the fill, so it is not the reason the reserve is
            // engaged; waking the bridges that CAN serve load merely to
            // babysit a bridge that answers nobody is pure loss.
            //
            // Reachability is what the BUS says (`fresh_now`), never
            // `authority.available()`: `observe` deliberately marks every
            // sleeper unseen — that is how its watts leave the group limits —
            // so a guard written against availability could never let a
            // sleeper's wake overrides fire at all, reachable or not. That
            // was the 2026-12-01 evening fault: solis2 slept from 05:40 while
            // demand ran past the awake group's authority, the reserve fired
            // and flapped, and the plant pinned at lead + Solax importing a
            // kilowatt the standing 3.6 kW unit sitting next to it could
            // have carried — the `engaged || waking` wake never arrived
            // because a sleeper is, by construction, never `available`.
            let unreachable_sleeper =
                self.inverters[index].asleep && !self.inverters[index].fresh_now;
            let engaged = self.engaged && !unreachable_sleeper;
            let waking = self.wake_since.is_some() && !unreachable_sleeper;

            let desired = if dark {
                // Dark standby sleeps everything it can — including the lead,
                // which the ordinary rules exempt, and the last one up, whose
                // wake-ness the ordinary rules demand. The group-wide
                // collapse already proved none of them can help; only the
                // scheduled probe stays up, and it is the rotation-parity
                // unit, so the probes alternate along with the shifts.
                // Two exemptions, both learned at 22:21: an UNREACHABLE
                // sleeper keeps its sleep (waking it could not be confirmed,
                // and `sleep_loop` re-issues an unverifiable wish every
                // tick — the write-retry storm that choked the stats lane),
                // and so never receives the probe; a reachable sleeper does
                // get woken for its window.
                let slot = &self.inverters[index];
                let probed = probe_open && index == self.lead && slot.fresh_now;
                if slot.asleep && !probed {
                    true
                } else if !slot.fresh_now {
                    false
                } else {
                    !probed
                }
            } else if self.inverters[index].asleep {
                // Any of these overrides a sleep already issued or in force.
                !(self.charging || engaged || waking || due_soon || !other_up)
            } else {
                let idle_ok = self.inverters[index].idle_since.is_some_and(|since| {
                    now.saturating_sub(since) >= self.cfg.standby_sleep_after_ms
                });
                let calm = !self.charging && !self.engaged && self.wake_since.is_none();
                let far =
                    !self.leads_within(index, now, wake_margin + self.cfg.standby_sleep_after_ms);
                idle_ok && calm && far && other_up && self.lead != index
            };
            self.inverters[index].desired_sleep = desired;
        }
    }

    /// The order the water-fill walks: the period's lead first, then the
    /// primary group's other members in list order, then the reserve group in
    /// list order. Discharge and charge both use it, so "one inverter before
    /// two" holds in both directions.
    fn fill_order(&self) -> Vec<usize> {
        let mut order = vec![self.lead];
        order.extend(
            (0..self.inverters.len())
                .filter(|index| *index != self.lead && self.inverters[*index].policy.primary),
        );
        order.extend(
            (0..self.inverters.len()).filter(|index| !self.inverters[*index].policy.primary),
        );
        order
    }

    /// Learn from the last tick's commands and measurements. `states` is in
    /// priority order; a missing entry is treated as "not reporting".
    pub fn observe(&mut self, states: &[InverterState], now: u64, dt: f64) {
        for (index, slot) in self.inverters.iter_mut().enumerate() {
            let state = states.get(index).copied().unwrap_or_default();
            // Raw last measurements, kept current whatever the authority
            // observer makes of them (dark standby's probe needs the reading
            // itself, not the smoothed estimate).
            slot.delivered_now = state.delivered;
            slot.fresh_now = state.fresh;
            slot.solar = state.solar;
            // The wake instant matters on its own: a device that has just
            // come back answers the bus a full minute before it produces, so
            // the rotation must not hand it the lead inside that boot window
            // (see `booting`).
            if slot.asleep && !state.asleep {
                slot.wake_seen_at = Some(now);
            }
            slot.asleep = state.asleep;
            slot.set_soc(state.soc);
            slot.authority.observe(state, now, dt);
            if slot.soc.is_finite() {
                slot.last_soc = slot.soc;
            }
        }
    }

    /// Authority of the actuator set the allocator would actually use: the
    /// primary always, the reserve only where it is genuinely usable. The
    /// central PID's output clamp is set from this, so it can never ask for
    /// more than the actuators on line can deliver.
    ///
    /// Charge authority is the sum of every inverter that will absorb surplus,
    /// which is what lets the loop keep asking after the main bank has filled
    /// up: the remainder is picked up further down the priority list.
    pub fn limits(&self) -> ActuatorLimits {
        let discharge: f64 = self
            .inverters
            .iter()
            .filter(|slot| {
                (slot.policy.primary && !slot.asleep)
                    || (self.engaged && slot.discharge_available())
            })
            .map(|slot| self.slot_discharge_limit(slot))
            .sum();

        let charge: f64 = self
            .inverters
            .iter()
            .filter(|slot| slot.can_absorb_charge())
            .map(|slot| slot.authority.charge_limit())
            .sum();

        // The AC breaker cap (MR_MAX_AC_POWER): neither direction may *ask* for
        // more than the shared AC circuit can carry. Clamping here rather than
        // only trimming the targets is deliberate — the central PID's output
        // clamp is set from these numbers, so an unclamped limit would let it
        // command past the breaker, the plant could not follow, and the
        // authority learner would read the shortfall as the battery refusing
        // power and collapse the estimate (the documented failure mode).
        let cap = self.cfg.max_ac_power;
        let (discharge, charge) = if cap > 0.0 {
            (discharge.min(cap), charge.min(cap))
        } else {
            (discharge, charge)
        };

        // The grid-import cap (MR_MAX_GRID_IMPORT): the *charge* direction
        // (pulling from the grid) is clamped to its own ceiling, independent
        // of the AC breaker's export allowance. Only `charge` is touched —
        // `discharge` (export) keeps answering to `max_ac_power` alone.
        let import_cap = self.cfg.max_grid_import;
        let charge = if import_cap > 0.0 {
            charge.min(import_cap)
        } else {
            charge
        };

        ActuatorLimits { discharge, charge }
    }

    /// Decide whether the reserve is needed, from the previous tick's outcome.
    ///
    /// The test is physical rather than structural: the loop is asking for
    /// everything the primary group has to give (`needed` sits at the group's
    /// limit) and the grid is still off target by more than the deadband plus
    /// the wake threshold, sustained. Both halves are needed: the error alone
    /// would fire on any plant transient, and the demand alone would fire on
    /// every load the group is about to cover anyway.
    pub fn update_reserve(&mut self, error: f64, needed: f64, now: u64) {
        if !self.has_reserve() || !self.reserve_available() {
            self.engaged = false;
            self.wake_since = None;
            self.release_since = None;
            return;
        }

        let group_limit = self.primary_discharge_limit();

        if self.engaged {
            if needed < group_limit - self.cfg.release_margin_w {
                let since = *self.release_since.get_or_insert(now);
                if now.saturating_sub(since) >= self.cfg.release_delay_ms {
                    self.engaged = false;
                    self.release_since = None;
                }
            } else {
                self.release_since = None;
            }
            return;
        }

        let at_primary_limit = needed >= group_limit - NEAR_LIMIT_W;
        let wants_reserve = at_primary_limit && error > self.cfg.wake_error_w;
        if wants_reserve {
            let since = *self.wake_since.get_or_insert(now);
            if now.saturating_sub(since) >= self.cfg.wake_delay_ms {
                self.engaged = true;
                self.wake_since = None;
            }
        } else {
            self.wake_since = None;
        }
    }

    fn state(&self, charging: bool) -> ReserveState {
        if charging {
            return ReserveState::Charging;
        }
        // A plant with no reserve has nothing to report but "the primary group
        // has it"; a reserve that is at its floor or not answering is a
        // different situation and is worth flagging.
        if !self.has_reserve() {
            return ReserveState::PrimaryOnly;
        }
        if !self.reserve_available() {
            return ReserveState::SocFloor;
        }
        if self.engaged {
            return ReserveState::Reserve;
        }
        if self.wake_since.is_some() {
            return ReserveState::Waking;
        }
        ReserveState::PrimaryOnly
    }

    /// Allocate a demand that the central loop has already bounded by
    /// [`Allocator::limits`]. `now` is the epoch clock (`now_ms()`), used to
    /// rotate the primary group's lead.
    pub fn split(&mut self, needed: f64, dt: f64, now: u64) -> Allocation {
        self.charging = false;
        self.rotate_lead(now);
        let wants = if needed >= 0.0 {
            self.plan_discharge(needed)
        } else {
            self.plan_charge(-needed)
        };

        for (slot, want) in self.inverters.iter_mut().zip(wants) {
            slot.target = slew(slot.target, want, slot.policy.slew_w_per_s, dt);
            // A slew-limited target decaying through zero is not "absorbing".
            slot.absorbing = slot.target < -ABSORBING_DEADBAND_W;
        }

        // What the engaged set could not cover: the part of the demand that
        // has to come from the grid.
        let covered: f64 = self.inverters.iter().map(|slot| slot.target.max(0.0)).sum();
        self.unmet = (needed - covered).max(0.0);

        self.update_standby(now, needed);
        self.allocation(false)
    }

    /// Cover a discharge demand (W, positive): the primary group's **lead**
    /// takes it whole up to the authority it has been observed to deliver,
    /// the group's other members fill only what the lead could not cover, and
    /// the engaged reserve takes the remainder.
    ///
    /// One unit below its authority is the point (2026-11-30, efficiency
    /// first): an operating inverter pays fixed losses whatever it carries, so
    /// 2 kW through one unit beats 1 kW through each of two. What keeps the
    /// wear even is *time*, not simultaneity: the lead role rotates between the
    /// group's members every `lead_rotate_ms`, so each unit leads in turn.
    /// Above the lead's authority the fill order degrades gracefully — the
    /// second member picks up the overflow before the reserve is ever reached,
    /// and a lead whose authority has collapsed (tapering pack, dead line)
    /// hands over the rest instead of being commanded power it cannot deliver.
    fn plan_discharge(&self, needed: f64) -> Vec<f64> {
        let mut remaining = needed.max(0.0);
        let mut targets = vec![0.0; self.inverters.len()];

        for index in self.fill_order() {
            let slot = &self.inverters[index];
            if slot.asleep {
                // Asleep answers the bus but produces nothing; the group
                // authority the PID was clamped by already excludes it.
                continue;
            }
            if !slot.policy.primary && !(self.engaged && slot.discharge_available()) {
                continue;
            }
            let take = remaining
                .min(self.slot_discharge_limit(slot).max(0.0))
                .max(0.0);
            targets[index] = take;
            remaining -= take;
        }

        targets
    }

    /// Water-fill a charging demand (W, positive magnitude; the returned
    /// targets are negative) down the same fill order the discharge uses: the
    /// period's lead absorbs first, then the group's other members, then the
    /// reserve. Below the lead's acceptance authority that means one inverter
    /// charges the bank instead of two paying two sets of fixed losses.
    ///
    /// The reserve is *not* gated on `engaged` here: it is charged precisely so
    /// that it has something to give when a spike does need it.
    fn plan_charge(&self, demand: f64) -> Vec<f64> {
        let mut remaining = demand;
        let mut targets = vec![0.0; self.inverters.len()];
        for index in self.fill_order() {
            let slot = &self.inverters[index];
            if !slot.can_absorb_charge() {
                continue;
            }
            let take = remaining.min(slot.authority.charge_limit()).max(0.0);
            targets[index] = -take;
            remaining -= take;
        }
        targets
    }

    fn allocation(&self, charging: bool) -> Allocation {
        let limits = self.limits();
        let lead = if self.inverters[self.lead].policy.primary {
            self.lead
        } else {
            usize::MAX
        };
        let inverters: Vec<InverterAllocation> = self
            .inverters
            .iter()
            .enumerate()
            .map(|(index, slot)| InverterAllocation {
                id: slot.policy.id.clone(),
                name: slot.policy.name.clone(),
                target: slot.target,
                discharge_limit: self.slot_discharge_limit(slot),
                charge_limit: slot.authority.charge_limit(),
                soc: if slot.soc.is_finite() { slot.soc } else { 0.0 },
                primary: slot.policy.primary,
                lead: index == lead,
                asleep: slot.asleep,
                desired_sleep: slot.desired_sleep,
                pv: slot.policy.pv,
                absorbing: slot.absorbing,
            })
            .collect();

        let reserve_share = inverters
            .iter()
            .filter(|inv| !inv.primary)
            .map(|inv| inv.target.max(0.0))
            .sum();
        let absorbed = inverters
            .iter()
            .filter(|inv| !inv.primary)
            .map(|inv| (-inv.target).max(0.0))
            .sum();

        Allocation {
            inverters,
            state: self.state(charging),
            total_discharge_limit: limits.discharge,
            total_charge_limit: limits.charge,
            reserve_share,
            absorbed,
            unmet: self.unmet,
            dark_standby: self.dark_standby.is_some(),
            sun_watch: self.sun_watch.clone(),
        }
    }

    /// Neutral allocation for start-up, before the first tick has run.
    pub fn idle_allocation(&self) -> Allocation {
        let mut allocation = self.allocation(false);
        allocation.state = ReserveState::PrimaryOnly;
        allocation
    }

    /// Targets for the open-loop Octopus Go charging window, where the central
    /// PID does not run.
    ///
    /// Deliberately **not** the lead-first fill: the night charge drives every
    /// participating bank at its own `charge_power` simultaneously, because
    /// the cheap window is short and filling the bank at full rate outranks the
    /// second inverter's fixed losses (owner's decision, 2026-11-30). The
    /// single-lead efficiency rule lives in balance mode only — and so does
    /// the standby sleep, which is force-woken by the same argument: a
    /// sleeping bank could not take its share of the charge at all.
    ///
    /// `grid_power` (measured net import, W) closes the **grid-import
    /// governor** around the one import term the plant actually commands:
    /// while the meter is over `max_grid_import` the night charge is trimmed
    /// back, and it is restored toward full once headroom returns. A stale
    /// meter (`!meter_fresh`) holds the last allowance rather than integrating
    /// on a reading nobody measured, mirroring [`Allocator::limits`]'
    /// hold-on-stale rule — the open-loop charge never *stops* for a stale
    /// meter, it just stops *moving* the budget.
    pub fn split_charge(
        &mut self,
        dt: f64,
        now: u64,
        grid_power: f64,
        meter_fresh: bool,
    ) -> Allocation {
        self.charging = true;

        // First decide what each bank would charge at on its own, then apply the
        // plant's AC breaker cap to the SUM. The night charge deliberately runs
        // every bank at its own `charge_power` at once, so their AC currents add
        // at the coupling point — the breaker sees the total, not one unit. When
        // the total would exceed `max_ac_power`, scale every bank down by the
        // same factor so they still charge together (the whole point of the
        // regime is filling every bank inside the short cheap window), just
        // slower, rather than dropping a bank. (2026-12-03: 3600+3000+1000 =
        // 7.6 kW tripped the 32 A breaker; capped to 7 kW they all charge and
        // it holds.)
        let mut wants: Vec<f64> = self
            .inverters
            .iter()
            .map(|slot| match slot.policy.max_soc {
                Some(ceiling) if slot.soc >= ceiling => 0.0,
                _ => slot.policy.charge_power.min(slot.authority.charge_limit()),
            })
            .collect();

        // The night charge is pure import, so it answers to BOTH the shared
        // AC breaker cap and the grid-import cap: whichever is tighter binds.
        let cap = match (self.cfg.max_ac_power, self.cfg.max_grid_import) {
            (ac, import) if ac > 0.0 && import > 0.0 => ac.min(import),
            (ac, 0.0) => ac,
            (0.0, import) => import,
            _ => 0.0,
        };
        if cap > 0.0 {
            let total: f64 = wants.iter().sum();
            if total > cap {
                let scale = cap / total;
                for want in wants.iter_mut() {
                    *want *= scale;
                }
            }
        }

        // The grid-import governor: house load flows through the meter no
        // matter what the plant commands, but the plant's *own* charge is the
        // import we can move. Walk the allowance down while the measured grid
        // power is over the cap and back up when it falls clear, so the net
        // import settles just under `max_grid_import`. Disabled (cap 0) or a
        // stale meter never move it.
        if self.cfg.max_grid_import > 0.0 && meter_fresh {
            let over = grid_power - self.cfg.max_grid_import;
            if over > IMPORT_GOAL_HYSTERESIS_W {
                self.charge_import_headroom -= IMPORT_CHARGE_DOWN_PER_S * dt;
            } else if over < -IMPORT_GOAL_HYSTERESIS_W {
                self.charge_import_headroom += IMPORT_CHARGE_UP_PER_S * dt;
            }
            self.charge_import_headroom = self.charge_import_headroom.clamp(0.0, 1.0);
            for want in wants.iter_mut() {
                *want *= self.charge_import_headroom;
            }
        }

        for (slot, want) in self.inverters.iter_mut().zip(wants) {
            let want = -want; // the night charge is a negative (absorbing) target
            slot.target = slew(slot.target, want, slot.policy.slew_w_per_s, dt);
            // A slew-limited target decaying through zero is not "absorbing".
            slot.absorbing = slot.target < -ABSORBING_DEADBAND_W;
        }
        self.unmet = 0.0;

        self.update_standby(now, 0.0);
        self.allocation(true)
    }

    /// The plant's regime changed (charge <-> balance): the reserve decision
    /// does not carry across it, and neither do the timers.
    pub fn reset_regime(&mut self) {
        self.engaged = false;
        self.wake_since = None;
        self.release_since = None;
        self.unmet = 0.0;
        // A fresh charge regime re-opens the import budget at full rate; the
        // governor walks it down only if the grid climbs toward the cap.
        self.charge_import_headroom = 1.0;
    }
}

/// Limits how fast a commanded power may change (W/s).
fn slew(previous: f64, wanted: f64, rate_w_per_s: f64, dt: f64) -> f64 {
    let max_step = (rate_w_per_s * dt).max(0.0);
    wanted.clamp(previous - max_step, previous + max_step)
}

#[cfg(test)]
mod tests {
    use super::*;

    const TICK_MS: u64 = 10;
    const DT: f64 = 0.01;

    fn fresh(commanded: f64, delivered: f64) -> InverterState {
        InverterState::new(commanded, delivered, true)
    }

    fn stale(commanded: f64, delivered: f64) -> InverterState {
        InverterState::new(commanded, delivered, false)
    }

    fn plant() -> AllocatorConfig {
        AllocatorConfig::default()
    }

    /// Marks every inverter as reporting fresh measurements, as the controller
    /// does on its first poll. Until then the reserve is unavailable by design.
    fn mark_available(alloc: &mut Allocator) {
        let states = vec![fresh(0.0, 0.0); alloc.policies().len()];
        alloc.observe(&states, 0, DT);
    }

    /// The tandem plant with the sleep feature armed on **both** primaries —
    /// the shape dark standby acts on. The idle-sleep grace is stretched to
    /// an hour so nothing sleeps before the bank has provably refused: these
    /// tests are about refusal, not about a quiet afternoon.
    fn dark_plant() -> AllocatorConfig {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis").sleep_standby = true;
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.standby_sleep_after_ms = 60 * 60 * 1_000;
        cfg.dark_standby_probe_ms = 240_000; // longer than the 180 s window
        cfg
    }

    /// A primary that answers the bus and refuses the bank: fresh readings,
    /// zero delivered whatever it was asked for, no PV on the input.
    fn refused(commanded: f64, asleep: bool) -> InverterState {
        fresh(commanded, 0.0).with_solar(0.0).with_asleep(asleep)
    }

    /// A one-line plant: the inverter follows what it is asked for with a small
    /// lag, limited by what its battery can actually give or accept.
    struct Stub {
        delivered: f64,
        discharge_cap: f64,
        charge_cap: f64,
    }

    impl Stub {
        fn new(discharge_cap: f64, charge_cap: f64) -> Self {
            Self {
                delivered: 0.0,
                discharge_cap,
                charge_cap,
            }
        }

        fn step(&mut self, commanded: f64, dt: f64) -> f64 {
            let goal = commanded.clamp(-self.charge_cap, self.discharge_cap);
            let alpha = (dt / 0.3).min(1.0);
            self.delivered += alpha * (goal - self.delivered);
            self.delivered
        }
    }

    /// Runs the allocator's split repeatedly so the slew-limited targets reach
    /// their settled values, as they do under the 100 Hz loop. The lead never
    /// rotates (period start = now 0), so the first primary group member leads.
    fn settle(alloc: &mut Allocator, needed: f64, ticks: u32) -> Allocation {
        settle_at(alloc, needed, ticks, 0)
    }

    /// As [`settle`], but at a chosen wall-clock instant, for tests of the
    /// hourly lead rotation. `ticks` must stay inside one period.
    fn settle_at(alloc: &mut Allocator, needed: f64, ticks: u32, now: u64) -> Allocation {
        let mut out = alloc.idle_allocation();
        for _ in 0..ticks {
            out = alloc.split(needed, DT, now);
        }
        out
    }

    /// Ticks the allocator against a stub plant, feeding the plant's own
    /// response back as the measurement — the same order the controller uses:
    /// step the plant with the last command, learn from it, then allocate.
    fn drive(
        alloc: &mut Allocator,
        stub: &mut Stub,
        needed: f64,
        ticks: u32,
        now: &mut u64,
    ) -> Allocation {
        let mut commanded = 0.0;
        let mut out = alloc.idle_allocation();
        for _ in 0..ticks {
            *now += TICK_MS;
            let measured = stub.step(commanded, DT);
            alloc.observe(&[fresh(commanded, measured), stale(0.0, 0.0)], *now, DT);
            out = alloc.split(needed, DT, *now);
            commanded = out.target("solis");
        }
        out
    }

    /// A plant that follows the command with a lag must not have that lag read
    /// as refusal. While the estimate probes upwards the command is moving, and
    /// a plant that cannot teleport to a new setpoint trails it. Before the fix
    /// that trail pinned the estimate at `delivered + AUTHORITY_MARGIN_W`, so
    /// the probe could only advance as fast as the plant itself followed it
    /// instead of at `AUTHORITY_RELAX_W_PER_S` (the 2026-09-23 field failure).
    #[test]
    fn a_lagging_plant_is_not_mistaken_for_a_refusing_one() {
        // Start where a genuine refusal would have left it: the estimate at
        // the plant's floor, with the plant sitting exactly on it. Everything
        // from here is the estimate's own upward probe.
        let mut limit = AuthorityLimit::new(3_000.0);
        limit.value = 150.0;
        let mut delivered = 150.0;
        // The loop is saturated on the estimate, so the command *is* the
        // estimate. A real inverter sees that command over a Modbus link it
        // polls on its own cadence (~2 s for the Solis) and then follows it
        // with its own lag, so the plant is a transport delay plus a first-order
        // response - which is what makes a 60 W/s probe trail by ~200 W.
        let delay_ticks = 250;
        let tau = 2.0;
        let dt = TICK_MS as f64 / 1000.0;
        let mut now = 0u64;
        let mut in_flight: std::collections::VecDeque<f64> = std::collections::VecDeque::new();
        let mut max_gap = 0.0f64;
        let mut collapses = 0u32;
        let mut reached_at: Option<u64> = None;

        for _ in 0..12_000 {
            let commanded = limit.limit();
            in_flight.push_back(commanded);
            let seen = if in_flight.len() > delay_ticks {
                in_flight.pop_front().unwrap()
            } else {
                150.0
            };
            delivered += (seen.clamp(0.0, 3_000.0) - delivered) * (dt / tau);
            let before = limit.limit();
            max_gap = max_gap.max(commanded - delivered);
            limit.observe(commanded, delivered, now, dt);
            now += TICK_MS;
            if limit.limit() + 1.0 < before {
                collapses += 1;
            }
            if reached_at.is_none() && limit.limit() > 3_000.0 - 1.0 {
                reached_at = Some(now);
            }
        }

        assert_eq!(
            collapses, 0,
            "the estimate must never be knocked back while the plant follows it"
        );
        let reached =
            reached_at.expect("the estimate should recover to the ceiling through its own probe");
        assert!(
            reached <= 60_000,
            "recovery took {reached} ms; the probe must not be limited by the plant's own lag (max_gap {max_gap})"
        );
        assert!(
            limit.limit() > 3_000.0 - 1.0,
            "the estimate should recover to the ceiling through its own probe, got {}",
            limit.limit()
        );
    }

    #[test]
    fn primary_takes_the_whole_demand_while_the_reserve_stands_by() {
        let mut alloc = Allocator::new(plant());
        let mut stub = Stub::new(3_000.0, 3_000.0);
        let mut now = 0;

        let mut commanded = 0.0;
        for _ in 0..3_000 {
            now += TICK_MS;
            alloc.observe(
                &[
                    fresh(commanded, stub.step(commanded, DT)),
                    // The reserve is idle but healthy: it reports fresh zeroes.
                    fresh(0.0, 0.0),
                ],
                now,
                DT,
            );
            alloc.update_reserve(0.0, 1_000.0, now);
            let out = alloc.split(1_000.0, DT, now);
            commanded = out.target("solis");
            assert_eq!(out.target("solax"), 0.0);
            assert_eq!(out.state, ReserveState::PrimaryOnly);
        }
        // No authority is spent on the reserve, so the loop keeps its full
        // primary-only range.
        assert_eq!(alloc.limits().discharge, 3_600.0);
    }

    #[test]
    fn reserve_engages_only_after_sustained_unmet_demand() {
        let mut cfg = plant();
        cfg.policy_mut("solis").max_discharge = 2_000.0;
        let mut alloc = Allocator::new(cfg.clone());
        let mut now = 0;
        mark_available(&mut alloc);

        // The loop is asking for everything the primary has and the grid is
        // 500 W off target: the demand needs the reserve, but not before the
        // confirmation delay.
        alloc.update_reserve(500.0, 2_000.0, now);
        assert!(!alloc.engaged());
        now += cfg.wake_delay_ms - TICK_MS;
        alloc.update_reserve(500.0, 2_000.0, now);
        assert!(!alloc.engaged(), "must not engage before the delay elapses");

        now += TICK_MS;
        alloc.update_reserve(500.0, 2_000.0, now);
        assert!(alloc.engaged());

        let out = settle(&mut alloc, 2_500.0, 1_000);
        assert_eq!(
            alloc.limits().discharge,
            3_500.0,
            "reserve authority is now on line"
        );
        // The primary is capped at its learned authority, the reserve takes the rest.
        assert_eq!(out.target("solis"), 2_000.0);
        assert_eq!(out.target("solax"), 500.0);
        assert_eq!(out.state, ReserveState::Reserve);
        assert_eq!(out.reserve_share, 500.0);
    }

    #[test]
    fn a_transient_that_clears_never_wakes_the_reserve() {
        // A kettle: a couple of seconds of shortfall from a cold start.
        let mut alloc = Allocator::new(plant());
        let mut now = 0;
        mark_available(&mut alloc);
        alloc.update_reserve(900.0, 3_600.0, now);
        assert_eq!(alloc.state(false), ReserveState::Waking);

        // ... the transient ends before the confirmation delay is up.
        now += 1_000;
        alloc.update_reserve(10.0, 1_000.0, now);
        alloc.update_reserve(10.0, 1_000.0, now + 10);
        assert!(!alloc.engaged());
        assert_eq!(alloc.state(false), ReserveState::PrimaryOnly);
    }

    #[test]
    fn demand_inside_primary_authority_never_wakes_the_reserve() {
        // The loop is not asking for everything the primary has, whatever the
        // grid error: this is the case that a plain error threshold would get
        // wrong.
        let mut alloc = Allocator::new(plant());
        let mut now = 0;
        mark_available(&mut alloc);
        for _ in 0..1_000 {
            now += TICK_MS;
            alloc.update_reserve(2_000.0, 1_000.0, now);
        }
        assert!(!alloc.engaged());
        assert_eq!(alloc.state(false), ReserveState::PrimaryOnly);
    }

    #[test]
    fn reserve_releases_when_demand_falls_back_inside_primary_authority() {
        let mut alloc = Allocator::new(plant());
        alloc.engaged = true;
        mark_available(&mut alloc);
        let mut now = 1_000_000;

        // Demand still needs the reserve: no release.
        alloc.update_reserve(-20.0, 3_700.0, now);
        assert!(alloc.engaged());

        // Demand drops well inside the primary's own authority: released after
        // the release delay, not before.
        now += 5_000;
        alloc.update_reserve(-20.0, 2_000.0, now);
        assert!(alloc.engaged());
        now += 30_000;
        alloc.update_reserve(-20.0, 2_000.0, now);
        assert!(!alloc.engaged());

        let out = settle(&mut alloc, 2_000.0, 1_000);
        assert_eq!(out.target("solax"), 0.0);
        assert_eq!(out.state, ReserveState::PrimaryOnly);
    }

    #[test]
    fn reserve_is_never_discharged_below_its_floor() {
        let mut alloc = Allocator::new(plant());
        alloc.engaged = true;
        mark_available(&mut alloc);
        let mut now = 0;
        for _ in 0..100 {
            now += TICK_MS;
            alloc.observe(
                &[fresh(2_000.0, 2_000.0), fresh(500.0, 500.0).with_soc(10.0)],
                now,
                DT,
            );
            // A measured deficit right at the floor must not reopen it.
            alloc.update_reserve(900.0, 4_000.0, now);
            let out = settle(&mut alloc, 4_000.0, 50);
            assert_eq!(out.target("solax"), 0.0);
        }
        assert!(!alloc.engaged());
        assert_eq!(alloc.state(false), ReserveState::SocFloor);
        assert_eq!(alloc.limits().discharge, 3_600.0);
    }

    // --- Charging: surplus water-fills down the priority list ----------------

    /// The main bank takes the surplus while it has headroom; nothing spills.
    #[test]
    fn surplus_goes_to_the_primary_while_it_can_absorb_it() {
        let mut alloc = Allocator::new(plant());
        let mut now = 0;
        for _ in 0..1_000 {
            now += TICK_MS;
            alloc.observe(
                &[fresh(-500.0, -500.0), fresh(0.0, 0.0).with_soc(60.0)],
                now,
                DT,
            );
            let out = settle(&mut alloc, -500.0, 50);
            assert_eq!(out.target("solis"), -500.0);
            assert_eq!(
                out.target("solax"),
                0.0,
                "nothing should spill while the bank fills"
            );
        }
        assert_eq!(alloc.limits().charge, 3_600.0 + 1_000.0);
    }

    /// The headline behaviour: once the main bank's acceptance collapses, the
    /// reserve absorbs the surplus instead of it going to the grid.
    #[test]
    fn surplus_spills_into_the_reserve_when_the_main_bank_is_full() {
        let mut alloc = Allocator::new(plant());
        let mut now = 0;

        // The main bank accepts only 200 W of whatever it is asked for.
        let mut main = Stub::new(0.0, 200.0);
        let mut reserve = Stub::new(0.0, 1_000.0);

        let mut out = alloc.idle_allocation();
        for _ in 0..3_000 {
            now += TICK_MS;
            let main_measured = main.step(out.target("solis"), DT);
            let reserve_measured = reserve.step(out.target("solax"), DT);
            alloc.observe(
                &[
                    fresh(out.target("solis"), main_measured),
                    fresh(out.target("solax"), reserve_measured).with_soc(40.0),
                ],
                now,
                DT,
            );
            out = alloc.split(-2_000.0, DT, now);
        }

        // The primary's charge authority follows its real acceptance...
        let main_limit = out.by_id("solis").unwrap().charge_limit;
        assert!(main_limit < 500.0, "primary charge authority {main_limit}");
        // ... and everything it could not take landed in the reserve, right up
        // to the reserve's own configured rating.
        assert!(
            (out.target("solax") + 1_000.0).abs() < 100.0,
            "the reserve should be saturated at its rating, got {}",
            out.target("solax")
        );
        assert_eq!(out.absorbed, -out.target("solax"));
        assert!(out.absorbed > 800.0, "absorbed {}", out.absorbed);
        assert!(out.by_id("solax").unwrap().absorbing);
        // The demand beyond what both banks can accept is what still exports.
        let covered = -(out.target("solis") + out.target("solax"));
        assert!(
            covered < 1_500.0,
            "combined absorption should be capped, got {covered} W"
        );
    }

    /// The spill is self-limiting: a reserve at its ceiling is left alone.
    #[test]
    fn the_reserve_stops_absorbing_at_its_ceiling() {
        // The main bank takes almost nothing, so the whole surplus is looking
        // for somewhere to go.
        let mut cfg = plant();
        cfg.policy_mut("solis").max_charge = 100.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;

        for soc in [40.0, 94.0, 96.0] {
            now += TICK_MS;
            alloc.observe(&[fresh(0.0, 0.0), fresh(0.0, 0.0).with_soc(soc)], now, DT);
            let out = settle(&mut alloc, -1_500.0, 500);
            if soc < 95.0 {
                assert!(
                    out.target("solax") < -100.0,
                    "at {soc}% the reserve should absorb, got {}",
                    out.target("solax")
                );
            } else {
                assert_eq!(
                    out.target("solax"),
                    0.0,
                    "at {soc}% the reserve must be left alone"
                );
            }
        }
    }

    /// `absorb_surplus = false` is the one-line revert to pure export.
    #[test]
    fn a_discharge_only_inverter_never_absorbs_surplus() {
        let mut cfg = plant();
        cfg.policy_mut("solax").absorb_surplus = false;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;

        for _ in 0..500 {
            now += TICK_MS;
            alloc.observe(&[fresh(0.0, 0.0), fresh(0.0, 0.0).with_soc(40.0)], now, DT);
            let out = settle(&mut alloc, -1_500.0, 50);
            assert_eq!(out.target("solax"), 0.0);
            assert_eq!(out.absorbed, 0.0);
        }
        // ... and it contributes no charge authority to the central loop.
        assert_eq!(alloc.limits().charge, 3_600.0);
    }

    #[test]
    fn go_window_charges_every_bank_up_to_its_own_ceiling() {
        let mut cfg = plant();
        cfg.policy_mut("solis").max_charge = 4_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;

        // Reserve at 40%: charged at the configured rate.
        alloc.observe(
            &[
                fresh(-1_000.0, -1_000.0),
                fresh(-500.0, -500.0).with_soc(40.0),
            ],
            now,
            DT,
        );
        let out = alloc.split_charge(DT, now, 0.0, true);
        assert_eq!(out.state, ReserveState::Charging);

        // Drive the targets to their configured values.
        for _ in 0..2_000 {
            alloc.split_charge(DT, now, 0.0, true);
        }
        let out = alloc.split_charge(DT, now, 0.0, true);
        assert!((out.target("solis") + 4_000.0).abs() < 1.0);
        assert!((out.target("solax") + 1_000.0).abs() < 1.0);

        // At 96% the reserve is left alone; the primary keeps charging.
        now += TICK_MS;
        alloc.observe(
            &[fresh(-4_000.0, -4_000.0), fresh(0.0, 0.0).with_soc(96.0)],
            now,
            DT,
        );
        let mut out = alloc.split_charge(DT, now, 0.0, true);
        for _ in 0..200 {
            out = alloc.split_charge(DT, now, 0.0, true);
        }
        assert_eq!(out.target("solax"), 0.0);
        assert!((out.target("solis") + 4_000.0).abs() < 1.0);
    }

    /// A plant whose own response is slow must not have that slowness read as
    /// refusal, or the estimate's downward revision caps the command at
    /// `delivered + AUTHORITY_MARGIN_W` and the plant can then only ramp as fast
    /// as that small gap drives it. On 2026-10-01 the Solis's charge limit
    /// crawled from ~1.4 kW to its 3.6 kW rating at ~6 W/s — seven minutes — in
    /// both the Go window and midday PV, because the probe was collapsing on
    /// the plant's own lag. The command here *is* the estimate (the central
    /// loop is saturated on it), which is exactly the field case.
    #[test]
    fn a_slow_charging_plant_is_not_throttled_to_its_own_lag() {
        let mut limit = AuthorityLimit::new(3_600.0);
        limit.value = AUTHORITY_MARGIN_W; // start from the collapsed floor
        let mut delivered = 0.0f64;
        let dt = TICK_MS as f64 / 1000.0;
        let tau = 20.0; // a genuinely slow charge response
        let mut now = 0u64;
        let mut collapses = 0u32;
        let mut reached_at: Option<u64> = None;

        for _ in 0..12_000 {
            let commanded = limit.limit();
            delivered += (commanded - delivered) * (dt / tau).min(1.0);
            let before = limit.limit();
            limit.observe(commanded, delivered, now, dt);
            now += TICK_MS;
            if limit.limit() + 1.0 < before {
                collapses += 1;
            }
            if reached_at.is_none() && limit.limit() > 3_599.0 {
                reached_at = Some(now);
            }
        }

        assert_eq!(
            collapses, 0,
            "a plant that is still moving towards the command must not be collapsed"
        );
        let reached = reached_at.expect("the estimate should reach the ceiling");
        assert!(
            reached <= 60_000,
            "recovery took {reached} ms: the probe must run at its own rate, not the plant's"
        );
    }

    /// A load step that lands while the plant is still coasting down from a
    /// *previous, lower* command must not be read as a refusal. This is the
    /// 2026-11-30 field trace (14:04:38): the load fell, the command dropped to
    /// ~400 W, the oven then stepped on and the command rose to ~1.5 kW while
    /// the Solis's delivery was still falling from ~1.3 kW. The old rule
    /// started the stall clock on the gap, delivery could not beat the peak it
    /// was falling *from* within the confirm window, and the estimate collapsed
    /// to 991 W on a 3.6 kW unit — 2.6 kW of authority lost exactly when the
    /// house needed it, then ~24 s to claw back.
    ///
    /// The step-rate exemption in `observe` gives the new demand a fresh ramp
    /// window, just as a command at startup gets one.
    #[test]
    fn a_load_step_after_a_coast_down_does_not_collapse_the_estimate() {
        let mut limit = AuthorityLimit::new(3_600.0);
        let dt = TICK_MS as f64 / 1000.0;
        let tau = 2.0;
        // The Solis polls its phantom meter about every 2 s, so a new command
        // reaches its own loop with that transport delay; the measured
        // delivery then follows with the unit's own lag. 2.5 s + a 2 s time
        // constant is the shape that reproduces the field collapse.
        let delay_ticks = 250;
        let mut in_flight: std::collections::VecDeque<f64> = std::collections::VecDeque::new();
        let mut now = 0u64;
        let mut delivered = 1_300.0f64;
        let mut commanded = 1_300.0f64;
        let mut collapses = 0u32;

        let mut tick = |commanded: f64, delivered: &mut f64, collapses: &mut u32| {
            in_flight.push_back(commanded);
            let seen = if in_flight.len() > delay_ticks {
                in_flight.pop_front().unwrap()
            } else {
                commanded
            };
            *delivered += (seen - *delivered) * (dt / tau).min(1.0);
            let before = limit.limit();
            limit.observe(commanded, *delivered, now, dt);
            now += TICK_MS;
            if limit.limit() + 1.0 < before {
                *collapses += 1;
            }
        };

        // A few seconds settled at ~1.3 kW: the rising delivery sets the
        // progress baseline high, exactly as the real plant did.
        for _ in 0..500 {
            tick(commanded, &mut delivered, &mut collapses);
        }
        // The load falls and the command cuts to 400 W. The plant is still
        // coasting down from 1.3 kW when ...
        commanded = 400.0;
        for _ in 0..200 {
            tick(commanded, &mut delivered, &mut collapses);
        }
        // ... the oven steps on. The command ramps +1.1 kW over 3 s, the shape
        // the central loop and the per-inverter slew produce, then holds.
        for _ in 0..300 {
            commanded += 1_100.0 * dt / 3.0;
            tick(commanded, &mut delivered, &mut collapses);
        }
        for _ in 0..3_000 {
            tick(commanded, &mut delivered, &mut collapses);
        }

        assert_eq!(
            collapses, 0,
            "a new demand landing on a coasting plant is not a refusal"
        );
        assert!(
            limit.limit() > 3_500.0,
            "authority must stay at the rating through the step, got {}",
            limit.limit()
        );
    }

    /// The exemption above is a *rate* test, so it must not cover the estimate's
    /// own probe: a plant that answers none of a slowly rising command is still
    /// refusing, and the estimate must collapse.
    #[test]
    fn a_refusal_during_the_probe_still_collapses() {
        let mut limit = AuthorityLimit::new(3_600.0);
        limit.value = AUTHORITY_MARGIN_W;
        let dt = TICK_MS as f64 / 1000.0;
        let mut now = 0u64;
        let mut commanded = AUTHORITY_MARGIN_W;
        let mut collapsed = false;

        for _ in 0..2_000 {
            // The open-loop Go charge asks for whatever the estimate permits.
            commanded = commanded.max(limit.limit());
            limit.observe(commanded, 0.0, now, dt);
            now += TICK_MS;
            if limit.limit() + 1.0 < commanded {
                collapsed = true;
                break;
            }
        }

        assert!(
            collapsed,
            "a plant delivering nothing while the probe rises must collapse, \
             estimate ended at {}",
            limit.limit()
        );
        assert!(limit.limit() <= AUTHORITY_MARGIN_W + 1.0);
    }

    #[test]
    fn authority_collapses_when_the_battery_refuses_charge() {
        let mut alloc = Allocator::new(plant());
        let mut stub = Stub::new(0.0, 100.0);
        let mut now = 0;

        // Full battery: asked for 3.6 kW, accepts 100 W.
        let mut out = alloc.idle_allocation();
        for _ in 0..3_000 {
            now += TICK_MS;
            let measured = stub.step(-3_600.0, DT);
            alloc.observe(&[fresh(-3_600.0, measured), stale(0.0, 0.0)], now, DT);
            out = alloc.split(-3_600.0, DT, now);
        }

        let learned = out.by_id("solis").unwrap().charge_limit;
        assert!(
            learned < 400.0,
            "charge authority should collapse to the observed acceptance, got {learned}"
        );
        assert!(
            out.target("solis") > -400.0,
            "target {}",
            out.target("solis")
        );
    }

    #[test]
    fn a_load_step_does_not_collapse_the_estimate() {
        // A 2 kW step: the command and the measurement are smoothed the same
        // way, so the estimate must not read the plant's own response time as
        // a shortfall.
        let mut alloc = Allocator::new(plant());
        let mut stub = Stub::new(3_000.0, 3_000.0);
        let mut now = 0;

        // Settle at 1 kW.
        drive(&mut alloc, &mut stub, 1_000.0, 2_000, &mut now);
        let before = alloc.limits().discharge;

        // Step to 2.5 kW and run for 6 s.
        drive(&mut alloc, &mut stub, 2_500.0, 600, &mut now);

        let after = alloc.limits().discharge;
        assert_eq!(before, 3_600.0);
        assert_eq!(after, 3_600.0, "a step must not revise the estimate down");
    }

    #[test]
    fn authority_recovers_slowly_once_the_deficit_clears() {
        let mut cfg = plant();
        cfg.policy_mut("solis").max_charge = 1_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut stub = Stub::new(0.0, 100.0);
        let mut now = 0;

        for _ in 0..3_000 {
            now += TICK_MS;
            let measured = stub.step(-1_000.0, DT);
            alloc.observe(&[fresh(-1_000.0, measured), stale(0.0, 0.0)], now, DT);
        }
        let collapsed = alloc.limits().charge;
        assert!(collapsed < 300.0, "collapsed to {collapsed}");

        // The battery now accepts what it is asked for. The estimate is held
        // for AUTHORITY_HOLD_MS, then relaxes at AUTHORITY_RELAX_W_PER_S.
        stub.charge_cap = 1_000.0;
        let mut commanded = collapsed;
        for _ in 0..6_000 {
            now += TICK_MS;
            let measured = stub.step(-commanded, DT);
            alloc.observe(&[fresh(-commanded, measured), stale(0.0, 0.0)], now, DT);
            // The command follows the estimate, as it does through the central
            // PID, whose authority is the learned limit.
            commanded = alloc.limits().charge;
        }
        let recovered = alloc.limits().charge;
        assert!(
            recovered > 500.0,
            "estimate should relax upwards, got {recovered}"
        );
        assert!(recovered <= 1_000.0, "estimate must respect the ceiling");
    }

    /// A device that ignores commands below its start power cannot answer the
    /// command a collapsed estimate permits, and growth needs an answer: the
    /// estimate is stranded at the margin floor and the device is asked for a
    /// command too small to stir it, for as long as the process runs.
    #[test]
    fn a_silent_plant_is_offered_a_command_it_can_act_on() {
        let mut cfg = plant();
        cfg.policy_mut("solis").max_charge = 0.0;
        cfg.policy_mut("solax").max_charge = 1_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0u64;

        // 1. Drive it into the state the reserve was found in: asked for 1 kW,
        //    delivering nothing, so the estimate collapses to the margin floor.
        let mut out = alloc.idle_allocation();
        for _ in 0..10_000 {
            now += TICK_MS;
            alloc.observe(&[fresh(0.0, 0.0), fresh(-1_000.0, 0.0)], now, DT);
            out = alloc.split_charge(DT, now, 0.0, true);
        }
        let collapsed = out.by_id("solax").unwrap().charge_limit;
        assert!(
            collapsed < 300.0,
            "estimate should have collapsed, got {collapsed}"
        );

        // 2. The device is healthy again, but it will not act on a command
        //    below its 600 W start power.
        let mut commanded = out.target("solax");
        let mut ever = 0.0f64;
        for _ in 0..30_000 {
            now += TICK_MS;
            let delivered = if commanded.abs() < 600.0 {
                0.0
            } else {
                commanded
            };
            alloc.observe(&[fresh(0.0, 0.0), fresh(commanded, delivered)], now, DT);
            let out = alloc.split_charge(DT, now, 0.0, true);
            commanded = out.target("solax");
            ever = ever.max(delivered.abs());
        }

        assert!(
            ever >= 600.0,
            "the plant must eventually be offered a command it can act on, best was {ever} W"
        );
        assert!(
            commanded.abs() > 300.0,
            "and the estimate must hold the plant's real authority, ended at {commanded} W"
        );
    }

    #[test]
    fn authority_ignores_stale_measurements() {
        let mut alloc = Allocator::new(plant());
        let mut now = 0;
        for _ in 0..2_000 {
            now += TICK_MS;
            // Present but not fresh: no learning either way.
            alloc.observe(&[stale(-3_600.0, 0.0), stale(0.0, 0.0)], now, DT);
        }
        // Neither inverter is reporting, so nothing may be asked of either.
        assert_eq!(alloc.limits().charge, 0.0);
    }

    #[test]
    fn targets_are_slew_limited() {
        let mut alloc = Allocator::new(plant());
        mark_available(&mut alloc);
        // A 4 kW step commanded at a 1 ms tick may only move 4 W.
        let out = alloc.split(4_000.0, 0.001, 0);
        assert!((out.target("solis") - 4.0).abs() < 1e-9);

        // ... and the reserve, which dislikes sudden changes, moves slower.
        alloc.engaged = true;
        let out = alloc.split(4_000.0, 0.001, 0);
        assert!((out.target("solax") - 1.2).abs() < 1e-9);
    }

    #[test]
    fn unmet_demand_is_reported() {
        let mut cfg = plant();
        cfg.policy_mut("solis").max_discharge = 2_000.0;
        cfg.policy_mut("solax").max_discharge = 500.0;
        let mut alloc = Allocator::new(cfg);
        alloc.engaged = true;
        mark_available(&mut alloc);

        let out = settle(&mut alloc, 3_000.0, 1_000);
        assert_eq!(out.target("solis"), 2_000.0);
        assert_eq!(out.target("solax"), 500.0);
        assert!((out.unmet - 500.0).abs() < 1e-9);
    }

    // --- Generality: a third inverter is just another policy -----------------

    /// Three inverters, two of them reserves. Nothing about the allocation
    /// names an inverter, so the same rules extend: the second and third are
    /// water-filled in order in discharge, and in charge.
    fn three_inverter_plant() -> AllocatorConfig {
        let mut cfg = plant();
        cfg.inverters.push(InverterPolicy {
            max_discharge: 800.0,
            max_charge: 600.0,
            slew_w_per_s: 1_200.0,
            charge_power: 600.0,
            min_soc: Some(20.0),
            max_soc: Some(90.0),
            absorb_surplus: true,
            ..InverterPolicy::new("solax2", "Solax 2")
        });
        cfg
    }

    #[test]
    fn a_third_inverter_is_filled_by_priority_in_discharge() {
        let mut cfg = three_inverter_plant();
        cfg.policy_mut("solis").max_discharge = 1_000.0;
        cfg.policy_mut("solax").max_discharge = 500.0;
        let mut alloc = Allocator::new(cfg);
        alloc.engaged = true;
        mark_available(&mut alloc);

        // 1.8 kW of demand: the primary takes 1 kW, then the reserves in order.
        let out = settle(&mut alloc, 1_800.0, 2_000);
        assert_eq!(out.target("solis"), 1_000.0);
        assert_eq!(out.target("solax"), 500.0);
        assert_eq!(out.target("solax2"), 300.0);
        assert_eq!(out.targets().len(), 3, "every policy gets a share");
        // The reserve group's combined share is reported as one figure.
        assert_eq!(out.reserve_share, 800.0);
        assert_eq!(alloc.limits().discharge, 1_000.0 + 500.0 + 800.0);
    }

    #[test]
    fn a_third_inverter_absorbs_surplus_after_the_others_fill() {
        let mut cfg = three_inverter_plant();
        cfg.policy_mut("solis").max_charge = 400.0;
        cfg.policy_mut("solax").max_charge = 500.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;

        // Both reserves are well inside their ceilings and the primary is full.
        alloc.observe(
            &[
                fresh(0.0, 0.0),
                fresh(0.0, 0.0).with_soc(40.0),
                fresh(0.0, 0.0).with_soc(60.0),
            ],
            now,
            DT,
        );
        // Collapse the primary's acceptance to 0 so the whole surplus spills.
        for _ in 0..2_000 {
            now += TICK_MS;
            alloc.observe(
                &[
                    fresh(-400.0, 0.0),
                    fresh(0.0, 0.0).with_soc(40.0),
                    fresh(0.0, 0.0).with_soc(60.0),
                ],
                now,
                DT,
            );
        }
        let out = settle(&mut alloc, -1_400.0, 500);
        // The full bank is still asked for the ~150 W margin the authority
        // estimate leaves it, but nothing beyond that.
        assert!(
            out.target("solis") > -300.0,
            "the full bank must not be asked for real power, got {}",
            out.target("solis")
        );
        assert!(
            (out.target("solax") + 500.0).abs() < 50.0,
            "second inverter should be filled first, got {}",
            out.target("solax")
        );
        assert!(
            (out.target("solax2") + 600.0).abs() < 250.0,
            "third inverter takes what is left, got {}",
            out.target("solax2")
        );
    }

    /// A plant whose primary group is two inverters — how grafton-router is
    /// configured from 2026-11-28: a 3.6 kW and a 3.0 kW Solis on one shared
    /// bank (probed on the bus: same register map, same 81 A BMS limits, so the
    /// difference between them is the rating, not the wiring), the Solax the
    /// only reserve.
    fn tandem_plant() -> AllocatorConfig {
        let mut cfg = plant();
        cfg.inverters.insert(
            1,
            InverterPolicy {
                max_discharge: 3_000.0,
                max_charge: 3_000.0,
                slew_w_per_s: 1_500.0,
                charge_power: 3_000.0,
                absorb_surplus: true,
                primary: true,
                ..InverterPolicy::new("solis2", "Solis 2")
            },
        );
        cfg
    }

    /// The efficiency rule of 2026-11-30: below the lead's authority exactly
    /// one inverter runs, because an operating inverter pays fixed losses
    /// whatever it carries. The wear the old proportional split spread across
    /// units at once is spread across *hours* instead (below).
    #[test]
    fn the_primary_group_runs_the_lead_alone_below_its_authority() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);

        // now 0 → the epoch parity puts the first member (solis) in the lead.
        let out = settle(&mut alloc, 2_200.0, 2_000);
        assert!(
            (out.target("solis") - 2_200.0).abs() < 1.0,
            "the lead carries the whole demand: {}",
            out.target("solis")
        );
        assert!(
            out.target("solis2").abs() < 1.0,
            "the other member stands by — not even a trickle: {}",
            out.target("solis2")
        );
        assert_eq!(
            out.target("solax"),
            0.0,
            "the reserve is still third in line"
        );
        assert_eq!(out.reserve_share, 0.0);
        assert_eq!(out.inverters.iter().filter(|inv| inv.primary).count(), 2);
        assert!(
            out.by_id("solis").unwrap().lead,
            "and the dashboard sees it"
        );
        assert!(!out.by_id("solis2").unwrap().lead);
        // The central loop may still ask for the group's total, not one unit's.
        assert_eq!(alloc.limits().discharge, 6_600.0);
    }

    /// Above the lead's authority the second member takes the overflow before
    /// the reserve is ever reached — lead, second reserve, third reserve, the
    /// order the plant asked for on 2026-11-30.
    #[test]
    fn the_other_group_member_picks_up_only_the_overflow() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);

        // 4 kW against a 3.6 kW lead: 3.6 through solis, 0.4 through solis2,
        // and the Solax stays asleep because the pair covers it between them.
        let out = settle(&mut alloc, 4_000.0, 2_000);
        assert!(
            (out.target("solis") - 3_600.0).abs() < 1.0,
            "lead at its ceiling: {}",
            out.target("solis")
        );
        assert!(
            (out.target("solis2") - 400.0).abs() < 1.0,
            "member two takes the overflow: {}",
            out.target("solis2")
        );
        assert_eq!(out.target("solax"), 0.0);
        assert_eq!(out.reserve_share, 0.0);
    }

    /// Wear is spread by *time*: the lead walks the group every
    /// `lead_rotate_ms` on the epoch clock, so the two Solises swap the duty
    /// hourly and neither carries every evening for good.
    #[test]
    fn the_lead_swaps_between_the_groups_members_every_hour() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);

        for hour in 0..4u64 {
            // 60 s into the period, 20 s of settling — well inside one hour,
            // so the lead cannot change mid-window.
            let now = hour * 3_600_000 + 60_000;
            let out = settle_at(&mut alloc, 2_200.0, 2_000, now);
            let (lead, standby) = if hour % 2 == 0 {
                ("solis", "solis2")
            } else {
                ("solis2", "solis")
            };
            assert!(
                (out.target(lead) - 2_200.0).abs() < 1.0,
                "hour {hour}: {lead} should lead, targets {:?}",
                out.targets()
            );
            assert!(
                out.target(standby).abs() < 1.0,
                "hour {hour}: {standby} should stand by, targets {:?}",
                out.targets()
            );
            assert!(out.by_id(lead).unwrap().lead, "the flag follows: {lead}");
            assert!(!out.by_id(standby).unwrap().lead);
        }
    }

    /// What the group buys: a demand the old single-primary plant handed to the
    /// small reserve is covered between the two main units instead.
    #[test]
    fn the_reserve_wakes_only_past_the_groups_authority() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);

        // 6.4 kW is inside the group's 6.6 kW by more than the near-limit
        // margin, so the wake test's first half never holds however large the
        // grid error, and the delay never starts.
        for step in 0..300u64 {
            alloc.update_reserve(4_000.0, 6_400.0, 1_000 + step * TICK_MS);
        }
        assert!(!alloc.engaged(), "the group covers this between them");
        let out = settle(&mut alloc, 6_400.0, 2_000);
        assert_eq!(out.target("solax"), 0.0);
        assert!(
            (out.target("solis") + out.target("solis2") - 6_400.0).abs() < 1.0,
            "the group covers the demand: {:?}",
            out.targets()
        );
        assert!(
            out.target("solis2") <= 3_000.0 + 1.0,
            "no member is asked past its own authority"
        );

        // Past the group, the reserve still wakes on the same hysteresis: the
        // loop is asking for everything the pair has and the grid is still off.
        for step in 0..300u64 {
            alloc.update_reserve(4_000.0, 6_600.0, 6_000 + step * TICK_MS);
        }
        assert!(alloc.engaged(), "beyond the group the reserve joins");
    }

    /// A lead whose authority has collapsed — tapering pack, dead line, the
    /// failure the phantom taught us about — hands the rest to the group's
    /// other member instead of being driven blind past what it can deliver.
    #[test]
    fn a_lead_that_lost_authority_hands_the_rest_to_the_other_member() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);
        alloc.inverters[0].authority.discharge.value = 1_200.0;

        let out = settle(&mut alloc, 2_400.0, 2_000);
        assert!(
            (out.target("solis") - 1_200.0).abs() < 1.0,
            "the lead is capped at what it has been seen to deliver: {}",
            out.target("solis")
        );
        assert!(
            (out.target("solis2") - 1_200.0).abs() < 1.0,
            "the other member covers the rest: {}",
            out.target("solis2")
        );
        assert!(
            out.by_id("solis").unwrap().lead,
            "a collapsed lead still holds the role this hour — it just cannot carry as much"
        );
    }

    /// The safety net under the new flag: a plant that marks nobody primary
    /// would otherwise put no actuator on line for a discharge demand, and the
    /// grid would sit off target while a reserve gated on `engaged` waited.
    #[test]
    fn a_plant_with_no_marked_primary_promotes_its_first_inverter() {
        let mut cfg = plant();
        for policy in cfg.inverters.iter_mut() {
            policy.primary = false;
        }
        let alloc = Allocator::new(cfg);
        assert!(alloc.policies()[0].primary, "someone has to be on line");
        assert!(!alloc.policies()[1].primary, "and only the first one");
    }

    /// The bug the primary group exposed (2026-11-28), still pinned, in the
    /// rotation's new shape: a member whose authority has collapsed must not
    /// stay starved for good. The hourly swap guarantees every member is
    /// handed **real** demand when its hour comes round, and meeting a real
    /// command is the demonstration the relax path needs — so the collapsed
    /// unit climbs back while it leads, and its share of the duty climbs with
    /// its estimate.
    #[test]
    fn a_collapsed_member_recovers_its_authority_when_it_leads() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);
        alloc.inverters[1].authority.discharge.value = 300.0;

        // Odd epoch hour → the parity names solis2 the lead.
        let mut now = 3_600_000;
        let mut first = 0.0;
        let mut last = 0.0;
        for step in 0..3_000 {
            now += TICK_MS;
            let out = alloc.split(2_000.0, DT, now);
            // A healthy unit: it delivers what it is asked for.
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
            if step == 0 {
                first = out.target("solis2");
            }
            last = out.target("solis2");
        }

        let recovered = alloc.inverters[1].authority.discharge_limit();
        assert!(
            recovered > 900.0,
            "authority should climb while it keeps up, got {recovered}"
        );
        assert!(
            recovered <= 3_000.0,
            "and stop at the unit's rating, got {recovered}"
        );
        assert!(
            last > first,
            "so does its share of the duty: {first:.0} W then {last:.0} W"
        );
    }

    /// The efficiency rule runs in the charge direction too: below the lead's
    /// charge authority one inverter absorbs the surplus, not two paying two
    /// sets of fixed losses. (The night charge is the deliberate exception —
    /// see `the_go_window_charges_both_group_members_at_full_rate`.)
    #[test]
    fn the_lead_absorbs_the_surplus_before_the_other_member() {
        let mut alloc = Allocator::new(tandem_plant());

        // Even epoch hour, both members reporting: solis absorbs alone.
        let mut out = alloc.idle_allocation();
        for tick in 0..2_000u64 {
            out = alloc.split(-2_500.0, DT, 60_000);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, 60_000 + (tick + 1) * TICK_MS, DT);
        }
        assert!(
            (out.target("solis") + 2_500.0).abs() < 1.0,
            "the lead absorbs alone: {}",
            out.target("solis")
        );
        assert!(
            out.target("solis2").abs() < 1.0,
            "the other member stands by: {}",
            out.target("solis2")
        );

        // Odd hour: the rotation moves the job as well as the discharge.
        for tick in 0..2_000u64 {
            out = alloc.split(-2_500.0, DT, 3_660_000);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, 3_660_000 + (tick + 1) * TICK_MS, DT);
        }
        assert!(
            (out.target("solis2") + 2_500.0).abs() < 1.0,
            "the rotation moves the absorption too: {}",
            out.target("solis2")
        );
        assert!(
            out.target("solis").abs() < 1.0,
            "and the previous lead rests: {}",
            out.target("solis")
        );
    }

    /// The standby sleep, end to end (2026-11-30, after the manual 43007
    /// experiment proved both directions Modbus-reachable on this plant): the
    /// member standing by with nothing to do for `standby_sleep_after_ms` is
    /// **wanted** asleep; once the device reports remote-off its authority
    /// leaves the group's summed limits — a sleeper that still counted its
    /// 3 kW would leave the plant believing it had cover it does not have,
    /// and silently importing instead of running the real reserve — and it is
    /// woken in good time for its next scheduled lead turn, its first real
    /// command after the wake landing inside the authority grace like on any
    /// cold start.
    #[test]
    fn a_standing_primary_sleeps_yields_authority_and_wakes_for_its_turn() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis2").sleep_standby = true;
        // Keep the test clock short; the wake-boot margin is a constant of
        // the module and stays at its live value.
        cfg.standby_sleep_after_ms = 10_000;
        let wake_before = 2_000u64;
        cfg.standby_wake_before_ms = wake_before;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        // Even epoch: solis leads, solis2 stands by at 800 W house demand.
        let mut out = alloc.idle_allocation();
        let mut now = 0u64;
        let mut sleep_issued = false;
        for _ in 0..1_500 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    // The controller wrote the off value as soon as the wish
                    // appeared; model the device honouring it.
                    if index == 1 && sleep_issued {
                        state.with_asleep(true)
                    } else {
                        state
                    }
                })
                .collect();
            if out.by_id("solis2").unwrap().desired_sleep {
                sleep_issued = true;
            }
            alloc.observe(&states, now, DT);
        }

        assert!(sleep_issued, "the idle member must be wanted asleep");
        let solis2 = out.by_id("solis2").unwrap();
        assert!(solis2.asleep, "and reported asleep once the write landed");
        assert!(
            alloc.limits().discharge <= 3_600.0 + 1.0,
            "a sleeping member contributes nothing to the group authority: {}",
            alloc.limits().discharge
        );
        assert!(
            !out.by_id("solis2").unwrap().lead,
            "rotation never hands a sleeper the lead"
        );

        // ... until `standby_wake_before_ms + boot margin` before its turn.
        let boundary = 3_600_000u64; // odd epoch: solis2 leads
        let wake_margin = wake_before + SLEEP_BOOT_MARGIN_MS;
        let mut woke = false;
        let mut wake_at = u64::MAX;
        for _ in 0..((boundary - now) / TICK_MS) {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index == 1 {
                        state.with_asleep(!woke)
                    } else {
                        state
                    }
                })
                .collect();
            if !out.by_id("solis2").unwrap().desired_sleep && !woke {
                woke = true;
                wake_at = now;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(
            woke && wake_at < boundary,
            "the wake must be demanded ahead of the boundary: woke at {wake_at}, boundary {boundary}"
        );
        assert!(
            boundary - wake_at <= wake_margin + TICK_MS,
            "and no earlier than the margin requires: woke at {wake_at}, boundary {boundary}"
        );

        // Past the boundary the woken unit leads: its first real command after
        // the wake meets the authority grace, not a collapsed estimate.
        for _ in 0..2_000 {
            now += TICK_MS;
            out = alloc.split(2_000.0, DT, now);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        assert!(
            (out.target("solis2") - 2_000.0).abs() < 50.0,
            "the woken member takes the demand as the incoming lead: {}",
            out.target("solis2")
        );
    }

    /// The lesson of 2026-12-02: **only one bridge has sun**. The daily lead
    /// rotation makes the PV unit the *standing* member every second day, and
    /// the standby policy would put it fully off about ten minutes after it
    /// goes idle — its next lead turn is a whole day away, so every sleep rule
    /// passes, and none of the wake overrides knows the sun is up: the charge
    /// regime comes at night, the plant stays calm on its battery, and a
    /// sleeping unit cannot report its own solar register. The day it slept
    /// would be a day of harvest thrown away. So a `pv` member is never a
    /// sleep candidate while the sun window is open — and the contrast is
    /// pinned in the same clock: the unit without PV sleeps exactly as before.
    /// No HA feed and no site location are set here either, which makes this
    /// test also the pin of the **failsafe tier**: with no sun information at
    /// all, the window is open and the PV unit never sleeps.
    #[test]
    fn a_pv_unit_is_never_a_sleep_candidate_when_the_rotation_puts_it_on_standby() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis").sleep_standby = true;
        cfg.policy_mut("solis").pv = true;
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.standby_sleep_after_ms = 10_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        let mut out = alloc.idle_allocation();
        let mut now = 0u64;
        let mut asleep = [false, false];
        let mut solis_sleep_issued = false;

        // Epoch 0: solis leads, solis2 stands by and sleeps — same rules, same
        // clock, proving the exemption below is the PV flag and nothing else.
        let mut solis2_slept = false;
        for _ in 0..2_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    // The reserve is not part of the sleep model — it never sleeps.
                    if index < asleep.len() {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            if asleep[1] {
                solis2_slept = true;
            }
            if asleep[0] {
                solis_sleep_issued = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(solis2_slept, "the unit with no PV on its input still sleeps");
        assert!(!solis_sleep_issued, "and the PV unit never was asked to");

        // Odd epoch: the rotation flips the lead to solis2 (woken just before
        // the boundary by its own due_soon rule), and the PV unit stands by
        // at target ≈ 0 for minutes — the live odd-day morning, compressed.
        // Every sleep gate passes by now (idle past the sleep-after, calm,
        // far from its next lead turn, the other member up, not the lead) —
        // except the PV one.
        now = 3_600_000 + 60_000;
        for _ in 0..13_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < asleep.len() {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            if asleep[0] {
                solis_sleep_issued = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(
            !solis_sleep_issued,
            "the PV unit stood by, idle, calm and far from its turn, and was still \
             never asked to sleep"
        );
        assert!(!out.by_id("solis").unwrap().asleep, "it stayed warm all day");
        assert!(
            !out.by_id("solis2").unwrap().desired_sleep,
            "and the rotation had it leading awake"
        );
        // The woken lead took the demand, so the PV unit's target truly sat at
        // zero the whole window — this was the state that used to earn a sleep.
        assert!(
            out.target("solis").abs() < 1.0,
            "the exemption is not hiding the PV unit with a share: {}",
            out.target("solis")
        );
    }

    /// Everything that overrides a sleep: the charge regime (the night window
    /// needs every bank awake to take its share of the cheap power) and the
    /// loss of the *other* member (a sleeper must never be the plant's only
    /// primary — the rule that keeps the last unit reporting awake is what
    /// makes sleeping safe at all).
    #[test]
    fn the_charge_regime_and_a_dark_sibling_wake_a_sleeper() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.standby_sleep_after_ms = 10_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        // Get solis2 asleep first: 600 W on the lead, past the grace.
        let mut out = alloc.idle_allocation();
        let mut now = 0u64;
        for _ in 0..2_000 {
            now += TICK_MS;
            out = alloc.split(600.0, DT, now);
            let asleep = out.by_id("solis2").unwrap().desired_sleep;
            let states = vec![
                fresh(out.target("solis"), out.target("solis")),
                fresh(0.0, 0.0).with_asleep(asleep),
                fresh(0.0, 0.0),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(
            out.by_id("solis2").unwrap().asleep,
            "precondition: solis2 is asleep"
        );

        // The Go window opens: charge regime, every bank must be woken.
        out = alloc.split_charge(DT, now, 0.0, true);
        assert!(
            !out.by_id("solis2").unwrap().desired_sleep,
            "the night charge never runs against a sleeping bank"
        );

        // Back to balance — asleep again once calm — then the lead goes dark.
        for _ in 0..2_000 {
            now += TICK_MS;
            out = alloc.split(600.0, DT, now);
            let states = vec![
                fresh(out.target("solis"), out.target("solis")),
                fresh(0.0, 0.0).with_asleep(true),
                fresh(0.0, 0.0),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(out.by_id("solis2").unwrap().asleep, "still asleep");
        for _ in 0..50 {
            now += TICK_MS;
            out = alloc.split(600.0, DT, now);
            let states = vec![
                InverterState::new(600.0, 600.0, false), // solis stops reporting
                fresh(0.0, 0.0).with_asleep(true),
                fresh(0.0, 0.0),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(
            !out.by_id("solis2").unwrap().desired_sleep,
            "a sleeper must never be the plant's only primary"
        );
    }

    /// The wake whose absence cost a kilowatt of import all evening on
    /// 2026-12-01: standby sleep put the standing primary to bed at 05:40,
    /// evening demand ran past what the awake group could deliver, and the
    /// reserve fired — but the sleeper stayed asleep until midnight, because
    /// the reserve-activity wake was guarded on `authority.available()`,
    /// which `observe` marks false for **every** sleeper (that is exactly how
    /// its watts leave the group limits). Reachability of a sleeper is the
    /// bus signal, never authority. Pinned here end to end: sleep on the
    /// quiet morning, sustained shortfall past the awake group's authority
    /// wakes the reserve **and** the sleeper, and the woken unit carries the
    /// overflow once its readings return.
    #[test]
    fn unmet_demand_past_the_awake_group_wakes_the_standing_sleeper() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.standby_sleep_after_ms = 10_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        // Quiet morning: the lead carries 800 W and the standby member sleeps.
        let mut out = alloc.idle_allocation();
        let mut now = 0u64;
        let mut asleep = false;
        for _ in 0..1_500 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            asleep |= out.by_id("solis2").unwrap().desired_sleep;
            let states = vec![
                fresh(out.target("solis"), out.target("solis")),
                fresh(0.0, 0.0).with_asleep(asleep),
                fresh(0.0, 0.0),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(
            out.by_id("solis2").unwrap().asleep,
            "precondition: solis2 is asleep and answers the bus at zero"
        );
        assert!(
            alloc.limits().discharge < 4_000.0,
            "and contributes nothing to it: {}",
            alloc.limits().discharge
        );

        // Evening: the loop leans on everything the awake plant has and the
        // grid stays 700 W off target. The reserve must engage — and wake the
        // standing unit with it.
        let mut woke = false;
        for _ in 0..1_500 {
            now += TICK_MS;
            let needed = alloc.limits().discharge;
            alloc.update_reserve(700.0, needed, now);
            out = alloc.split(needed, DT, now);
            if !out.by_id("solis2").unwrap().desired_sleep {
                woke = true;
            }
            let states = vec![
                fresh(out.target("solis"), out.target("solis")),
                // Physically asleep until the wake write lands — but answering.
                fresh(0.0, 0.0).with_asleep(!woke),
                fresh(out.target("solax"), out.target("solax")),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(
            alloc.engaged(),
            "sustained demand past the awake group engages the reserve"
        );
        assert!(
            woke,
            "and the same sustained shortfall demands the sleeper's wake"
        );

        // Past the boot margin its fresh readings rejoin the group and it
        // carries the overflow the lead alone could not.
        for _ in 0..1_000 {
            now += TICK_MS;
            let needed = alloc.limits().discharge;
            alloc.update_reserve(700.0, needed, now);
            out = alloc.split(needed, DT, now);
            let states = vec![
                fresh(out.target("solis"), out.target("solis")),
                fresh(out.target("solis2"), out.target("solis2")),
                fresh(out.target("solax"), out.target("solax")),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(
            out.target("solis2") > 100.0,
            "the woken member takes the overflow: {}",
            out.target("solis2")
        );
    }

    /// The guard the fix keeps: a sleeper the bus has lost entirely — the
    /// 22:21 shape, solis1 vanished from the stats bus while dark standby was
    /// off — must keep its sleep even with the reserve engaged. It is not the
    /// reason the reserve is engaged (its absence already sits out of the
    /// limits and the fill), and an unverifiable wake wish would be rewritten
    /// forever against a register nobody answers.
    #[test]
    fn a_sleeper_off_the_bus_stays_asleep_while_the_reserve_is_engaged() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis2").sleep_standby = true;
        let mut alloc = Allocator::new(cfg);
        alloc.engaged = true;
        mark_available(&mut alloc);

        let mut out = alloc.idle_allocation();
        for i in 0..100u64 {
            let now = (i + 1) * TICK_MS;
            let states = vec![
                fresh(800.0, 800.0),
                stale(0.0, 0.0).with_asleep(true), // asleep AND silent
                fresh(500.0, 500.0),
            ];
            alloc.observe(&states, now, DT);
            out = alloc.split(800.0, DT, now);
        }
        assert!(
            out.by_id("solis2").unwrap().desired_sleep,
            "the reserve is no reason to wake a bridge that answers nobody"
        );
    }

    /// A plant where the **bank** refuses, not one line: every sleep-capable
    /// primary is commanded and measures (almost) zero watts, forever, while
    /// the demand keeps asking. Once the whole group has been sitting at zero
    /// watts, sustained, the ordinary rule "keep the lead and the last one up
    /// warm" is no longer protection, it is 160 W of idling behind a dead
    /// battery. So dark standby sleeps even the lead, and wakes it — and only
    /// it, and only on the probe clock — to test the bank with real power.
    /// Pinned end to end: refuse → confirm → dark (both) → probe wakes the
    /// parity unit → still no watts → dark again. (Answering probe:
    /// `a_probe_that_gets_watts_ends_dark_standby`.)
    #[test]
    fn a_refusing_bank_goes_dark_and_even_the_lead_sleeps() {
        let mut alloc = Allocator::new(dark_plant());
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut out = alloc.idle_allocation();
        let mut asleep = [false, false];
        let mut dark_at = 0u64;

        // 1. Demand the bank will not serve, until the learner proves it.
        while !out.dark_standby && now < 15 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
            if out.dark_standby && dark_at == 0 {
                dark_at = now;
            }
        }
        assert!(
            out.dark_standby,
            "sustained group-wide collapse must go dark, stopped at {now}"
        );

        // 2. Deep in the dark (entry sits at ~5 min, the first probe window
        //    opens one period later): BOTH group members sleep — the lead
        //    exemption and the last-one-up exemption are exactly what dark
        //    standby lifts.
        for _ in 0..12_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(out.by_id("solis").unwrap().desired_sleep, "the lead too");
        assert!(out.by_id("solis2").unwrap().desired_sleep);
        assert!(asleep[0] && asleep[1], "and the devices followed");

        // What the live plant did at 22:16: the re-probe ladder climbs a
        // sleeping unit's estimate back toward its rating (its job is to
        // re-find capacity on a silent plant). Dark standby must never hand
        // that figure to the probe — whatever the learner believes, the
        // probe commands probe scale.
        alloc.inverters[0].authority.discharge.value = 3_000.0;
        alloc.inverters[0].authority.discharge.reprobe_high = 3_000.0;

        // 3. The probe window: the rotation-parity unit (epoch 0 → solis) is
        //    woken, and nothing else wakes.
        let probe_at = dark_at + 240_000 + 100_000;
        while now < probe_at {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            !out.by_id("solis").unwrap().desired_sleep,
            "the probe keeps the parity unit up"
        );
        assert!(
            out.by_id("solis2").unwrap().desired_sleep,
            "and nothing else wakes"
        );
        assert!(
            out.by_id("solis").unwrap().target <= DARK_PROBE_CAP_W + 30.0,
            "the probe commands probe scale, never the rating the ladder left behind: {}",
            out.by_id("solis").unwrap().target
        );
        assert!(out.dark_standby, "an unanswered probe does not end the dark");

        // 4. The window closes unanswered: back down, until the next probe.
        let close_at =
            dark_at + 240_000 + DARK_STANDBY_PROBE_HOLD_MS + 20_000;
        while now < close_at {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            out.by_id("solis").unwrap().desired_sleep,
            "an unanswered probe goes back to the dark"
        );
        assert!(out.dark_standby);
    }

    /// Dark standby is a battery story, but it must still respect the one
    /// physical rule: while the sun window is open the unit the PV array is
    /// wired to is never put off, latch or no latch — and kept warm it
    /// becomes the exit the latch can actually trust. A sleeper reports no
    /// sun (a remote-off MPPT reads nothing), so a dark latched while it is
    /// light out could otherwise sit straight through the following hours
    /// with only sleepers on the bus to notice; the warm PV unit is the awake
    /// witness whose `solar` reading `tick_dark_standby` already reads for
    /// its sunrise exit. Pinned end to end: refuse → dark → the PV unit stays
    /// warm through a whole probe window while its sibling sleeps → sun
    /// measured on the warm unit's input opens the latch. This plant has no
    /// HA feed and no site location, so it runs on the **failsafe tier**: the
    /// window is permanently open — the night-time angle, where the window
    /// closes and the *wake* at its dawn edge is the witness, is pinned by
    /// `dark_standby_never_holds_the_pv_unit_through_sunrise`.
    #[test]
    fn dark_standby_keeps_the_pv_unit_warm_and_its_sun_opens_the_latch() {
        let mut cfg = dark_plant();
        cfg.policy_mut("solis").pv = true;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut out = alloc.idle_allocation();
        let mut asleep = [false, false];
        let mut dark_at = 0u64;

        while !out.dark_standby && now < 15 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
            if out.dark_standby && dark_at == 0 {
                dark_at = now;
            }
        }
        assert!(out.dark_standby, "precondition: dark, stopped at {now}");

        // A whole probe window past the latch: the sleep-capable unit with no
        // sun on its input goes to bed; the PV unit stays awake through the
        // whole dark — warm, measured, refusing, and counting as the entry
        // witness and `other_up` the dark rules still need.
        let deep_at = dark_at + 240_000 + DARK_STANDBY_PROBE_HOLD_MS + 20_000;
        while now < deep_at {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            assert!(
                !asleep[0] && !out.by_id("solis").unwrap().desired_sleep,
                "dark standby may sleep the lead, but never the PV unit ({now})"
            );
            alloc.observe(&states, now, DT);
        }
        assert!(
            out.dark_standby && out.by_id("solis2").unwrap().desired_sleep,
            "the dark holds and the sleepless unit is genuinely behind it"
        );

        // The sun comes up. Measured on the one warm unit's input, it is the
        // exit dark standby can see: the latch opens at once and the sleeping
        // sibling is woken through the ordinary wish path.
        let deadline = now + 60_000;
        while out.dark_standby && now < deadline {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                fresh(out.target("solis"), 0.0).with_solar(400.0).with_asleep(false),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            !out.dark_standby,
            "sun on the always-warm PV unit ends the dark"
        );
        assert!(
            !out.by_id("solis").unwrap().desired_sleep,
            "and the PV unit never once wanted sleep through the whole dark"
        );
        // The standing member keeps its sleep: dark ending is not itself a
        // wake override — the ordinary rules are (charge window, lead turn,
        // plant running dry). What the sun exit changes is the plant it
        // wakes *into*: the harvest bridge was already warm to meet it.
        assert!(
            out.by_id("solis2").unwrap().desired_sleep,
            "no ordinary wake rule fired for the sleepless-sleeper in this window"
        );
    }

    /// The house: the coordinates `hosts/grafton-router/services/hass-rs.nix`
    /// gives Home Assistant — the same site the plant stands on.
    const SITE: (f64, f64) = (51.4964, -0.1224);

    /// The computed window must be good enough to *sleep on* — literally.
    /// Pinned against the printed almanac (London-area sunrise/sunset, ±10
    /// min of tolerance: the approximation itself is a minute or two, and
    /// `pv_sun_margin_ms` (15 min live) dwarfs any residual anyway). If this
    /// test ever fails, the fallback tier's clock is wrong — fix the math,
    /// don't widen the tolerance.
    #[test]
    fn the_computed_sun_window_tracks_the_almanac() {
        let check = |day_noon: u64, expect_rise_ms: u64, expect_set_ms: u64, label: &str| {
            let (rise, set) = sun_events(SITE.0, SITE.1, day_noon).expect("a window");
            let minutes = |a: u64, b: u64| (a.abs_diff(b)) / 60_000;
            assert!(
                minutes(rise, expect_rise_ms) <= 10,
                "{label}: sunrise {rise} off the almanac's {expect_rise_ms}"
            );
            assert!(
                minutes(set, expect_set_ms) <= 10,
                "{label}: sunset {set} off the almanac's {expect_set_ms}"
            );
            assert!(rise < set, "{label}: the window must open before it closes");
        };
        // 2026-12-02 ~12:00Z: almanac 07:40Z sunrise / 15:53Z sunset (GMT).
        check(1_796_212_800_000, 1_796_197_200_000, 1_796_226_780_000, "December");
        // 2026-06-21 ~12:00Z: almanac 03:43Z / 20:21Z on the UTC clock
        // (04:43 / 21:21 on the BST clock the almanac prints).
        check(1_782_043_200_000, 1_782_013_380_000, 1_782_073_260_000, "June");
        // Midday belongs to the window, the deep night does not, either season.
        let (rise, set) = sun_events(SITE.0, SITE.1, 1_796_212_800_000).unwrap();
        assert!(rise <= 1_796_212_800_000 && 1_796_212_800_000 <= set, "December noon");
        assert!(1_796_169_600_000 + 5 * 3_600_000 < rise, "December 05:00Z is dark");
        let (_rise, set) = sun_events(SITE.0, SITE.1, 1_782_043_200_000).unwrap();
        assert!(1_782_043_200_000 + 9 * 3_600_000 > set, "June 21:00Z is dark");
        // Polar edges, explicitly: midnight sun covers every instant (each
        // `now` recomputes its own nearest-noon window, so the pair always
        // brackets it); polar night is a window that is never open.
        let longyearbyen_june = 1_782_043_200_000u64;
        for hour in 0..24 {
            let now = longyearbyen_june - 12 * 3_600_000 + hour * 3_600_000;
            let (rise, set) = sun_events(78.2, 15.6, now).unwrap();
            assert!(rise <= now && now <= set, "polar day must cover {hour} h off noon");
        }
        assert_eq!(sun_events(78.2, 15.6, 1_796_212_800_000), Some((0, 0)), "polar night");
    }

    /// The reclaimed standby, pinned: the PV unit behaves like any other
    /// bridge overnight (its idle draw is worth taking back when nothing can
    /// be harvested), is woken inside the window margin **before** sunrise,
    /// stands by idle all day without ever being offered a sleep, and
    /// re-joins the ordinary rules once dusk-plus-margin has passed. The
    /// computed tier answers (no HA feed); a daily rotation keeps the other
    /// Solis leading all day so this unit genuinely stands by, exactly as on
    /// its live off-days.
    #[test]
    fn the_pv_unit_sleeps_at_night_and_is_warm_before_sunrise() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis").sleep_standby = true;
        cfg.policy_mut("solis").pv = true;
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.pv_solar_location = Some(SITE);
        cfg.pv_sun_margin_ms = 5 * 60 * 1_000;
        cfg.standby_sleep_after_ms = 10_000;
        cfg.lead_rotate_ms = 86_400_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        // June 23 2026: epoch day 20627, odd — solis2 leads from 00:00Z and
        // solis1 stands by the whole day, the live off-day shape.
        let day_start = 1_782_172_800_000u64;
        let (dawn, dusk) = sun_events(SITE.0, SITE.1, day_start + 12 * 3_600_000).unwrap();
        let margin = 5 * 60 * 1_000;

        let mut out = alloc.idle_allocation();
        let mut now = day_start + 3_600_000; // 01:00Z: deep night
        let mut asleep = [false, false];
        let mut slept_at_night = false;
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            if asleep[0] {
                slept_at_night = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(
            slept_at_night,
            "in the dark the PV unit sleeps like any other bridge — the idle draw is reclaimed"
        );

        // The only override this plant will ever use for it: the window.
        // Start outside the margin, cross into it, and the wake must land
        // between the margin and sunrise — never late.
        now = dawn - margin - 60_000;
        let mut wake_at = u64::MAX;
        for _ in 0..12_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            if wake_at == u64::MAX && !asleep[0] {
                wake_at = now;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(
            dawn - margin <= wake_at && wake_at < dawn,
            "woken inside the window margin, before sunrise: wake {wake_at}, dawn {dawn}, margin {margin}"
        );
        assert!(!out.by_id("solis2").unwrap().desired_sleep, "the lead was never slept");

        // All day: idle, calm, far from its lead turn — the exact state that
        // used to earn a sleep — and warm, every tick.
        now = day_start + 12 * 3_600_000;
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            assert!(
                !out.by_id("solis").unwrap().desired_sleep,
                "the sun is out ({now}) and the harvest bridge is never offered a sleep"
            );
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }

        // The window's dusk side: inside the margin the bridge stays warm
        // whatever the idle clock says…
        now = dusk + 10_000;
        for _ in 0..12_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            assert!(
                !out.by_id("solis").unwrap().desired_sleep,
                "still dusk-plus-margin ({now})"
            );
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        // …and past it, ordinary standby rules resume: the next quiet ten
        // minutes put it to bed for the night.
        now = dusk + margin + 30_000;
        let mut slept_after_dusk = false;
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            if asleep[0] {
                slept_after_dusk = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(slept_after_dusk, "night, again: the ordinary rules take the PV unit back");
    }

    /// The ladder, rung by rung — Home Assistant outranks the failsafe, and
    /// in both directions: a fresh feed that says *night* lets the PV unit
    /// sleep even with no site coordinates written down (the failsafe-open
    /// answer never blocks a real source), and a fresh feed that says *sun
    /// up* keeps it warm past everything the plant's own books can see.
    #[test]
    fn the_ha_sun_feed_outranks_the_failsafe_in_both_directions() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis").sleep_standby = true;
        cfg.policy_mut("solis").pv = true;
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.standby_sleep_after_ms = 10_000;
        cfg.lead_rotate_ms = 86_400_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        let day_start = 1_782_172_800_000u64; // June 23 2026, odd day: solis2 leads
        let mut now = day_start + 3_600_000; // 01:00Z
        let mut out;
        let mut asleep = [false, false];

        // No feed, no location: the failsafe holds it warm forever.
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep = [
                out.by_id("solis").unwrap().desired_sleep,
                out.by_id("solis2").unwrap().desired_sleep,
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(!asleep[0], "precondition: the failsafe keeps it warm");

        // HA says: sun rises tomorrow 08:00Z, sets tomorrow 16:00Z — so the
        // next event is a sunrise and the sun is down. A night the feed
        // *knows* is not the night the plant has to assume.
        let rising = 1_782_259_200_000u64; // June 24 08:00Z
        let setting = 1_782_288_000_000u64; // June 24 16:00Z
        alloc.set_sun_feed(rising, setting, now - 60_000);
        let mut slept = false;
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep = [
                out.by_id("solis").unwrap().desired_sleep,
                out.by_id("solis2").unwrap().desired_sleep,
            ];
            if asleep[0] {
                slept = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(slept, "a fresh HA night is a night: the PV unit sleeps");

        // HA now says the setting comes *first* — sun is up (as fiction, at
        // 01:00Z, for the ladder's sake). The feed alone holds it warm.
        alloc.set_sun_feed(rising, now + 30 * 60_000, now - 10_000);
        let mut woke = false;
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep = [
                out.by_id("solis").unwrap().desired_sleep,
                out.by_id("solis2").unwrap().desired_sleep,
            ];
            if !asleep[0] {
                woke = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(woke, "a fresh HA day is a day: the PV unit is warm, feed-only");
    }

    /// The two local tiers trade places on *freshness*, never on faith: a
    /// stale HA feed (a restart, an evening of REST-API trouble) falls
    /// through to the computed window, and a fresh one outranks it even
    /// where they disagree. This is what makes "MR must run independently of
    /// HA" a property rather than a hope — and its converse: when HA is
    /// answering, HA is the boss.
    #[test]
    fn a_stale_sun_feed_falls_through_to_the_computed_window() {
        let mut cfg = tandem_plant();
        cfg.policy_mut("solis").sleep_standby = true;
        cfg.policy_mut("solis").pv = true;
        cfg.policy_mut("solis2").sleep_standby = true;
        cfg.pv_solar_location = Some(SITE);
        cfg.standby_sleep_after_ms = 10_000;
        cfg.lead_rotate_ms = 86_400_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        let day_start = 1_782_172_800_000u64; // June 23 2026, solis2's day
        let mut now = day_start + 3_600_000; // 01:00Z
        let mut out;
        let mut asleep = [false, false];

        // A FRESH feed that says the sun is up — though the computed window
        // for this site says midnight, and is right. HA is the boss while
        // HA is answering: the bridge stays warm on a feed the plant cannot
        // second-guess.
        alloc.set_sun_feed(1_782_259_200_000, now + 30 * 60_000, now - 60_000);
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            assert!(
                !out.by_id("solis").unwrap().desired_sleep,
                "a fresh HA 'sun up' outranks the computed night ({now})"
            );
            asleep = [
                out.by_id("solis").unwrap().desired_sleep,
                out.by_id("solis2").unwrap().desired_sleep,
            ];
            alloc.observe(&states, now, DT);
        }

        // The feed ages past `SUN_FEED_MAX_AGE_MS` without a refresh — the
        // controller's pump missed its polls (HA down). The computed tier
        // takes the wheel, and the night becomes a night again.
        alloc.set_sun_feed(1_782_259_200_000, now + 30 * 60_000, now - SUN_FEED_MAX_AGE_MS - 60_000);
        let mut slept = false;
        for _ in 0..3_000 {
            now += TICK_MS;
            out = alloc.split(800.0, DT, now);
            let states: Vec<InverterState> = out
                .targets()
                .iter()
                .enumerate()
                .map(|(index, t)| {
                    let state = fresh(*t, *t);
                    if index < 2 {
                        state.with_asleep(asleep[index])
                    } else {
                        state
                    }
                })
                .collect();
            asleep = [
                out.by_id("solis").unwrap().desired_sleep,
                out.by_id("solis2").unwrap().desired_sleep,
            ];
            if asleep[0] {
                slept = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(slept, "a stale feed is no feed: the computed window runs the night");
    }

    /// The hole this whole feature closes, pinned at its worst angle: a
    /// dark latch that formed at night — when the PV unit *is* allowed to
    /// sleep, dark included — must not swallow the next morning. The window
    /// wake pins the PV unit awake **even while the latch holds**, and it is
    /// the awake one whose `solar` reading the exit reads: a sleeper reports
    /// no sun, so without the window wake a dusk-or-night latch could sit
    /// through an entire sunrise with nobody on the bus to notice.
    #[test]
    fn dark_standby_never_holds_the_pv_unit_through_sunrise() {
        let mut cfg = dark_plant();
        cfg.policy_mut("solis").pv = true;
        cfg.pv_solar_location = Some(SITE);
        cfg.pv_sun_margin_ms = 5 * 60 * 1_000;
        cfg.lead_rotate_ms = 86_400_000;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        // A night drive: June 23 2026 from 00:00Z, the bank refusing.
        let day_start = 1_782_172_800_000u64;
        let (dawn, _) = sun_events(SITE.0, SITE.1, day_start + 12 * 3_600_000).unwrap();
        let mut now = day_start;
        let mut out = alloc.idle_allocation();
        let mut asleep = [false, false];
        let mut dark_at = 0u64;
        while !out.dark_standby && now < day_start + 15 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
            if out.dark_standby && dark_at == 0 {
                dark_at = now;
            }
        }
        assert!(out.dark_standby, "precondition: dark at {now}");

        // Deep in the night's dark: the PV unit sleeps too — no light to
        // lose, and dark standby takes the whole group.
        let deep_at = dark_at + 240_000 + DARK_STANDBY_PROBE_HOLD_MS + 20_000;
        let mut pv_slept_in_dark = false;
        while now < deep_at {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            if asleep[0] {
                pv_slept_in_dark = true;
            }
            alloc.observe(&states, now, DT);
        }
        assert!(
            pv_slept_in_dark,
            "the night's dark takes the PV unit too — the standby draw is reclaimed"
        );
        assert!(out.dark_standby, "an unanswered probe holds the latch");

        // Sunrise arrives inside the margin: the window wake pulls the PV
        // unit up *while the latch still holds* — the one thing the dark
        // rules' own exemptions never did for it.
        while now < dawn - 10_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            !out.by_id("solis").unwrap().desired_sleep,
            "the window outranks the dark: the harvest bridge is woken before sunrise"
        );

        // And once it is awake and reporting light on its input, the exit
        // finally has a witness: the latch opens, and it opens on the sun —
        // not on luck about which unit a probe happened to wake.
        let deadline = now + 60_000;
        while out.dark_standby && now < deadline {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                fresh(out.target("solis"), 0.0).with_solar(400.0).with_asleep(asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            !out.dark_standby,
            "the woken PV unit's own sun reading ends the dark"
        );
        assert!(!out.by_id("solis").unwrap().desired_sleep, "and it stays warm all morning");

        // The morning holds: solis2 led this epoch day, so the ordinary
        // rules keep the (now-warm) lead up regardless, and solis1's warmth
        // is owed to the window, not to luck. What must NOT happen is a
        // relapse — the dark must not re-form behind a rising sun, and the
        // harvest bridge must never be offered a sleep while it is light.
        // (The night-side reclamation — the ordinary rules taking a bridge
        // back once the window closes — is pinned by the night tests.)
        let deadline = now + DARK_STANDBY_PROBE_HOLD_MS + 60_000;
        while now < deadline {
            now += TICK_MS;
            out = alloc.split(0.0, DT, now);
            let states = vec![
                fresh(out.target("solis"), 0.0).with_solar(400.0).with_asleep(asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            assert!(
                !out.by_id("solis").unwrap().desired_sleep,
                "morning: the sun window holds the harvest bridge warm ({now})"
            );
            assert!(
                !out.dark_standby,
                "no relapse into dark behind a measured sun ({now})"
            );
            alloc.observe(&states, now, DT);
        }
    }

    /// The other side of the probe: the battery answers — real watts sustained
    /// — and dark standby ends at once: the plant warms up and the ordinary
    /// fill takes over again (the woken lead is commanded, the sleeping
    /// sibling is being woken by the normal rules).
    #[test]
    fn a_probe_that_gets_watts_ends_dark_standby() {
        let mut alloc = Allocator::new(dark_plant());
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut out = alloc.idle_allocation();
        let mut asleep = [false, false];
        let mut dark_at = 0u64;

        while !out.dark_standby && now < 15 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
            if out.dark_standby {
                dark_at = now;
                break;
            }
        }
        assert!(out.dark_standby, "precondition: dark");

        // The probe opens and this time the woken unit delivers 300 W.
        let answer_at = dark_at + 240_000 + 100_000;
        while now < answer_at {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        let deadline = now + 120_000;
        while out.dark_standby && now < deadline {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            // The woken unit answers everything it is asked: a battery back
            // in service, not a half-refusal.
            let states = vec![
                fresh(out.target("solis"), out.target("solis"))
                    .with_solar(0.0)
                    .with_asleep(asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            !out.dark_standby,
            "watts from the probe end the dark, at {now} (dark was {dark_at})"
        );
        assert!(!asleep[0], "the answering lead stays up");
        assert!(
            out.by_id("solis").unwrap().target > 100.0,
            "and is commanded again: {}",
            out.by_id("solis").unwrap().target
        );
        // Beyond this instant the ordinary policy rules: the plant answers,
        // the reserve state machine re-decides on its own hysteresis, and the
        // sibling follows whichever of those wants it up next — all pinned
        // by the standby tests above.
    }

    /// The charge regime outranks the dark latch outright: whatever the
    /// learner concluded about refusal, the Go window must find **every**
    /// bank awake and ready to take its share of the cheap power. One charge
    /// tick clears the latch and every wish.
    #[test]
    fn the_charge_window_lifts_the_dark_latch() {
        let mut alloc = Allocator::new(dark_plant());
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut out = alloc.idle_allocation();
        let mut asleep = [false, false];
        while !out.dark_standby && now < 15 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                refused(out.target("solis"), asleep[0]),
                refused(out.target("solis2"), asleep[1]),
                fresh(out.target("solax"), out.target("solax")),
            ];
            asleep[0] = out.by_id("solis").unwrap().desired_sleep;
            asleep[1] = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(out.dark_standby, "precondition: dark");

        now += TICK_MS;
        let out = alloc.split_charge(DT, now, 0.0, true);
        assert!(!out.dark_standby, "the window ends the latch on the spot");
        assert!(!out.by_id("solis").unwrap().desired_sleep);
        assert!(!out.by_id("solis2").unwrap().desired_sleep);
    }

    /// Entry needs the collapse to be **proven and total**: a unit that is
    /// happily answering is not refusing, and a plant running on one healthy
    /// primary plus a sick sibling never goes dark — the sick one sleeps by
    /// the ordinary idle rules (or stays warm because it is the only one up),
    /// and the healthy one keeps working. Only the whole group lying on the
    /// floor together is the bank's verdict, not anybody's bad afternoon.
    #[test]
    fn a_plant_that_is_answering_never_goes_dark() {
        let mut alloc = Allocator::new(dark_plant());
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut ever_dark = false;
        for _ in 0..(12 * 60 * 1000 / TICK_MS as u32) {
            now += TICK_MS;
            let out = alloc.split(1_500.0, DT, now);
            // The lead serves everything; the sibling idles at its ceiling.
            let states = vec![
                fresh(out.target("solis"), out.target("solis")).with_solar(0.0),
                fresh(0.0, 0.0).with_solar(0.0),
                fresh(out.target("solax"), out.target("solax")),
            ];
            alloc.observe(&states, now, DT);
            ever_dark |= out.dark_standby;
        }
        assert!(!ever_dark, "one answering primary rules the refusal out");
    }

    /// The 22:21 shape, pinned. The latch released on an answered probe, the
    /// sibling vanished from the stats bus while still remote-off, and entry
    /// then demanded every sleeper AWAKE and measured — so it could never
    /// re-form and the punching lead sat warm, commanding its ladder's full
    /// rating into a sagging bank, forever. The bank is shared: one awake
    /// member measured refusing proves the refusal for a sleeping (even
    /// unreachable) sibling. Witness + off-siblings must be enough to go
    /// dark again — and while dark, the probe commands probe scale, never
    /// the re-probe ladder's climb.
    #[test]
    fn an_unreachable_sleeping_sibling_does_not_block_the_latch_refusing_member_needs() {
        let mut alloc = Allocator::new(dark_plant());
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut out = alloc.idle_allocation();
        let mut solis2_asleep = false;
        let mut dark_at = 0u64;

        // solis never comes back: remote-off AND silent on the bus (every
        // wake write times out). solis2 is awake and refuses.
        while !out.dark_standby && now < 12 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                InverterState::new(out.target("solis"), 9.0, false).with_asleep(true).with_solar(0.0),
                refused(out.target("solis2"), solis2_asleep),
                fresh(out.target("solax"), out.target("solax")),
            ];
            solis2_asleep = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
            if out.dark_standby {
                dark_at = now;
                break;
            }
        }
        assert!(
            out.dark_standby,
            "the refusing witness plus an off sibling must re-form the latch (solis2 refused alone for {now} ms)"
        );

        // Past the window's first minute (90 s boot margin) the rotation
        // picks the only dependable member — solis2 — as lead and probe, so
        // the wake goes to the bridge that can actually answer, and what it
        // is commanded is capped to probe scale, not the ladder's rating.
        let probe_at = dark_at + 240_000 + 100_000;
        while now < probe_at {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                InverterState::new(out.target("solis"), 9.0, false).with_asleep(true).with_solar(0.0),
                refused(out.target("solis2"), solis2_asleep),
                fresh(out.target("solax"), out.target("solax")),
            ];
            solis2_asleep = out.by_id("solis2").unwrap().desired_sleep;
            alloc.observe(&states, now, DT);
        }
        assert!(
            !solis2_asleep,
            "the probe wakes the one dependable bridge"
        );
        assert!(
            out.by_id("solis2").unwrap().target <= DARK_PROBE_CAP_W + 30.0,
            "and commands it probe scale, not the rating: {}",
            out.by_id("solis2").unwrap().target
        );
    }

    /// The post-restart shape of that same 22:21 failure. The relay came
    /// back up while solis1 was still deaf on the stats bus, so 43007 had
    /// never been read and the driver defaulted it AWAKE. An unreachable
    /// member can neither witness refusal nor contradict it — it must be
    /// entry-neutral, not a blocker — and it must never be wished to sleep
    /// either: `sleep_loop` writes whenever the wish differs from the
    /// register's last-known value, so wishing an unreachable unit to sleep
    /// is a write-retry storm against a bus that cannot answer.
    #[test]
    fn a_never_read_unreachable_member_is_entry_neutral_and_never_written() {
        let mut alloc = Allocator::new(dark_plant());
        mark_available(&mut alloc);
        let mut now = 0u64;
        let mut out = alloc.idle_allocation();
        while !out.dark_standby && now < 12 * 60 * 1_000 {
            now += TICK_MS;
            out = alloc.split(1_500.0, DT, now);
            let states = vec![
                // solis: never answers, never asleep (nothing read it), zero
                // authority — the exact post-restart telemetry of a dead lane.
                InverterState::new(out.target("solis"), 9.0, false).with_solar(0.0),
                refused(out.target("solis2"), false),
                fresh(out.target("solax"), out.target("solax")),
            ];
            alloc.observe(&states, now, DT);
        }
        assert!(
            out.dark_standby,
            "a refusing witness plus an unreachable, never-read sibling must go dark (refused alone for {now} ms)"
        );
        assert!(
            !out.by_id("solis").unwrap().desired_sleep,
            "and the unreachable member must not be wished to sleep — that wish would \
             become a write storm against a lane that cannot answer: register state and \
             wish must agree by construction"
        );
    }

    /// The owner's rule for the Octopus Go window (2026-11-30): the night
    /// charge runs **both** Solises at full rate simultaneously — filling the
    /// bank inside the short cheap window outranks the fixed losses the
    /// balance-mode rule trades against. The lead rotation must never
    /// serialise this path.
    #[test]
    fn the_go_window_charges_both_group_members_at_full_rate() {
        let mut alloc = Allocator::new(tandem_plant());
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }

        // Both at their own ceiling, in the same tick.
        assert!(
            out.target("solis") < -3_500.0,
            "solis charging at its limit while the window runs: {}",
            out.target("solis")
        );
        assert!(
            out.target("solis2") < -2_900.0,
            "solis2 charging at its own limit **at the same time**: {}",
            out.target("solis2")
        );
    }

    /// The other half: the gap that *caused* the collapse. At startup the split
    /// hands the plant its demand straight away, while the inverter's own loop
    /// still has to wind its nudge up through the inverter's meter-driven
    /// current control. That is seconds, and it is not a refusal.
    #[test]
    fn a_command_the_plant_has_not_had_time_to_act_on_is_not_a_refusal() {
        let mut alloc = Allocator::new(plant());
        let mut now = 0;

        // 5 s of "asked for 3.6 kW, still sitting at 50 W" — the start-up race.
        for _ in 0..500 {
            now += TICK_MS;
            alloc.observe(&[fresh(3_600.0, 50.0), stale(0.0, 0.0)], now, DT);
        }
        assert!(
            alloc.limits().discharge > 3_000.0,
            "the grace window must not have collapsed it, got {}",
            alloc.limits().discharge
        );

        // The grace is a head start, not a pardon: a plant that still will not
        // move after half a minute has told us what it can do.
        for _ in 0..3_500 {
            now += TICK_MS;
            alloc.observe(&[fresh(3_600.0, 50.0), stale(0.0, 0.0)], now, DT);
        }
        assert!(
            alloc.limits().discharge < 400.0,
            "a real refusal is still learned, got {}",
            alloc.limits().discharge
        );
    }

    /// With one inverter the reserve logic must simply never fire: the plant
    /// still regulates on the primary alone.
    #[test]
    fn a_single_inverter_plant_still_allocates() {
        let mut cfg = plant();
        cfg.inverters.truncate(1);
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        alloc.update_reserve(5_000.0, 3_600.0, 10_000);
        assert!(!alloc.engaged());
        let out = settle(&mut alloc, 1_200.0, 1_000);
        assert_eq!(out.target("solis"), 1_200.0);
        assert_eq!(out.inverters.len(), 1);
        assert!(out.inverters[0].primary);
        assert_eq!(out.state, ReserveState::PrimaryOnly);
        assert_eq!(out.reserve_share, 0.0);
    }

    /// The AC breaker cap clamps **both** directions of the plant's authority,
    /// so the central PID can never command past the shared coupling breaker.
    /// Clamping here (not just the targets) is what stops the shortfall being
    /// read as the battery refusing power.
    #[test]
    fn the_ac_cap_clamps_both_directions_of_the_plant_limits() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 5_000.0;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        let limits = alloc.limits();
        // Both Solises awake give 6600 W of discharge authority (and the same
        // two banks able to absorb) — proven uncapped by
        // `the_primary_group_runs_the_lead_alone_below_its_authority`. With the
        // breaker at 5000 W, the clamp is what binds, in both directions.
        assert_eq!(limits.discharge, 5_000.0, "{limits:?}");
        assert_eq!(limits.charge, 5_000.0, "{limits:?}");
    }

    /// The grid-import cap (`MR_MAX_GRID_IMPORT`) bounds **only** the charge
    /// (import) direction: the plant may never pull more than this from the
    /// grid, yet its export authority is untouched and still answers to
    /// `MR_MAX_AC_POWER` alone. This is what distinguishes it from the AC
    /// breaker cap, which clamps both directions.
    #[test]
    fn the_grid_import_cap_clamps_only_the_charge_direction() {
        let mut cfg = tandem_plant();
        cfg.max_grid_import = 5_000.0;
        let mut alloc = Allocator::new(cfg);
        mark_available(&mut alloc);

        let limits = alloc.limits();
        // Import is capped to 5000 W, but discharge stays at the full learned
        // 6600 W of the two awake Solises — export is not bound by this cap.
        assert_eq!(limits.charge, 5_000.0, "{limits:?}");
        assert_eq!(limits.discharge, 6_600.0, "{limits:?}");
    }

    /// The night charge is pure import, so it answers to the *tighter* of
    /// `MR_MAX_AC_POWER` and `MR_MAX_GRID_IMPORT`: with the breaker at 7000 W
    /// and the import cap at 6000 W, the summed charge never exceeds 6000 W.
    #[test]
    fn the_night_charge_respects_the_tighter_import_cap() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 7_000.0;
        cfg.max_grid_import = 6_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }

        let total: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            total <= 6_000.0 + 1.0,
            "the night charge must respect the import cap: {total} W"
        );
        assert!(
            total > 5_900.0,
            "the import cap should bind exactly, not the looser 7 kW breaker: {total} W"
        );
    }

    /// The **grid-import governor** closes the loop the static cap cannot: the
    /// plant's own charge is the one import term it commands, so when the
    /// *measured* grid power climbs over `MR_MAX_GRID_IMPORT` (house load has
    /// risen — the kettle), the night charge is walked back to pull the net
    /// import under the ceiling. House load flows through the meter regardless;
    /// this is the controllable half of staying under 16000 W.
    #[test]
    fn the_grid_import_governor_backs_the_charge_off_over_the_cap() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 0.0; // no breaker cap: let the governor be the lever
        cfg.max_grid_import = 5_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        // Phase A: grid clear of the cap → charge reaches its full desire.
        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        let full: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            full > 4_000.0,
            "should be charging at the cap-scaled desire: {full} W"
        );

        // Phase B: a load pushes the meter over the cap → the charge retreats.
        for _ in 0..600 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 6_000.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        let trimmed: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            trimmed < full * 0.8,
            "over-cap grid power must back the charge off: {full} -> {trimmed} W"
        );
    }

    /// The other half of the request — "bring it back up when able": once the
    /// load drops and headroom returns, the governor ramps the charge back
    /// toward full.
    #[test]
    fn the_grid_import_governor_restores_the_charge_when_headroom_returns() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 0.0;
        cfg.max_grid_import = 5_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        // Drive to full, then over the cap to back it off.
        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        for _ in 0..600 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 6_000.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        let low: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();

        // Load leaves: the meter reads well under the cap → charge climbs back.
        for _ in 0..4_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        let restored: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            restored > low + 1_000.0,
            "headroom must restore the charge: {low} -> {restored} W"
        );
    }

    /// A stale grid meter must not move the budget: the open-loop charge
    /// never *stops* for a stale reading, it just freezes the governor at its
    /// last allowance rather than integrating blind on power nobody measured.
    #[test]
    fn the_grid_import_governor_holds_on_a_stale_meter() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 0.0;
        cfg.max_grid_import = 5_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        // Over the cap, but the meter is stale → headroom never moves, charge
        // reaches full exactly as if the cap were absent.
        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 9_000.0, false);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }
        let total: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            total > 4_000.0,
            "a stale meter must freeze the governor at the capped charge, not trim it: {total} W"
        );
    }

    /// The cap is opt-in: `0` leaves the plant's authority at its full learned
    /// value, so a plant wired across separate circuits behaves untouched.
    #[test]
    fn no_ac_cap_leaves_the_plant_limits_at_full_authority() {
        let mut alloc = Allocator::new(tandem_plant());
        mark_available(&mut alloc);
        assert_eq!(alloc.limits().discharge, 6_600.0);
    }

    /// The night charge — the regime that tripped the 32 A breaker on
    /// 2026-12-02/03 — scales every bank down together when their summed
    /// import would exceed `MR_MAX_AC_POWER`. All banks still charge (filling
    /// every bank inside the cheap window is the whole point); they just charge
    /// slower, and the total stays under the breaker.
    #[test]
    fn the_go_night_charge_is_capped_and_split_proportionally() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 7_000.0;
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }

        // Uncapped this plant wants 3600 + 3000 + 1000 = 7600 W; the cap is 7 kW.
        let total: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            total <= 7_000.0 + 1.0,
            "the night charge must not exceed the AC breaker: {total} W"
        );
        assert!(
            total > 6_900.0,
            "the cap should bind exactly, not merely shave: {total} W"
        );

        // Every bank keeps charging, all scaled by the same 7000/7600 factor.
        let scale = 7_000.0 / 7_600.0;
        assert!(
            (out.target("solis") + 3_600.0 * scale).abs() < 1.0,
            "solis scaled with the group: {:?}",
            out.targets()
        );
        assert!(
            (out.target("solis2") + 3_000.0 * scale).abs() < 1.0,
            "solis2 scaled with the group: {:?}",
            out.targets()
        );
        assert!(
            (out.target("solax") + 1_000.0 * scale).abs() < 1.0,
            "the reserve is not dropped, only slowed: {:?}",
            out.targets()
        );
    }

    /// Below the cap the night charge is untouched: it runs every bank at its
    /// own rate exactly as before the breaker limit existed.
    #[test]
    fn a_night_charge_under_the_ac_cap_is_left_alone() {
        let mut cfg = tandem_plant();
        cfg.max_ac_power = 20_000.0; // far above what the plant can ask for
        let mut alloc = Allocator::new(cfg);
        let mut now = 0;
        alloc.observe(
            &[fresh(0.0, 0.0), fresh(0.0, 0.0), fresh(0.0, 0.0)],
            now,
            DT,
        );

        let mut out = alloc.idle_allocation();
        for _ in 0..5_000 {
            now += TICK_MS;
            out = alloc.split_charge(DT, now, 0.0, true);
            let states: Vec<InverterState> = out.targets().iter().map(|t| fresh(*t, *t)).collect();
            alloc.observe(&states, now, DT);
        }

        let total: f64 = out.targets().iter().map(|t| -t.min(0.0)).sum();
        assert!(
            (total - 7_600.0).abs() < 1.0,
            "a generous cap must not shrink the charge: {total} W"
        );
    }
}
