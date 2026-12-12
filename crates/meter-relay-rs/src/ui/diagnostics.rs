//! The Diagnostics page: what the relay's serial/Modbus connections are doing.
//!
//! It polls GET /api/connections once a second. Two rules shape the rendering:
//!
//!   1. A connection's freshness is judged from *our* clock (when the fetch
//!      landed), not from anything the page would have to trust on the wire.
//!      If the feed stops answering, the last payload is marked unavailable
//!      rather than reprinted as if it were current.
//!   2. Ages tick locally between polls. The 1 s poll is the data refresh; the
//!      200 ms local tick is only so "0.4 s ago" does not sit frozen.
//!
//! The Solid original's defensive `normalizeConnections` layer guarded against
//! a payload missing fields; here the same contract is expressed as the shared
//! `Deserialize` types the server itself serialises, and the `String`
//! `role`/`state`/`kind` fields fall through to the generic branch when the
//! relay ever sends a value this page does not recognise — a placeholder, not
//! a crash.

use std::cell::RefCell;
use std::rc::Rc;
// `Ordering` is only named inside the wasm-gated effect body; the other
// types back the ungated bindings on both passes.
#[cfg_attr(not(target_arch = "wasm32"), allow(unused_imports))]
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use dioxus::prelude::*;
#[cfg(target_arch = "wasm32")]
use wasm_bindgen::prelude::*;

use crate::diagnostics::{ConnectionReport, ConnectionsResponse, DiscoveryReport};

use super::tip::Tip;

/// How often the diagnostics page asks for the connection list.
const POLL_MS: u32 = 1000;

/// A fetch older than this is treated as stale rather than current. 1000 ms
/// polling plus a little slack: past it, the feed — not the relay — has a
/// problem, and saying so beats reprinting the last payload as if it were live.
const STALE_MS: u64 = 2500;

const MONTHS: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];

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

fn role_label(role: &str) -> &'static str {
    match role {
        "grid_meter" => "grid meter",
        "stats_bus" => "stats bus",
        "meter_emulator" => "meter emulator",
        _ => "unclassified",
    }
}

fn role_tip(role: &str) -> &'static str {
    match role {
        "grid_meter" => "The relay is the Modbus master here: it polls the actual grid meter over this link and reads the house's import/export. The directional counters are therefore outgoing polls and incoming responses.",
        "stats_bus" => "A secondary polled link, used for statistics rather than control. The relay is the master, so the directional counters are outgoing polls and incoming responses.",
        "meter_emulator" => "The relay pretends to *be* a meter on this link: the inverters poll it for a grid reading that the relay rewrites to steer them. The directional counters are therefore incoming requests and the outgoing responses we serve.",
        _ => "The relay did not classify this connection's role, so the directional counters are labelled generically.",
    }
}

/// What a role's two directional counters are, in the relay's own terms.
fn directions(role: &str) -> (&'static str, &'static str, &'static str, &'static str) {
    if role == "meter_emulator" {
        (
            "Requests in",
            "Modbus requests received on this link — the inverters polling the emulated meter. The same number as rx_frames for this connection.",
            "Responses out",
            "Modbus responses the relay served back on this link. The same number as tx_frames for this connection.",
        )
    } else {
        (
            "Polls out",
            "Modbus requests the relay sent down this link — it is the master here. The same number as tx_frames for this connection.",
            "Responses in",
            "Modbus responses the far end returned on this link. The same number as rx_frames for this connection.",
        )
    }
}

fn state_class(state: &str, healthy: bool) -> &'static str {
    match state {
        "online" | "listening" => "badge-success",
        "connecting" | "unidentified" => "badge-warning",
        "unknown" if healthy => "badge-success",
        "unknown" => "badge-error",
        _ => "badge-error",
    }
}

fn state_badge_class(healthy: bool) -> &'static str {
    if healthy {
        "badge-success"
    } else {
        "badge-error"
    }
}

