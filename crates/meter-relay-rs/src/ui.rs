//! The Dioxus client (wasm pass).
//!
//! Stage 2 of the dashboard migration keeps a placeholder so both build passes
//! compile from day one; Stage 4 replaces this with the Live and Diagnostics
//! pages built from the shared `telemetry`/`diagnostics` wire types.

use dioxus::prelude::*;

#[component]
pub fn App() -> Element {
    rsx! {
        div { "meter-relay" }
    }
}
