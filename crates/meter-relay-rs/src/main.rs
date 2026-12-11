// --- Shared: serde wire types the browser also speaks -----------------------
mod allocation;
mod diagnostics;
mod endpoint;
mod parser;
mod pid;
mod rawmodbus;
mod telemetry;
// ui::App is referenced by web.rs::router() on the native SSR pass, so the
// module lands in `native + web` builds; the wasm client is `web` alone. The
// browser surface inside stays cfg(target_arch)-gated item by item, like the
// Deserialize-vs-engine split in diagnostics.rs.
#[cfg(any(feature = "web", not(target_arch = "wasm32")))]
mod ui;
mod util;

// --- Native only: the control loop and everything that talks to it ----------
#[cfg(not(target_arch = "wasm32"))]
mod alerts;
#[cfg(not(target_arch = "wasm32"))]
mod config;
#[cfg(not(target_arch = "wasm32"))]
mod control;
#[cfg(not(target_arch = "wasm32"))]
mod controller;
#[cfg(not(target_arch = "wasm32"))]
mod discovery;
#[cfg(not(target_arch = "wasm32"))]
mod home_assistant;
#[cfg(not(target_arch = "wasm32"))]
mod influx;
#[cfg(not(target_arch = "wasm32"))]
mod inverter_controller;
#[cfg(not(target_arch = "wasm32"))]
mod inverters;
#[cfg(not(target_arch = "wasm32"))]
mod meter;
#[cfg(not(target_arch = "wasm32"))]
mod registers;
#[cfg(not(target_arch = "wasm32"))]
mod serial;
#[cfg(not(target_arch = "wasm32"))]
mod stream;
#[cfg(not(target_arch = "wasm32"))]
mod transport;
#[cfg(not(target_arch = "wasm32"))]
mod web;

#[cfg(feature = "server")]
use std::sync::Arc;

#[cfg(feature = "server")]
use anyhow::Context;
#[cfg(feature = "server")]
use tracing_subscriber::EnvFilter;

#[cfg(feature = "server")]
use crate::config::Config;
#[cfg(feature = "server")]
use crate::controller::Controller;

#[cfg(feature = "server")]
#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| EnvFilter::new("meter_relay=info,tower_http=warn")),
        )
        .init();

    let config = Arc::new(Config::from_env().context("loading configuration")?);

    if config.discovery.only {
        return report_endpoints(&config).await;
    }

    tracing::info!(
        inverters = ?config.inverters.iter().map(|inv| inv.id()).collect::<Vec<_>>(),
        discovery = config.discovery.mode.as_str(),
        strict = config.discovery.strict,
        "starting meter-relay (Rust)"
    );

    let controller = Controller::new(config).context("building the controller")?;
    controller.run().await
}

/// `MR_DISCOVERY_ONLY=1`: say what each endpoint is and exit.
///
/// A one-shot version of the phase the service runs at startup, for the times
/// the physical wiring has changed and the question is "which cable went
/// where?". It reads and probes but never serves or controls anything, needs no
/// publishing credentials, and exits non-zero when a required connection could
/// not be identified — so it can gate a deploy script.
#[cfg(all(feature = "server", not(target_arch = "wasm32")))]
async fn report_endpoints(config: &Config) -> anyhow::Result<()> {
    let outcome = discovery::discover(config, None).await;

    for line in &outcome.report.log {
        println!("  {line}");
    }
    println!();
    println!(
        "{:<34} {:<15} {:<8} {:<11} {:>6}  METHOD",
        "ENDPOINT", "ROLE", "IDENTITY", "STATUS", "CONF"
    );
    for assignment in &outcome.assignments {
        let endpoint = assignment
            .endpoint
            .as_ref()
            .map(|endpoint| endpoint.to_string())
            .unwrap_or_else(|| "—".to_string());
        println!(
            "{:<34} {:<15} {:<8} {:<11} {:>6.2}  {}",
            endpoint,
            assignment.role.as_str(),
            assignment.identity.clone().unwrap_or_else(|| "—".to_string()),
            if assignment.identified {
                "identified"
            } else {
                "unverified"
            },
            assignment.identification.confidence,
            assignment.identification.method,
        );
    }
    println!();

    let missing = outcome.unidentified_required();
    if missing.is_empty() {
        println!(
            "all {} required connection(s) identified in {} ms",
            outcome.report.assigned, outcome.report.duration_ms
        );
        Ok(())
    } else {
        anyhow::bail!("unidentified required connections: {}", missing.join(", "))
    }
}

/// The wasm pass: `dx build --platform web` enables `web` and compiles this
/// entry into the client bundle. Stage 4 replaces the placeholder with the
/// real Live/Diagnostics pages.
#[cfg(feature = "web")]
fn main() {
    dioxus::launch(ui::App);
}