fn describe_state(connection: &ConnectionReport) -> &'static str {
    match connection.state.as_str() {
        "online" => "connected and exchanging frames",
        "listening" => "listening for the far end to connect — normal for an emulated meter, which waits to be polled",
        "connecting" => "opening the link right now",
        "down" => {
            if connection.healthy {
                "down, but the relay still counts it healthy — usually a reconnect under way"
            } else {
                "down — nothing exchanged recently; check the cable, adapter or far-end address"
            }
        }
        "unidentified" => "up, but discovery could not work out what is at the other end — nothing is polled or served over it",
        _ => "a state this page does not recognise, so it is treated as unknown",
    }
}

/* ------------------------------------------------------------------ */
/* Formatting                                                          */
/* ------------------------------------------------------------------ */

/// Milliseconds as a bare number of seconds, for use with unit "s".
fn secs(value: u64) -> String {
    let s = value as f64 / 1000.0;
    if value < 10000 {
        format!("{s:.1}")
    } else {
        format!("{s:.0}")
    }
}

fn fmt_num(value: usize) -> String {
    value.to_string()
}

/// "0.4 s ago", "3 m ago", "2 h ago", "never".
fn format_age(at: Option<u64>, now: u64, never: &str) -> String {
    let Some(at) = at else {
        return never.into();
    };
    let seconds = now.saturating_sub(at) as f64 / 1000.0;
    if seconds < 1.0 {
        format!("{seconds:.1} s ago")
    } else if seconds < 90.0 {
        format!("{} s ago", seconds.round() as u64)
    } else if seconds < 5400.0 {
        format!("{} m ago", (seconds / 60.0).round() as u64)
    } else if seconds < 172800.0 {
        format!("{} h ago", (seconds / 3600.0).round() as u64)
    } else {
        format!("{} d ago", (seconds / 86400.0).round() as u64)
    }
}

/// An elapsed span as "4 m 12 s" / "3 h 07 m" / "2 d 04 h".
fn format_duration(ms: u64) -> String {
    let seconds = (ms as f64 / 1000.0).round().max(0.0) as u64;
    if seconds < 60 {
        return format!("{seconds} s");
    }
    let minutes = seconds / 60;
    if minutes < 60 {
        return format!("{minutes} m {:02} s", seconds % 60);
    }
    let hours = minutes / 60;
    if hours < 48 {
        return format!("{hours} h {:02} m", minutes % 60);
    }
    format!("{} d {:02} h", hours / 24, hours % 24)
}

/// A short absolute wall-clock time for the same day, e.g. "14:31:07".
#[cfg(target_arch = "wasm32")]
fn format_clock(at: u64) -> String {
    let date = js_sys::Date::new(&JsValue::from_f64(at as f64));
    format!(
        "{:02}:{:02}:{:02}",
        date.get_hours(),
        date.get_minutes(),
        date.get_seconds()
    )
}

#[cfg(not(target_arch = "wasm32"))]
fn format_clock(at: u64) -> String {
    let secs = at / 1000;
    format!(
        "{:02}:{:02}:{:02}",
        (secs / 3600) % 24,
        (secs / 60) % 60,
        secs % 60
    )
}

/// A full absolute date-time for a fixed point in the past.
#[cfg(target_arch = "wasm32")]
fn format_date_time(at: u64) -> String {
    let date = js_sys::Date::new(&JsValue::from_f64(at as f64));
    format!(
        "{:02} {} {}, {:02}:{:02}:{:02}",
        date.get_date(),
        MONTHS[date.get_month() as usize],
        date.get_full_year(),
        date.get_hours(),
        date.get_minutes(),
        date.get_seconds()
    )
}

/// SSR fallback: the UTC calendar date from epoch days (civil_from_days);
/// the client re-renders in the visitor's locale on mount.
#[cfg(not(target_arch = "wasm32"))]
fn format_date_time(at: u64) -> String {
    let days = (at / 86_400_000) as i64;
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!(
        "{d:02} {} {y}, {:02}:{:02}:{:02}",
        MONTHS[(m - 1) as usize],
        at / 1000 / 3600 % 24,
        at / 1000 / 60 % 60,
        at / 1000 % 60
    )
}

/// A 0..1 fraction as a percentage, e.g. "0.7%".
fn format_percent(fraction: f64, digits: usize) -> String {
    if !fraction.is_finite() {
        return "—".into();
    }
    format!("{:.digits$}%", fraction * 100.0)
}

