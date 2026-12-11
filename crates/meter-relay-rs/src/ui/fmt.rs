//! Number formatting, ported 1:1 from the Solid dashboard so every reading
//! renders with the same digits and the same em-dash for absent data.

use crate::allocation::ReserveState;

/// Formats a finite reading; non-finite (NaN from a retired phantom register)
/// renders as the honest em-dash.
pub fn fmt(value: f64, digits: usize) -> String {
    if !value.is_finite() {
        return "—".into();
    }
    format!("{value:.digits$}")
}

/// Formats a reading this device may not report at all.
pub fn fmt_opt(value: Option<f64>, digits: usize) -> String {
    match value {
        Some(v) if v.is_finite() => format!("{v:.digits$}"),
        _ => "—".into(),
    }
}

/// UTC HH:MM for an epoch-ms instant — the clock the relay's own logs run on.
pub fn utc_hm(ms: u64) -> String {
    let secs = ms / 1000;
    let h = (secs / 3600) % 24;
    let m = (secs / 60) % 60;
    format!("{h:02}:{m:02}")
}

pub fn reserve_label(state: ReserveState) -> &'static str {
    match state {
        ReserveState::PrimaryOnly => "standing by",
        ReserveState::Waking => "needs help",
        ReserveState::Reserve => "engaged",
        ReserveState::SocFloor => "at SOC floor",
        ReserveState::Charging => "charging",
    }
}

/// daisyUI badge tone per reserve state, shared by the header chip and the
/// Reserve panel so the two never disagree.
pub fn reserve_badge_class(state: ReserveState) -> &'static str {
    match state {
        ReserveState::PrimaryOnly => "badge-ghost",
        ReserveState::Waking => "badge-warning",
        ReserveState::Reserve => "badge-success",
        ReserveState::SocFloor => "badge-warning",
        ReserveState::Charging => "badge-info",
    }
}

pub fn reserve_detail(state: ReserveState) -> &'static str {
    match state {
        ReserveState::PrimaryOnly => {
            "The lead primary inverter is covering the whole demand — below its authority one unit runs, because an operating inverter pays fixed losses whatever it carries. The other group member stands by for overflow, and the lead role swaps hourly to spread the wear. The reserve is not asked for anything."
        }
        ReserveState::Waking => {
            "Demand has been beyond the primary group's summed authority (the lead first, the other member on the overflow) for the wake delay. The reserve is about to take the remainder."
        }
        ReserveState::Reserve => {
            "The primary group is at the limit it has been observed to deliver, so the reserve is covering the rest of the demand."
        }
        ReserveState::SocFloor => {
            "Every reserve inverter is at or below its state-of-charge floor (MR_<ID>_MIN_SOC) or has stopped reporting, so none of them is discharged. They are refilled in the Octopus Go window."
        }
        ReserveState::Charging => {
            "Octopus Go window: every bank is charged from cheap grid energy, capped by the authority each has been observed to accept."
        }
    }
}
