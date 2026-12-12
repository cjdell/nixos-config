//! The Dioxus client (wasm pass).
//!
//! The application shell, ported from the Solid dashboard so every behaviour
//! survives the migration:
//!
//!   - the single live-telemetry subscription. The SSE stream is opened once,
//!     here, so the header can show the same reserve/mode/connection state on
//!     both pages and so switching tabs never re-subscribes (or reloads).
//!   - the page routing: hash-based, with Live on `#/` (or no hash) and
//!     Diagnostics on `#/diagnostics`.
//!
//! The Live page body stays mounted while Diagnostics is shown, hidden with
//! CSS, so its chart history is not thrown away by a tab switch. The
//! Diagnostics page is mounted only while it is visible, so its 1 s poll runs
//! only then.

use dioxus::prelude::*;
// The browser surface is wasm-only: the native build compiles this module for
// the SSR pass in web.rs, where none of these effects or fetches run.
#[cfg(target_arch = "wasm32")]
use wasm_bindgen::prelude::*;
#[cfg(target_arch = "wasm32")]
use web_sys::{EventSource, MessageEvent};

use crate::telemetry::StatusSnapshot;

/// The app's one stylesheet — the hand-written dark theme (CSS vars, panels,
/// badges) inherited byte-for-byte from the Solid app. `with_static_head(true)`
/// is the load-bearing flag: manganis bundles it as a hashed `/assets/*` and
/// the dx CLI injects `<link rel="stylesheet">` into the static index.html —
/// without this line the dashboard renders as a white page of unstyled text
/// (live 2026-12-12: the port shipped with no CSS asset at all).
const _: Asset = asset!(
    "/assets/styles.css",
    AssetOptions::css().with_static_head(true)
);

mod chart;
mod diagnostics;
mod fmt;
mod live;
mod tip;

use fmt::{reserve_badge_class, reserve_detail, reserve_label};
use live::LivePage;
use tip::Tip;

/// Client-side history window. The server keeps 720 samples; the chart and
/// its panel caption stay at three minutes like the Solid dashboard.
// Consumed only by the wasm-gated seed/stream closures; dead on the native
// SSR pass.
#[cfg_attr(not(target_arch = "wasm32"), allow(dead_code))]
const MAX_HISTORY: usize = 300;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Page {
    Live,
    Diagnostics,
}

/// `#/diagnostics` -> diagnostics; `#/`, `#`, `` -> live; junk -> live.
// Read only through the wasm `location.hash` branch of the page signal.
#[cfg_attr(not(target_arch = "wasm32"), allow(dead_code))]
fn page_from_hash(hash: &str) -> Page {
    let path = hash
        .trim_start_matches('#')
        .trim_start_matches('/')
        .trim_end_matches('/')
        .to_lowercase();
    if path == "diagnostics" {
        Page::Diagnostics
    } else {
        Page::Live
    }
}

/// The mode chip: charging beats a stale meter, which beats an armed Go
/// window, which beats the default load-balancing story.
fn mode(current: Option<&StatusSnapshot>) -> &'static str {
    let Some(current) = current else {
        return "connecting";
    };
    if current.charging {
        "Octopus Go · charging"
    } else if current.meter_stale {
        "meter stale · holding"
    } else if current.use_octopus_go {
        "Octopus Go · armed"
    } else {
        "load balancing"
    }
}

fn mode_tip(current: Option<&StatusSnapshot>) -> &'static str {
    let Some(current) = current else {
        return "Waiting for telemetry.";
    };
    if current.charging {
        "Inverters are charging the batteries from the grid at their configured rates, capped by the authority each has been observed to accept; the PID is off."
    } else if current.meter_stale {
        "The grid meter stopped answering, so every meter reading on this page is 0 W — a default, not a measurement. The central loop is HOLDING its plant targets rather than steering on a number nobody measured (the per-inverter loops still run on live battery readings), and a push has gone to the configured notify services. Check the meter's USB adapter and the RS485 pair."
    } else if current.use_octopus_go {
        "Octopus Go is enabled in Home Assistant; the cheap charging window is not active right now."
    } else {
        "The central loop nudges every inverter to hold grid power at the target: the inverters are filled in priority order, and each takes the demand the ones before it could not — in both directions, so surplus the main bank cannot absorb charges the reserve instead of being exported."
    }
}