/// Thousands separators for the cumulative byte counters.
fn format_count(value: u64) -> String {
    let digits = value.to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    for (i, ch) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

/* ------------------------------------------------------------------ */
/* Fetching                                                            */
/* ------------------------------------------------------------------ */

/// `fetch` plus parse, typed. Only network/HTTP failures become an error
/// string the page surfaces — the payload itself arrives through the shared
/// `Deserialize` contract the server serialises.
#[cfg(target_arch = "wasm32")]
async fn fetch_connections() -> Result<(u64, ConnectionsResponse), String> {
    let init = web_sys::RequestInit::new();
    init.set_method("GET");
    init.set_cache(web_sys::RequestCache::NoStore);
    let promise = web_sys::window()
        .unwrap()
        .fetch_with_str_and_init("/api/connections", &init);
    let value = wasm_bindgen_futures::JsFuture::from(promise)
        .await
        .map_err(|e| e.as_string().unwrap_or_else(|| "network error".to_string()))?;
    let response: web_sys::Response = value
        .dyn_into()
        .map_err(|_| "unreadable response".to_string())?;
    if !response.ok() {
        return Err(format!("/api/connections responded {}", response.status()));
    }
    let body = wasm_bindgen_futures::JsFuture::from(response.json().unwrap())
        .await
        .map_err(|e| {
            e.as_string()
                .unwrap_or_else(|| "unreadable body".to_string())
        })?;
    let text =
        String::from(js_sys::JSON::stringify(&body).map_err(|_| "unreadable body".to_string())?);
    let parsed: ConnectionsResponse =
        serde_json::from_str(&text).map_err(|e| format!("unparseable payload: {e}"))?;
    Ok((js_now_ms(), parsed))
}

/* ------------------------------------------------------------------ */
/* Components                                                          */
/* ------------------------------------------------------------------ */

#[component]
fn Stat(
    label: String,
    value: String,
    unit: Option<&'static str>,
    sub: Option<String>,
    tip: Option<String>,
) -> Element {
    let unit_text = unit.unwrap_or("");
    rsx! {
        div { class: "stat",
            div { class: "stat-title text-xs",
                {label}
                if let Some(tip) = tip {
                    Tip { text: tip }
                }
            }
            div { class: "stat-value text-2xl",
                {value}
                if !unit_text.is_empty() {
                    span { class: "stat-unit text-sm ml-1", " {unit_text}" }
                }
            }
            if let Some(sub) = sub {
                div { class: "stat-desc", {sub} }
            }
        }
    }
}

#[component]
fn Metric(label: String, value: String, tip: Option<String>) -> Element {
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
fn DiscoveryPanel(discovery: DiscoveryReport, now: u64) -> Element {
    let ran_at = discovery.ran_at;
    let log = discovery.log.clone();
    rsx! {
        div { class: "card bg-base-100 shadow-sm",
            div { class: "card-body p-4",
                div { class: "flex items-center justify-between",
                    h2 { class: "card-title text-base",
                        "Discovery"
                        Tip {
                            down: true,
                            text: String::from("Runs once at startup. The relay opens every configured endpoint, listens for inverter meter polls and probes the bus, then matches what it hears against the known meter fingerprints to work out which endpoint is which device. That is how a stale configured port gets corrected instead of the relay polling the wrong thing forever."),
                        }
                    }
                    span { class: "text-xs text-base-content/60", "mode {discovery.mode}" }
                }

                div { class: "stats stats-vertical sm:stats-horizontal shadow bg-base-200/50",
                    Stat {
                        label: String::from("Ran"),
                        value: format_clock(ran_at),
                        sub: Some(format_age(Some(ran_at), now, "not recorded")),
                        tip: Some(String::from("Wall-clock time the discovery pass started, and how long ago that was."))
                    }
                    Stat {
                        label: String::from("Duration"),
                        value: secs(discovery.duration_ms),
                        unit: Some("s"),
                        tip: Some(String::from("Wall-clock length of the whole pass."))
                    }
                    Stat {
                        label: String::from("Listen window"),
                        value: fmt_num(discovery.listen_ms as usize),
                        unit: Some("ms"),
                        tip: Some(String::from("How long the relay passively listened on the bus before deciding. Listening to real traffic is more reliable than trusting a configured address."))
                    }
                    Stat {
                        label: String::from("Candidates"),
                        value: fmt_num(discovery.candidates),
                        tip: Some(String::from("Endpoints the pass considered — configured ports plus anything it heard on the bus."))
                    }
                    Stat {
                        label: String::from("Assigned"),
                        value: fmt_num(discovery.assigned),
                        tip: Some(String::from("Endpoints matched to a known device and put to work."))
                    }
                    Stat {
                        label: String::from("Unidentified"),
                        value: fmt_num(discovery.unidentified),
                        tip: Some(String::from("Endpoints left unresolved. Anything still silent at the end of the listen window lands here and is not polled."))
                    }
                }

                div { class: "text-xs font-semibold uppercase tracking-wide text-base-content/60 mt-3",
                    "Decision log"
                }
                if log.is_empty() {
                    div { class: "text-sm text-base-content/60 italic",
                        "Discovery produced no decision log lines."
                    }
                } else {
                    ol { class: "list-decimal pl-5 text-xs font-mono bg-base-200/50 rounded p-3 space-y-1",
                        for line in log {
                            li { {line} }
                        }
                    }
                }
            }
        }
    }
}

#[component]
fn ConnectionCard(connection: ConnectionReport, now: u64) -> Element {
    let conn = connection;
    let (first_label, first_tip, second_label, second_tip) = directions(&conn.role);
    let age = |at: Option<u64>| format_age(at, now, "never");

    let first_direction = conn.requests_in + conn.polls_out;
    let second_direction = conn.responses_out + conn.responses_in;

    let identity_line = if conn.identity.is_none() {
        "identity not determined".to_string()
    } else if conn.expected_identity.is_none() {
        "no identity expected from configuration".to_string()
    } else if conn.identity == conn.expected_identity {
        "matches configuration".to_string()
    } else {
        format!(
            "configuration expected {}",
            conn.expected_identity.clone().unwrap()
        )
    };

    let uptime = match conn.connected_since {
        None => "not connected since the relay started".to_string(),
        Some(since) => format!(
            "connected since {} · up {}",
            format_date_time(since),
            format_duration(now.saturating_sub(since))
        ),
    };

    let error_window = if conn.window_secs > 0 {
        format!("Error rate · {} s", conn.window_secs)
    } else {
        "Error rate".to_string()
    };

    rsx! {
        div { class: format!(
            "card shadow-sm {} {}",
            if conn.identification.mismatch { "bg-warning/10 border border-warning/50" } else { "bg-base-100" },
            ""
        ),
            div { class: "card-body p-4",
                div { class: "flex items-center justify-between flex-wrap gap-2",
                    h2 { class: "card-title text-base gap-2",
                        span { class: "badge badge-neutral badge-sm", {role_label(&conn.role)} }
                        span { class: "text-base-content/70", {conn.label.clone()} }
                        Tip { down: true, text: String::from(role_tip(&conn.role)) }
                    }
                    div { class: "flex items-center gap-2",
                        span { class: "badge badge-sm {state_badge_class(conn.healthy)}",
                            {if conn.healthy { "healthy" } else { "not healthy" }}
                        }
                        if conn.identification.mismatch {
                            span { class: "badge badge-warning badge-sm", "mismatch" }
                        }
                    }
                }

                div { class: "flex items-center gap-2 text-xs font-mono",
                    span { class: "text-base-content/80", {conn.endpoint.clone()} }
                    span { class: "badge badge-ghost badge-sm", {conn.kind.clone()} }
                }

                div { class: "flex items-center gap-2",
                    span { class: "badge badge-sm {state_class(&conn.state, conn.healthy)}",
                        {conn.state.clone()}
                    }
                    span { class: "text-xs text-base-content/60", {describe_state(&conn)} }
                }

                if conn.identification.mismatch {
                    div { class: "alert alert-warning text-sm py-2",
                        strong { "Identity mismatch. " }
                        if let Some(identity) = &conn.identity {
                            "Discovery found "
                            strong { "{identity} " }
                            "here, but the configuration expected "
                            strong {
                                "{conn.expected_identity.clone().unwrap_or_else(|| \"something else\".into())}."
                            }
                        } else {
                            "The configuration expects "
                            strong {
                                "{conn.expected_identity.clone().unwrap_or_else(|| \"something else\".into())}"
                            }
                            " here, but discovery could not identify anything at this endpoint."
                        }
                        " Auto-detection kept the discovered identity, so the configured port is stale."
                    }
                }

                div { class: "mt-3",
                    div { class: "text-xs font-semibold uppercase tracking-wide text-base-content/60",
                        "Identity"
                    }
                    // Only a meter-emulation line has an inverter identity: it
                    // is the one endpoint whose *behaviour* (the register map
                    // the inverter polls) says which inverter is behind it.
                    // The grid meter is a device and the stats bus is shared
                    // by every inverter, so showing those two as "unidentified"
                    // would read as a problem where there is none.
                    if conn.role == "meter_emulator" {
                        div { class: "grid grid-cols-2 gap-x-6 gap-y-1 mt-1",
                            div {
                                div { class: "text-xs text-base-content/50", "Discovered" }
                                div { class: "font-mono text-sm",
                                    {conn.identity.clone().unwrap_or_else(|| "unidentified".into())}
                                }
                            }
                            div {
                                div { class: "text-xs text-base-content/50", "Expected" }
                                div { class: "font-mono text-sm",
                                    {conn.expected_identity.clone().unwrap_or_else(|| "—".into())}
                                }
                            }
                            div { class: "col-span-2 text-xs text-base-content/60", {identity_line} }
                        }
                    } else {
                        div { class: "text-xs text-base-content/60 mt-1",
                            {match conn.role.as_str() {
                                "grid_meter" => "A device rather than an inverter: the grid meter has no inverter identity to match.",
                                "stats_bus" => "A shared bus: every inverter answers on it, so it has no single identity.",
                                _ => "No inverter identity applies to this endpoint.",
                            }}
                        }
                    }
                    div { class: "grid grid-cols-2 gap-x-6",
                        Metric {
                            label: String::from("Method"),
                            value: conn.identification.method.clone(),
                            tip: Some(String::from("How discovery reached its conclusion. Listening to real polls and fingerprinting them is the strongest signal; a configured hint is the weakest."))
                        }
                        Metric {
                            label: String::from("Confidence"),
                            value: format_percent(conn.identification.confidence, 0),
                            tip: Some(String::from("How sure the match is, 0–100%. A fingerprint matching every observed request reads 100%."))
                        }
                    }
                    div { class: "text-xs text-base-content/60 italic mt-1",
                        {conn.identification.evidence.clone()}
                    }
                }

                div { class: "mt-3",
                    div { class: "text-xs font-semibold uppercase tracking-wide text-base-content/60",
                        "Last activity"
                    }
                    div { class: "grid grid-cols-2 gap-x-6",
                        Metric {
                            label: String::from("Last rx"),
                            value: age(conn.last_rx),
                            tip: Some(String::from("How long since a frame arrived on this link."))
                        }
                        Metric {
                            label: String::from("Last tx"),
                            value: age(conn.last_tx),
                            tip: Some(String::from("How long since a frame was sent on this link."))
                        }
                    }
                    div { class: "text-xs text-base-content/60 mt-1", {uptime} }
                }

                div { class: "mt-3",
                    div { class: "text-xs font-semibold uppercase tracking-wide text-base-content/60",
                        "Health"
                    }
                    div { class: "grid grid-cols-2 md:grid-cols-3 gap-x-6",
                        Metric {
                            label: error_window,
                            value: format_percent(conn.error_rate, 2),
                            tip: Some(String::from("Share of exchanges in the last window that ended in a timeout, CRC failure, Modbus exception or I/O error."))
                        }
                        Metric {
                            label: String::from("Timeouts"),
                            value: format_count(conn.timeouts),
                            tip: Some(String::from("Cumulative requests that got no answer in time."))
                        }
                        Metric {
                            label: String::from("CRC errors"),
                            value: format_count(conn.crc_errors),
                            tip: Some(String::from("Cumulative frames whose checksum did not match — usually bus noise or a baud/parity mismatch."))
                        }
                        Metric {
                            label: String::from("Exceptions"),
                            value: format_count(conn.exceptions),
                            tip: Some(String::from("Cumulative Modbus exception responses: the far end understood the request and refused it."))
                        }
                        Metric {
                            label: String::from("I/O errors"),
                            value: format_count(conn.io_errors),
                            tip: Some(String::from("Cumulative socket or serial read/write failures."))
                        }
                        Metric {
                            label: String::from("Reconnects"),
                            value: format_count(conn.reconnects),
                            tip: Some(String::from("How many times this link has had to be re-established."))
                        }
                    }
                }

                div { class: "mt-3",
                    div { class: "text-xs font-semibold uppercase tracking-wide text-base-content/60",
                        "Traffic"
                    }
                    div { class: "grid grid-cols-2 md:grid-cols-3 gap-x-6",
                        Metric {
                            label: String::from("Rx frames"),
                            value: format_count(conn.rx_frames),
                            tip: Some(String::from("Frames received on this link since the relay started."))
                        }
                        Metric {
                            label: String::from("Tx frames"),
                            value: format_count(conn.tx_frames),
                            tip: Some(String::from("Frames sent on this link since the relay started."))
                        }
                        Metric {
                            label: String::from("Rx bytes"),
                            value: format_count(conn.rx_bytes),
                            tip: Some(String::from("Bytes received on this link since the relay started."))
                        }
                        Metric {
                            label: String::from("Tx bytes"),
                            value: format_count(conn.tx_bytes),
                            tip: Some(String::from("Bytes sent on this link since the relay started."))
                        }
                    }
                    div { class: "grid grid-cols-2 gap-x-6 mt-1",
                        Metric {
                            label: String::from(first_label),
                            value: format_count(first_direction),
                            tip: Some(String::from(first_tip))
                        }
                        Metric {
                            label: String::from(second_label),
                            value: format_count(second_direction),
                            tip: Some(String::from(second_tip))
                        }
                    }
                }

                div { class: "mt-3",
                    div { class: "text-xs font-semibold uppercase tracking-wide text-base-content/60",
                        "Recent errors"
                    }
                    if conn.recent_errors.is_empty() {
                        div { class: "text-sm text-base-content/60 italic", "no recent errors" }
                    } else {
                        ul { class: "divide-y divide-base-200",
                            for entry in conn.recent_errors.clone() {
                                li { class: "flex items-baseline gap-2 py-1 text-xs",
                                    span { class: "font-mono text-base-content/60",
                                        {format_clock(entry.at)}
                                    }
                                    span { class: "badge badge-error badge-sm", {entry.kind} }
                                    span { class: "flex-1", {entry.detail} }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

#[component]
pub fn Diagnostics() -> Element {
    // `mut` is only exercised by the wasm-gated poll task; the native SSR
    // pass never writes these.
    #[cfg_attr(not(target_arch = "wasm32"), allow(unused_mut))]
    let mut data = use_signal(|| None::<ConnectionsResponse>);
    #[cfg_attr(not(target_arch = "wasm32"), allow(unused_mut))]
    let mut fetched_at = use_signal(|| None::<u64>);
    #[cfg_attr(not(target_arch = "wasm32"), allow(unused_mut))]
    let mut error = use_signal(|| None::<String>);
    let tick = use_signal(js_now_ms);

    // The local clock every "x ago" is measured against. It advances even
    // while the feed is broken, so a frozen timestamp keeps aging and cannot
    // be mistaken for a fresh one. The poll loop and the visibility/focus
    // listeners live in the same effect: the page mounts only while the tab
    // is visible (the shell unmounts it on a switch), so `teardown` — run by
    // use_on_unmount, dioxus 0.7's cleanup seam — is the AbortController
    // equivalent: the loop sees the flag within one 100 ms slice and the
    // listeners go away with the component. dioxus 0.7 has no out-of-scope
    // free `signal()`, so the loop flags are plain shared atomics.
    let cancel = Arc::new(AtomicBool::new(false));
    let wake = Arc::new(AtomicBool::new(false));
    let teardown = Rc::new(RefCell::new(None::<Box<dyn FnOnce()>>));
    // use_drop and use_effect MUST be called on both passes: a
    // #[cfg]-gated *hook call* desyncs the server and client hook lists,
    // which strands the <!--placeholderN--> hydration markers the client
    // then waits on forever (live 2026-12-12: frozen SSR text, no
    // /api/connections poll, zero console errors). Only the bodies are
    // wasm-gated — effects never fire on the native pass, and use_drop
    // simply finds the teardown slot empty.
    use_drop({
        let teardown = Rc::clone(&teardown);
        move || {
            if let Some(f) = teardown.borrow_mut().take() {
                f();
            }
        }
    });

    use_effect({
        // The clones live in the effect ENVIRONMENT (use_effect takes FnMut,
        // so captures may be cloned out but never moved); on the native pass
        // the wasm-gated body that consumes them is cfg'd out.
        #[cfg_attr(not(target_arch = "wasm32"), allow(unused_variables))]
        let cancel = Arc::clone(&cancel);
        #[cfg_attr(not(target_arch = "wasm32"), allow(unused_variables))]
        let wake = Arc::clone(&wake);
        #[cfg_attr(not(target_arch = "wasm32"), allow(unused_variables))]
        let teardown = Rc::clone(&teardown);
        move || {
            #[cfg(target_arch = "wasm32")]
            {
                let ticker = gloo_timers::callback::Interval::new(200, {
                    let mut tick = tick.clone();
                    move || tick.set(js_now_ms())
                });

                // Coming back to a backgrounded tab must not leave a minute-old
                // reading sitting under a "live" label.
                let document = web_sys::window().unwrap().document().unwrap();
                let on_wake = Closure::wrap(Box::new({
                    let document = document.clone();
                    let wake = wake.clone();
                    move |_: web_sys::Event| {
                        if document.visibility_state() == web_sys::VisibilityState::Visible {
                            wake.store(true, Ordering::Relaxed);
                        }
                    }
                }) as Box<dyn FnMut(web_sys::Event)>);
                document
                    .add_event_listener_with_callback(
                        "visibilitychange",
                        on_wake.as_ref().unchecked_ref(),
                    )
                    .unwrap();

                let on_focus = Closure::wrap(Box::new({
                    let wake = wake.clone();
                    move |_: web_sys::Event| wake.store(true, Ordering::Relaxed)
                }) as Box<dyn FnMut(web_sys::Event)>);
                let window = web_sys::window().unwrap();
                window
                    .add_event_listener_with_callback("focus", on_focus.as_ref().unchecked_ref())
                    .unwrap();

                // A self-rescheduling loop rather than a setInterval, so a slow
                // response cannot pile up overlapping requests. The Arc clones are
                // per-entry: use_effect takes FnMut, so the captures may be cloned
                // out of the effect environment but never moved.
                let cancel_task = Arc::clone(&cancel);
                let wake_task = Arc::clone(&wake);
                // dioxus' `spawn` on the client's wasm executor: this loop is a
                // !Send browser-thread citizen, polled by the same executor that
                // drives the EventSource handlers.
                spawn(async move {
                    loop {
                        match fetch_connections().await {
                            Ok((at, payload)) => {
                                data.set(Some(payload));
                                fetched_at.set(Some(at));
                                error.set(None);
                            }
                            Err(cause) => {
                                if cancel_task.load(Ordering::Relaxed) {
                                    return;
                                }
                                error.set(Some(cause));
                            }
                        }
                        if cancel_task.load(Ordering::Relaxed) {
                            return;
                        }
                        // POLL_MS in 100 ms slices so a wake event short-circuits the
                        // wait without a separate timer to clear.
                        let mut waited = 0u32;
                        while waited < POLL_MS {
                            if wake_task.load(Ordering::Relaxed) {
                                wake_task.store(false, Ordering::Relaxed);
                                break;
                            }
                            gloo_timers::future::TimeoutFuture::new(100).await;
                            if cancel_task.load(Ordering::Relaxed) {
                                return;
                            }
                            waited += 100;
                        }
                    }
                });

                let cancel_teardown = Arc::clone(&cancel);
                *teardown.borrow_mut() = Some(Box::new(move || {
                    ticker.cancel();
                    cancel_teardown.store(true, Ordering::Relaxed);
                    let _ = document.remove_event_listener_with_callback(
                        "visibilitychange",
                        on_wake.as_ref().unchecked_ref(),
                    );
                    let _ = window.remove_event_listener_with_callback(
                        "focus",
                        on_focus.as_ref().unchecked_ref(),
                    );
                    // The closures are dropped with the borrow slot; the loop
                    // returns within one 100 ms slice of seeing the flag.
                }));
            }
        }
    });

    let current = data.cloned();
    let err = error.cloned();
    let now = tick();
    let feed_down = err.is_some();
    let feed_fresh =
        fetched_at().is_some_and(|at| err.is_none() && now.saturating_sub(at) < STALE_MS);
    let since_success = fetched_at().map(|at| format_age(Some(at), now, "never"));
    let feed_class = if feed_fresh {
        "alert-info"
    } else {
        "alert-warning"
    };
    // The payload-stamp and waiting clauses are pre-built strings: rsx text
    // children cannot interpolate inside a literal.
    let stamp_text = current
        .as_ref()
        .filter(|c| c.ts > 0)
        .map_or(String::new(), |c| {
            format!(" · payload stamped {}", format_clock(c.ts))
        });
    let waiting_text = if !feed_fresh && !feed_down {
        " · waiting for the next poll"
    } else {
        ""
    };
    let feed_badge_class = if feed_fresh {
        "badge-success"
    } else {
        "badge-error"
    };

    match current {
        None => rsx! {
            if let Some(err) = err {
                div { class: "card bg-base-100 shadow-sm border border-error",
                    div { class: "card-body p-4",
                        div { class: "card-title text-base gap-1",
                            "Diagnostics feed unavailable"
                            Tip {
                                down: true,
                                text: String::from("GET /api/connections has never answered in this session, so there is nothing trustworthy to show. This is a relay or network problem, not an absence of connections."),
                            }
                        }
                        div { class: "text-sm font-mono text-error", {err} }
                        div { class: "text-xs text-base-content/60",
                            "Retrying every {POLL_MS / 1000} s. The raw connection payload is at "
                            a { class: "link", href: "/api/connections", "/api/connections" }
                            "."
                        }
                    }
                }
            } else {
                div { class: "text-center py-12 opacity-60", "Fetching connection diagnostics…" }
            }
        },
        Some(current) => rsx! {
            div { class: "container mx-auto p-4 space-y-4",
                div { class: "alert py-2 text-sm flex flex-wrap items-center gap-2 {feed_class}",
                    span { class: format!("badge badge-sm {feed_badge_class}"),
                        {if feed_fresh { "feed live" } else { "feed stale" }}
                    }
                    span { class: "text-sm",
                        "last successful fetch {since_success.clone().unwrap_or_else(|| \"never\".into())}"
                        "{stamp_text}"
                        "{waiting_text}"
                    }
                }

                if let Some(err) = &err {
                    div { class: "card bg-base-100 shadow-sm border border-warning",
                        div { class: "card-body p-4",
                            div { class: "card-title text-base", "Diagnostics feed is not answering" }
                            div { class: "text-sm",
                                "Last successful fetch {since_success.clone().unwrap_or_else(|| \"never\".into())} ago — {err}."
                                " Everything below is frozen at that moment and may no longer describe the relay."
                            }
                        }
                    }
                }

                match &current.discovery {
                    None => rsx! {
                        div { class: "card bg-base-100 shadow-sm",
                            div { class: "card-body p-4",
                                h2 { class: "card-title text-base",
                                    "Discovery"
                                    Tip {
                                        down: true,
                                        text: String::from("Runs once at startup. The relay opens every configured endpoint, listens for inverter meter polls and probes the bus, then matches what it hears against the known meter fingerprints to work out which endpoint is which device."),
                                    }
                                }
                                div { class: "text-sm text-base-content/60",
                                    "Discovery has not completed yet, so there is no report to show. The connections below still report their own state."
                                }
                            }
                        }
                    },
                    Some(discovery) => rsx! {
                        DiscoveryPanel { discovery: discovery.clone(), now }
                    },
                }

                if current.connections.is_empty() {
                    div { class: "card bg-base-100 shadow-sm",
                        div { class: "card-body p-4",
                            div { class: "text-sm text-base-content/60 italic",
                                "The relay reports no connections at all."
                            }
                        }
                    }
                } else {
                    div { class: "grid gap-4 lg:grid-cols-2",
                        for connection in current.connections.clone() {
                            ConnectionCard { connection, now }
                        }
                    }
                }
            }
        },
    }
}
