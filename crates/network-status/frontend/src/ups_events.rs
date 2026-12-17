//! The Grid power tab: every mains drop and restore the router dated, and the summary to hand a supplier.
//!
//! The data is `/var/lib/ups-events/log.csv`, which `machines/gw/ups.nix`'s dispatcher appends to at the
//! instant NUT's notification fires — the only moment anything in the design sees the transition. The
//! Servers tab's UPS block answers *what is the state right now*; this tab answers *how often the grid
//! fails*, which is a different question and therefore its own tab (`app.rs`: tabs are by question).
//!
//! The page translates numbers; it decides nothing. Which event name opens an interval and which closes it
//! is the backend's (`machines/gw/ups-events-data.nix`, echoed back in `summary.drop_event` /
//! `summary.restore_event` and printed from the response, never hardcoded here), and an open drop is shown
//! as open because the file cannot tell "still on battery" from "the box died before writing the end".
//!
//! The error shape is the leases panel's: a failure with no data yet prints the reason as a pill, and a
//! failure after data keeps the rows and says so — an empty table would read as "the grid has been perfect
//! for years", the one conclusion this record exists to make impossible.

use dioxus::prelude::*;

use crate::api::UpsEventsResponse;
use crate::format::fmt_dur;
use crate::state::Store;

#[component]
pub fn UpsEventsPanel(store: Store) -> Element {
    let data_ref = store.ups_events.read();
    let data = &*data_ref;
    let err_ref = store.ups_events_err.read();
    let err = &*err_ref;

    let Some(d) = data else {
        return if err.is_some() {
            let e = err.clone().unwrap_or_default();
            rsx! {
                div {
                    class: "conn-summary mono",
                    span { class: "pill err", "no grid record" }
                    span { class: "muted", "{e}" }
                }
            }
        } else {
            rsx! {
                div {
                    class: "conn-summary mono",
                    span { class: "muted", "reading the grid record…" }
                }
            }
        };
    };

    let s = &d.summary;
    let mut why: Vec<String> = vec![
        format!(
            "The pair is NUT's own: a drop is a line named {drop}, and its end is the next \
             {restore} — written at the instant the notification fired, which is the only moment \
             anything here sees the mains change.",
            drop = s.drop_event,
            restore = s.restore_event
        ),
        "Time on battery and the longest drop count *paired* intervals only — an interval with no end \
         has no length to measure, and guessing one would invent a number.".to_string(),
    ];
    if s.open_drop {
        why.push(
            "The last line is a drop with no restore after it. The record cannot tell “still on battery” \
             from “the box died mid-outage and never wrote the end” — so it shows the instant and adds \
             nothing to the totals above."
                .to_string(),
        );
    }
    if d.truncated {
        why.push(format!(
            "Showing the newest {} of {} rows. Every row is still in the counts and the summary, and \
             /ups-events.csv answers the whole file.",
            d.rows.len(),
            d.total_rows
        ));
    }
    if d.malformed > 0 {
        let (noun, verb) = if d.malformed == 1 {
            ("line", "was")
        } else {
            ("lines", "were")
        };
        why.push(format!(
            "{count} {noun} {verb} not a row — usually a tail a hard power cut left half-written. \
             Counted, never guessed at.",
            count = d.malformed,
        ));
    }
    why.push(
        "“written by” names the line's source: upssched for a rule in upssched.conf, upsmon for its own \
         power-off decision, a shell for a person who ran the dispatcher by hand."
            .to_string(),
    );

    rsx! {
        section { class: "card wide",
            div { class: "ups-ev-head",
                h2 { "Grid power" }
                span { class: "muted mono", "{d.file}" }
            }
            if let Some(e) = err.as_ref() {
                div { class: "banner", "The record could not be re-read — {e}. Showing what the last successful poll held." }
            }
            div { class: "ups-ev-summary",
                SummaryCell { label: "Mains drops", value: d.summary.drops.to_string(), warn: false }
                SummaryCell { label: "Last 30 days", value: d.summary.drops_last_30d.to_string(), warn: false }
                SummaryCell { label: "Last 90 days", value: d.summary.drops_last_90d.to_string(), warn: false }
                SummaryCell { label: "On battery", value: fmt_dur(Some(d.summary.on_battery_seconds as i64)), warn: false }
                SummaryCell { label: "Longest drop", value: fmt_dur(Some(d.summary.longest_seconds as i64)), warn: d.summary.longest_seconds >= 300 }
                SummaryCell {
                    label: "Drop still open",
                    value: if d.summary.open_drop { d.summary.open_since.map(|v| v.to_string()).unwrap_or_else(|| "yes".into()) } else { "no".into() },
                    warn: d.summary.open_drop,
                }
            }
            div { class: "ups-ev-why",
                for (i, line) in why.iter().enumerate() {
                    p { key: "{i}", "{line}" }
                }
            }
            div { class: "ups-ev-scroll",
                table {
                    class: "conn stack",
                    thead {
                        tr {
                            th { "UTC" }
                            th { "Epoch" }
                            th { "Event" }
                            th { "Written by" }
                        }
                    }
                    tbody {
                        if d.rows.is_empty() {
                            tr {
                                td { class: "ups-ev-empty", colspan: 4,
                                    span { class: "muted", "No events yet — the first mains transition writes the first line." }
                                }
                            }
                        }
                        for row in d.rows.iter() {
                            tr { key: "{row.epoch}-{row.event}",
                                td { class: "mono", "data-col": "UTC", "{row.utc}" }
                                td { class: "num muted", "data-col": "Epoch", "{row.epoch}" }
                                td {
                                    "data-col": "Event",
                                    span { class: "ups-ev-event {event_tone(&row.event, s)}", "{row.event}" }
                                }
                                td { class: "muted", "data-col": "Written by", "{row.written_by}" }
                            }
                        }
                    }
                }
            }
            p { class: "muted",
                "Machine-readable: "
                a { href: "/ups-events.csv", "the whole file as CSV" }
                " · "
                a { href: "/api/ups-events", "the same summary as JSON" }
                " · written by "
                code { "machines/gw/ups.nix" }
                ", read by "
                code { "crates/network-status/src/ups_events.rs" }
                "."
            }
        }
    }
}

/// One figure in the summary strip. `warn` is the amber tone only — red belongs to the Servers tab's
/// reachability verdict, and nothing on this tab is an outage to page anyone about.
#[component]
fn SummaryCell(label: &'static str, value: String, warn: bool) -> Element {
    let tone = if warn { " warn" } else { "" };
    rsx! {
        div { class: "ups-ev-cell{tone}",
            span { class: "ups-ev-label", "{label}" }
            span { class: "ups-ev-value mono", "{value}" }
        }
    }
}

/// Which tone an event row wears — derived from the names the **backend** was configured with
/// (`summary.drop_event` / `summary.restore_event`, echoed in every response), because those names are
/// `machines/gw/ups-events-data.nix`'s table and this page holds no copy of them. A drop is amber, a
/// restore is calm, and anything else (an outage countdown, a lost read) is neutral: the tab states what
/// happened, and red belongs to the Servers tab's reachability verdict.
fn event_tone(event: &str, s: &crate::api::UpsEventSummary) -> &'static str {
    if event == s.drop_event {
        "down"
    } else if event == s.restore_event {
        "up"
    } else {
        "other"
    }
}