fn mode_badge_class(current: Option<&StatusSnapshot>) -> &'static str {
    if current.is_some_and(|c| c.charging) {
        "badge-info"
    } else if current.is_some_and(|c| c.meter_stale) {
        "badge-warning"
    } else {
        "badge-neutral"
    }
}

/// `GET /api/history` — the seed buffer the server keeps across reloads.
/// A failed seed is cosmetic: the SSE stream catches up within ~1 s.
#[cfg(target_arch = "wasm32")]
async fn fetch_history() -> Vec<StatusSnapshot> {
    let Ok(response) = wasm_bindgen_futures::JsFuture::from(
        web_sys::window().unwrap().fetch_with_str("/api/history"),
    )
    .await
    else {
        return Vec::new();
    };
    let response: web_sys::Response = response.dyn_into().unwrap();
    if !response.ok() {
        return Vec::new();
    }
    let Ok(body) = wasm_bindgen_futures::JsFuture::from(response.json().unwrap()).await else {
        return Vec::new();
    };
    // JSON -> text -> serde_json, so the client parses the *same* JSON shape
    // the watchdog consumes, through the same Deserialize impl.
    let Ok(text) = js_sys::JSON::stringify(&body) else {
        return Vec::new();
    };
    let text = String::from(text);
    serde_json::from_str(&text).unwrap_or_default()
}

