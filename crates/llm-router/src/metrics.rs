// The shim's own counters, rendered two ways from ONE computed snapshot:
// GET /swap/metrics (JSON) and GET /swap/metrics/prometheus (Prometheus text,
// scraped by the Grafana stack on N100-NAS). Metric names and formats are
// preserved exactly — the scrape config depends on them.
use serde_json::{json, Value};

use crate::config::t;
use crate::engine::{lease_mode, live_model, loaded_of, vram_free_mib_cached};
use crate::httputil::py_round;
use crate::state::{now_secs, STATE};

pub struct ModelRow {
    pub model: String,
    pub unit: String,
    pub port: u16,
    pub kind: String,
    pub live: bool,
    pub inflight: i64,
    pub requests: i64,
    pub errors: i64,
    pub seconds_busy: f64,
    pub tokens_out: i64,
    pub tokens_in: i64,
    pub stream_bytes: i64,
    pub tok_per_s: Option<f64>,
    pub prefill_tok_s_approx: Option<f64>,
    pub first_token_s_avg: Option<f64>,
    pub draft_attempts: i64,
    pub draft_accepted: i64,
    pub draft_accept_pct: Option<f64>,
    pub reasoning_chars: i64,
    pub reasoning_chars_max: i64,
    pub reasoning_chars_per_request: Option<f64>,
    pub turns_no_tool_call: i64,
}

pub struct AliasRow {
    pub alias: String,
    pub wake: String,
    pub live: Option<String>,
    pub requests: i64,
    pub errors: i64,
    pub seconds_busy: f64,
    pub tokens_out: i64,
    pub tokens_in: i64,
    pub tok_per_s: Option<f64>,
    pub reasoning_chars: i64,
    pub turns_no_tool_call: i64,
}

pub struct Snapshot {
    pub started: f64,
    pub uptime_seconds: f64,
    pub live: Option<String>,
    pub vram_free_mib: Option<i64>,
    pub lease: String,
    pub swaps_count: i64,
    pub swaps_last_seconds: f64,
    pub swaps_last_from: Option<String>,
    pub swaps_last_to: Option<String>,
    pub swaps_last_ok: Option<bool>,
    pub wakes_count: i64,
    pub wakes_failures: i64,
    pub wakes_last_seconds: f64,
    pub wakes_model: Option<String>,
    pub models: Vec<ModelRow>,
    pub aliases: Vec<AliasRow>,
}

/// Compute the snapshot (Python's _metrics()).
pub fn build() -> Snapshot {
    let tables = t();
    let live = live_model();
    let st = STATE.lock().unwrap();
    let mut models = Vec::with_capacity(tables.models.len());
    for m in &tables.models {
        let s = st.stats.get(&m.id).cloned().unwrap_or_default();
        let secs = s.seconds;
        let out = s.tokens_out;
        let first_n = s.first_token_count;
        let draft = s.draft_attempts;
        models.push(ModelRow {
            model: m.id.clone(),
            unit: m.unit.clone(),
            port: m.port,
            kind: m.kind().to_string(),
            live: if m.always {
                loaded_of(m)
            } else {
                Some(m.id.as_str()) == live.as_deref()
            },
            inflight: st.inflight.get(&m.port).copied().unwrap_or(0),
            requests: s.requests,
            errors: s.errors,
            seconds_busy: py_round(secs, 2),
            tokens_out: out,
            tokens_in: s.tokens_in,
            stream_bytes: s.stream_bytes,
            tok_per_s: if secs > 0.0 && out != 0 {
                Some(py_round(out as f64 / secs, 1))
            } else {
                None
            },
            prefill_tok_s_approx: if s.tokens_in != 0 && s.first_token_seconds != 0.0 {
                Some(py_round(s.tokens_in as f64 / s.first_token_seconds, 1))
            } else {
                None
            },
            first_token_s_avg: if first_n != 0 {
                Some(py_round(s.first_token_seconds / first_n as f64, 3))
            } else {
                None
            },
            draft_attempts: draft,
            draft_accepted: s.draft_accepted,
            draft_accept_pct: if draft != 0 {
                Some(py_round(100.0 * s.draft_accepted as f64 / draft as f64, 1))
            } else {
                None
            },
            reasoning_chars: s.reasoning_chars,
            reasoning_chars_max: s.reasoning_chars_max,
            reasoning_chars_per_request: if s.requests != 0 {
                Some(py_round(s.reasoning_chars as f64 / s.requests as f64, 1))
            } else {
                None
            },
            turns_no_tool_call: s.turns_no_tool_call,
        });
    }
    let mut aliases = Vec::with_capacity(tables.aliases.len());
    for a in &tables.aliases {
        let s = st.alias_stats.get(&a.id).cloned().unwrap_or_default();
        let secs = s.seconds;
        let out = s.tokens_out;
        aliases.push(AliasRow {
            alias: a.id.clone(),
            wake: a.wake_id(&tables.boot),
            live: live.clone(),
            requests: s.requests,
            errors: s.errors,
            seconds_busy: py_round(secs, 2),
            tokens_out: out,
            tokens_in: s.tokens_in,
            tok_per_s: if secs > 0.0 && out != 0 {
                Some(py_round(out as f64 / secs, 1))
            } else {
                None
            },
            reasoning_chars: s.reasoning_chars,
            turns_no_tool_call: s.turns_no_tool_call,
        });
    }
    // Copy the swap/wake records out, then DROP the lock:
    // vram_free_mib_cached() locks STATE again (non-reentrant mutex).
    let (sw_count, sw_last_seconds, sw_last_from, sw_last_to, sw_last_ok) = {
        let sw = &st.swaps;
        (
            sw.count,
            sw.last_seconds,
            sw.last_from.clone(),
            sw.last_to.clone(),
            sw.last_ok,
        )
    };
    let (wk_count, wk_failures, wk_last_seconds, wk_model) = {
        let wk = &st.wakes;
        (wk.count, wk.failures, wk.last_seconds, wk.model.clone())
    };
    drop(st);
    Snapshot {
        started: *crate::STARTED_SECS,
        uptime_seconds: py_round(now_secs() - *crate::STARTED_SECS, 1),
        live,
        vram_free_mib: vram_free_mib_cached(),
        lease: lease_mode(),
        swaps_count: sw_count,
        swaps_last_seconds: sw_last_seconds,
        swaps_last_from: sw_last_from,
        swaps_last_to: sw_last_to,
        swaps_last_ok: sw_last_ok,
        wakes_count: wk_count,
        wakes_failures: wk_failures,
        wakes_last_seconds: wk_last_seconds,
        wakes_model: wk_model,
        models,
        aliases,
    }
}

