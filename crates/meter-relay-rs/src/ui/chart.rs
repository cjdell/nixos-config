//! The power chart. The Solid original draws `<svg viewBox="0 0 100 100"
//! preserveAspectRatio="none">` polylines — no chart library — so the port
//! keeps the exact same geometry maths in Rust: every series is normalised
//! against the shared min/max of the whole window, the x axis is sample
//! index, and `vector-effect: non-scaling-stroke` keeps the line weight fixed
//! while the viewBox stretches.

use dioxus::prelude::*;

use crate::telemetry::StatusSnapshot;

use super::fmt::fmt;
use super::tip::Tip;

/// One colour per inverter, in priority order. A third (or fourth) inverter
/// gets its own line without any change here.
const PALETTE: [&str; 5] = ["#34d399", "#fbbf24", "#f472b6", "#60a5fa", "#c084fc"];

struct Series {
    label: String,
    color: &'static str,
    style: String,
    values: Vec<f64>,
    tip: Option<String>,
}

/// The shared vertical bounds: every series against the whole window's
/// min/max, padded 10 % of the span (minimum span 1 W so a flat line still
/// has a range), or the ±100 default when there is no history yet.
fn bounds(series: &[Series]) -> (f64, f64) {
    let mut min = f64::INFINITY;
    let mut max = f64::NEG_INFINITY;
    for s in series {
        for &v in &s.values {
            if v < min {
                min = v;
            }
            if v > max {
                max = v;
            }
        }
    }
    if min.is_infinite() {
        return (-100.0, 100.0);
    }
    let span = (max - min).max(1.0);
    (min - span * 0.1, max + span * 0.1)
}

/// The polyline for one series as an SVG path string: x is the sample index
/// scaled to 0..100, y the value scaled to 100..0 (SVG y grows down).
fn path(values: &[f64], min: f64, max: f64) -> String {
    if values.len() < 2 {
        return String::new();
    }
    let range = (max - min).max(1.0);
    values
        .iter()
        .enumerate()
        .map(|(index, &value)| {
            let x = (index as f64 / (values.len() - 1) as f64) * 100.0;
            let y = 100.0 - ((value - min) / range) * 100.0;
            format!(
                "{}{:.2},{:.2}",
                if index == 0 { "M" } else { "L" },
                x,
                y
            )
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// The zero line's y, in the same 0..100 space, so import above / export
/// below stays legible at any bounds.
fn zero_y(min: f64, max: f64) -> f64 {
    let range = (max - min).max(1.0);
    100.0 - ((0.0 - min) / range) * 100.0
}

#[component]
pub fn PowerChart(history: Signal<Vec<StatusSnapshot>>) -> Element {
    let hist = history.cloned();
    let latest = hist.last();

    // Series order is fixed: grid, demand, then one line per inverter in
    // priority order, labelled by the register its loop steers by.
    let inverters: Vec<_> = latest.map(|l| l.inverters.clone()).unwrap_or_default();
    let mut series = Vec::with_capacity(2 + inverters.len());
    series.push(Series {
        label: String::from("Grid (meter)"),
        color: "#38bdf8",
        style: String::from("background: #38bdf8"),
        values: hist.iter().map(|h| h.central.grid_power).collect(),
        tip: Some(
            String::from("Actual power at the grid meter: above the zero line = importing, below = exporting."),
        ),
    });
    series.push(Series {
        label: String::from("Demand"),
        color: "#a78bfa",
        style: String::from("background: #a78bfa"),
        values: hist.iter().map(|h| h.central.pid.output).collect(),
        tip: Some(
            String::from("Total inverter power the relay is requesting: the plant is filled lead-first — the current lead up to its authority, then the group's other member, then the reserve."),
        ),
    });
    for (index, inverter) in inverters.iter().enumerate() {
        let label = format!(
            "{} {}",
            inverter.name,
            if inverter.power_source == "ac" {
                "AC port"
            } else {
                "battery"
            }
        );
        let tip = if inverter.primary {
            "A primary-group bank. Exactly one of them leads below its authority (the role swaps hourly); the other carries only the overflow. Above the zero line = discharging, below = charging."
        } else {
            "A reserve: asked to discharge only for what the primary group cannot cover, and to absorb the surplus it cannot take."
        };
        series.push(Series {
            label,
            color: PALETTE[index % PALETTE.len()],
            style: format!("background: {}", PALETTE[index % PALETTE.len()]),
            // The series the loop steers by, so the plot and the panel agree.
            values: hist
                .iter()
                .map(|h| {
                    h.inverters
                        .iter()
                        .find(|inv| inv.id == inverter.id)
                        .map_or(0.0, |inv| inv.control_power)
                })
                .collect(),
            tip: Some(String::from(tip)),
        });
    }

    let (min, max) = bounds(&series);
    let zero = zero_y(min, max);
    let max_label = fmt(max, 0);
    let min_label = fmt(min, 0);

    rsx! {
        div { class: "chart-wrap",
            div { class: "chart-legend",
                for s in &series {
                    span { class: "legend-item",
                        i { style: "{s.style}" }
                        "{s.label}"
                        if let Some(tip) = &s.tip {
                            Tip { down: true, text: tip.clone() }
                        }
                    }
                }
            }
            svg { class: "chart", view_box: "0 0 100 100", preserve_aspect_ratio: "none",
                line {
                    x1: "0",
                    y1: "{zero}",
                    x2: "100",
                    y2: "{zero}",
                    class: "zero-line",
                    vector_effect: "non-scaling-stroke",
                }
                for s in &series {
                    path {
                        d: path(&s.values, min, max),
                        fill: "none",
                        stroke: "{s.color}",
                        stroke_width: "1.5",
                        vector_effect: "non-scaling-stroke",
                    }
                }
            }
            div { class: "chart-axis",
                span { "{max_label} W" }
                span { "0 W" }
                span { "{min_label} W" }
            }
        }
    }
}