#[component]
pub fn App() -> Element {
    let snapshot = use_signal(|| None::<StatusSnapshot>);
    let history = use_signal(Vec::<StatusSnapshot>::new);
    let connected = use_signal(|| false);
    // Server-side (SSR) there is no location to read: every render starts on
    // Live, and the client's first hashchange corrects it.
    let page = use_signal(|| {
        #[cfg(target_arch = "wasm32")]
        {
            page_from_hash(
                &web_sys::window()
                    .unwrap()
                    .location()
                    .hash()
                    .unwrap_or_default(),
            )
        }
        #[cfg(not(target_arch = "wasm32"))]
        {
            Page::Live
        }
    });

    // The shell owns the one subscription: /api/history seeds, /api/events
    // streams, hashchange routes.
    // The use_effect hook MUST exist on both passes — #[cfg]-gating the hook
    // call desyncs the server/client hook lists and strands
    // <!--placeholderN--> hydration markers the client then waits on forever
    // (live 2026-12-12: the exact frozen-SSR screenshot, no /api/events
    // request in the resource-timing buffer, zero console errors). The hook
    // body still never runs during SSR (effects don't fire on the native
    // pass), so the whole browser surface is gated inside.
    use_effect(move || {
        #[cfg(target_arch = "wasm32")]
        {
            let mut history = history;
            spawn(async move {
                let rows = fetch_history().await;
                let mut hist = history.write();
                hist.clear();
                let skip = rows.len().saturating_sub(MAX_HISTORY);
                hist.extend(rows.into_iter().skip(skip));
            });

            let events = EventSource::new("/api/events").expect("EventSource is constructible");

            let on_open = Closure::wrap(Box::new({
                let mut connected = connected;
                move |_: web_sys::Event| connected.set(true)
            }) as Box<dyn FnMut(web_sys::Event)>);
            events.set_onopen(Some(on_open.as_ref().unchecked_ref()));
            on_open.forget();

            // EventSource reconnects on its own; the badge just goes honest.
            let on_error = Closure::wrap(Box::new({
                let mut connected = connected;
                move |_: web_sys::Event| connected.set(false)
            }) as Box<dyn FnMut(web_sys::Event)>);
            events.set_onerror(Some(on_error.as_ref().unchecked_ref()));
            on_error.forget();

            let on_message = Closure::wrap(Box::new({
                let mut snapshot = snapshot;
                let mut history = history;
                let mut connected = connected;
                move |event: MessageEvent| {
                    let Some(text) = event.data().as_string() else {
                        return; // ignore malformed frames
                    };
                    connected.set(true);
                    if let Ok(next) = serde_json::from_str::<StatusSnapshot>(&text) {
                        history.with_mut(|h| {
                            h.push(next.clone());
                            if h.len() > MAX_HISTORY {
                                let excess = h.len() - MAX_HISTORY;
                                h.drain(..excess);
                            }
                        });
                        snapshot.set(Some(next));
                    }
                }
            }) as Box<dyn FnMut(MessageEvent)>);
            events.set_onmessage(Some(on_message.as_ref().unchecked_ref()));
            on_message.forget();

            let on_hash = Closure::wrap(Box::new({
                let mut page = page;
                move |_: web_sys::Event| {
                    let hash = web_sys::window()
                        .unwrap()
                        .location()
                        .hash()
                        .unwrap_or_default();
                    page.set(page_from_hash(&hash));
                }
            }) as Box<dyn FnMut(web_sys::Event)>);
            web_sys::window()
                .unwrap()
                .add_event_listener_with_callback("hashchange", on_hash.as_ref().unchecked_ref())
                .unwrap();
            on_hash.forget();

            // Nothing to clean up: the root component lives for the page's life,
            // and the stream is meant to survive tab switches.
        }
    });

    let current = snapshot.cloned();
    let reserve_state = current.as_ref().map(|s| s.reserve.state);
    // Pre-computed class strings: rsx attribute values follow `format!`
    // interpolation, which cannot contain string literals in `{…}`.
    let conn_class = if connected() {
        "badge-success"
    } else {
        "badge-error"
    };
    let live_class = if page() == Page::Live {
        "btn-active"
    } else {
        ""
    };
    let diag_class = if page() == Page::Diagnostics {
        "btn-active"
    } else {
        ""
    };

    rsx! {
        div { class: "min-h-screen bg-base-200 text-base-content",
            header { class: "sticky top-0 z-10 bg-base-100 shadow",
                div { class: "navbar px-4 flex-wrap gap-2",
                    div { class: "flex items-center gap-3",
                        h1 { class: "text-xl font-bold", "Meter Relay" }
                        span { class: "badge badge-ghost badge-sm", "rust · dioxus" }
                    }
                    div { class: "flex flex-wrap items-center gap-2",
                        if let Some(state) = reserve_state {
                            span { class: "badge badge-sm gap-1 {reserve_badge_class(state)}",
                                {reserve_label(state)}
                                Tip { down: true, text: reserve_detail(state).to_string() }
                            }
                        }
                        span { class: "badge badge-sm gap-1 {mode_badge_class(current.as_ref())}",
                            {mode(current.as_ref())}
                            Tip { down: true, text: mode_tip(current.as_ref()).to_string() }
                        }
                        span { class: "badge badge-sm {conn_class}",
                            if connected() { "live" } else { "disconnected" }
                        }
                        nav { class: "join", "aria-label": "Pages",
                            a { class: "join-item btn btn-sm {live_class}",
                                href: "#/",
                                "Live"
                            }
                            a { class: "join-item btn btn-sm {diag_class}",
                                href: "#/diagnostics",
                                "Diagnostics"
                            }
                        }
                    }
                }
            }

            // Kept mounted while hidden so the chart's history survives a tab
            // switch — the load-bearing line of the original shell.
            div { class: if page() == Page::Live { "block" } else { "hidden" },
                "aria-hidden": page() != Page::Live,
                LivePage { snapshot, history }
            }

            if page() == Page::Diagnostics {
                diagnostics::Diagnostics {}
            }

            footer { class: "footer footer-horizontal footer-center text-base-content/60 p-4 text-sm",
                div { class: "flex gap-6",
                    span { "meter-relay-rs" }
                    a { class: "link link-hover", href: "/stats", "/stats" }
                    a { class: "link link-hover", href: "/api/status", "/api/status" }
                    a { class: "link link-hover", href: "/api/connections", "/api/connections" }
                }
            }
        }
    }
}