fn opt_f(v: &Option<f64>) -> Value {
    match v {
        Some(x) => json!(x),
        None => Value::Null,
    }
}

/// GET /swap/metrics — the shim's own counters, per lane.
pub fn render_json(snap: &Snapshot) -> Value {
    let mut swaps = serde_json::Map::new();
    swaps.insert("count".into(), json!(snap.swaps_count));
    swaps.insert("last_seconds".into(), json!(snap.swaps_last_seconds));
    swaps.insert(
        "last_from".into(),
        match &snap.swaps_last_from {
            Some(x) => json!(x),
            None => Value::Null,
        },
    );
    swaps.insert(
        "last_to".into(),
        match &snap.swaps_last_to {
            Some(x) => json!(x),
            None => Value::Null,
        },
    );
    // Python's SWAPS dict lacks last_ok until the first record_swap().
    if let Some(ok) = snap.swaps_last_ok {
        swaps.insert("last_ok".into(), json!(ok));
    }
    let mut wakes = serde_json::Map::new();
    wakes.insert("count".into(), json!(snap.wakes_count));
    wakes.insert("failures".into(), json!(snap.wakes_failures));
    wakes.insert("last_seconds".into(), json!(snap.wakes_last_seconds));
    wakes.insert(
        "model".into(),
        match &snap.wakes_model {
            Some(x) => json!(x),
            None => Value::Null,
        },
    );

    let model_rows: Vec<Value> = snap
        .models
        .iter()
        .map(|r| {
            json!({
                "model": r.model,
                "unit": r.unit,
                "port": r.port,
                "kind": r.kind,
                "live": r.live,
                "inflight": r.inflight,
                "requests": r.requests,
                "errors": r.errors,
                "seconds_busy": r.seconds_busy,
                "tokens_out": r.tokens_out,
                "tokens_in": r.tokens_in,
                "stream_bytes": r.stream_bytes,
                "tok_per_s": opt_f(&r.tok_per_s),
                "prefill_tok_s_approx": opt_f(&r.prefill_tok_s_approx),
                "first_token_s_avg": opt_f(&r.first_token_s_avg),
                "draft_attempts": r.draft_attempts,
                "draft_accepted": r.draft_accepted,
                "draft_accept_pct": opt_f(&r.draft_accept_pct),
                "reasoning_chars": r.reasoning_chars,
                "reasoning_chars_max": r.reasoning_chars_max,
                "reasoning_chars_per_request": opt_f(&r.reasoning_chars_per_request),
                "turns_no_tool_call": r.turns_no_tool_call,
            })
        })
        .collect();
    let alias_rows: Vec<Value> = snap
        .aliases
        .iter()
        .map(|r| {
            json!({
                "alias": r.alias,
                "wake": r.wake,
                "live": r.live,
                "requests": r.requests,
                "errors": r.errors,
                "seconds_busy": r.seconds_busy,
                "tokens_out": r.tokens_out,
                "tokens_in": r.tokens_in,
                "tok_per_s": opt_f(&r.tok_per_s),
                "reasoning_chars": r.reasoning_chars,
                "turns_no_tool_call": r.turns_no_tool_call,
            })
        })
        .collect();

    json!({
        "service": "llm-router",
        "started": snap.started,
        "uptime_seconds": snap.uptime_seconds,
        "live": snap.live,
        "vram_free_mib": snap.vram_free_mib,
        "swaps": swaps,
        "wakes": wakes,
        "lease": snap.lease,
        "models": model_rows,
        "aliases": alias_rows,
    })
}

