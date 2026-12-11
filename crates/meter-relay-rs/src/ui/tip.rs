//! The hover explainer chip. The Solid original hand-rolled `.tip` CSS;
//! daisyUI's `tooltip` is the same interaction with the same plain-text body,
//! so this is the one component the port gives a different (smaller) DOM.
//!
//! `text` is an owned `String` rather than `&'static str`: the dynamic tips
//! interpolate live numbers, and a static-only prop would force a `Box::leak`
//! per re-render. dioxus 0.7 has no `#[prop(default)]` — optional props are
//! `Option<T>` (the builder defaults them to `None`).

use dioxus::prelude::*;

#[component]
pub fn Tip(text: String, down: Option<bool>) -> Element {
    let side = if down.unwrap_or(false) { "tooltip-bottom" } else { "tooltip-top" };
    rsx! {
        span { class: "tooltip {side} cursor-help text-base-content/40",
            "data-tooltip": text,
            "ⓘ"
        }
    }
}