/// Format a metric value the way Python's f-string would: ints bare, floats
/// via repr (integral -> "X.0").
fn pv_i(v: i64) -> String {
    format!("{v}")
}
fn pv_f(v: f64) -> String {
    crate::httputil::py_float_str(v)
}
/// GET /swap/metrics/prometheus — the same counters in Prometheus text format.
pub fn render_prometheus(snap: &Snapshot) -> String {
    let mut lines: Vec<String> = vec![
        format!("strata_swap_uptime_seconds {}", pv_f(snap.uptime_seconds)),
        format!("strata_swap_swaps_total {}", pv_i(snap.swaps_count)),
        format!(
            "strata_swap_swap_seconds_last {}",
            pv_f(snap.swaps_last_seconds)
        ),
        format!("strata_swap_wakes_total {}", pv_i(snap.wakes_count)),
        format!(
            "strata_swap_wake_seconds_last {}",
            pv_f(snap.wakes_last_seconds)
        ),
    ];
    if let Some(v) = snap.vram_free_mib {
        lines.push(format!("strata_swap_vram_free_mib {}", pv_i(v)));
    }
    for r in &snap.models {
        let q = format!("model=\"{}\"", r.model);
        lines.push(format!(
            "strata_swap_requests_total{{{q}}} {}",
            pv_i(r.requests)
        ));
        lines.push(format!(
            "strata_swap_errors_total{{{q}}} {}",
            pv_i(r.errors)
        ));
        lines.push(format!(
            "strata_swap_seconds_total{{{q}}} {}",
            pv_f(r.seconds_busy)
        ));
        lines.push(format!(
            "strata_swap_tokens_out_total{{{q}}} {}",
            pv_i(r.tokens_out)
        ));
        lines.push(format!(
            "strata_swap_tokens_in_total{{{q}}} {}",
            pv_i(r.tokens_in)
        ));
        lines.push(format!(
            "strata_swap_stream_bytes_total{{{q}}} {}",
            pv_i(r.stream_bytes)
        ));
        lines.push(format!("strata_swap_inflight{{{q}}} {}", pv_i(r.inflight)));
        lines.push(format!(
            "strata_swap_model_loaded{{{q}}} {}",
            if r.live { 1 } else { 0 }
        ));
        if let Some(v) = r.first_token_s_avg {
            lines.push(format!(
                "strata_swap_first_token_seconds_avg{{{q}}} {}",
                pv_f(v)
            ));
        }
        if let Some(v) = r.prefill_tok_s_approx {
            lines.push(format!(
                "strata_swap_prefill_tok_s_approx{{{q}}} {}",
                pv_f(v)
            ));
        }
        if r.draft_attempts != 0 {
            lines.push(format!(
                "strata_swap_draft_attempts_total{{{q}}} {}",
                pv_i(r.draft_attempts)
            ));
            lines.push(format!(
                "strata_swap_draft_accepted_total{{{q}}} {}",
                pv_i(r.draft_accepted)
            ));
        }
        lines.push(format!(
            "strata_swap_reasoning_chars_total{{{q}}} {}",
            pv_i(r.reasoning_chars)
        ));
        lines.push(format!(
            "strata_swap_reasoning_chars_max{{{q}}} {}",
            pv_i(r.reasoning_chars_max)
        ));
        lines.push(format!(
            "strata_swap_turns_no_tool_call_total{{{q}}} {}",
            pv_i(r.turns_no_tool_call)
        ));
    }
    for r in &snap.aliases {
        let q = format!("alias=\"{}\"", r.alias);
        lines.push(format!(
            "strata_swap_alias_requests_total{{{q}}} {}",
            pv_i(r.requests)
        ));
        lines.push(format!(
            "strata_swap_alias_errors_total{{{q}}} {}",
            pv_i(r.errors)
        ));
        lines.push(format!(
            "strata_swap_alias_seconds_total{{{q}}} {}",
            pv_f(r.seconds_busy)
        ));
        lines.push(format!(
            "strata_swap_alias_tokens_out_total{{{q}}} {}",
            pv_i(r.tokens_out)
        ));
        lines.push(format!(
            "strata_swap_alias_tokens_in_total{{{q}}} {}",
            pv_i(r.tokens_in)
        ));
        lines.push(format!(
            "strata_swap_alias_reasoning_chars_total{{{q}}} {}",
            pv_i(r.reasoning_chars)
        ));
        lines.push(format!(
            "strata_swap_alias_turns_no_tool_call_total{{{q}}} {}",
            pv_i(r.turns_no_tool_call)
        ));
    }
    lines.join("\n") + "\n"
}
