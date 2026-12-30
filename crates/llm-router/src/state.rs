// Global mutable state behind ONE mutex (stats, alias stats, swap/wake
// records, per-port inflight counts, VRAM cache). Contention is negligible:
// the hot path only touches it at request end and during swaps.
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::SystemTime;

/// One lane's (or alias's) cumulative counters — the exact 13-field schema
/// of Python's stat().
#[derive(Default, Clone)]
pub struct LaneStats {
    pub requests: i64,
    pub errors: i64,
    pub seconds: f64,
    pub first_token_seconds: f64,
    pub first_token_count: i64,
    pub tokens_out: i64,
    pub tokens_in: i64,
    pub stream_bytes: i64,
    pub draft_attempts: i64,
    pub draft_accepted: i64,
    pub reasoning_chars: i64,
    pub reasoning_chars_max: i64,
    pub turns_no_tool_call: i64,
}

#[derive(Default)]
pub struct SwapRecord {
    pub count: i64,
    pub last_seconds: f64,
    pub last_from: Option<String>,
    pub last_to: Option<String>,
    // Python's SWAPS dict lacks last_ok until the first record_swap() adds it;
    // skip_serializing_if reproduces that exactly in /swap/metrics JSON.
    pub last_ok: Option<bool>,
}

#[derive(Default)]
pub struct WakeRecord {
    pub count: i64,
    pub failures: i64,
    pub last_seconds: f64,
    pub model: Option<String>,
}

#[derive(Default)]
pub struct Global {
    pub stats: HashMap<String, LaneStats>,
    pub alias_stats: HashMap<String, LaneStats>,
    pub swaps: SwapRecord,
    pub wakes: WakeRecord,
    /// Requests this shim is streaming to each engine port (the vk drain
    /// signal). Clamped at 0 like Python's count_proxy.
    pub inflight: HashMap<u16, i64>,
    /// (monotonic seconds, cached mib) — amd-smi forked at most once per
    /// 10 s. Starts EXPIRED (NEG_INFINITY): Python's time.monotonic() is
    /// system uptime, so its at=0 cache is already stale on the first call;
    /// our process-relative mono() would otherwise suppress the first read.
    pub vram_cache: (f64, Option<i64>),
}

pub static STATE: std::sync::LazyLock<Mutex<Global>> = std::sync::LazyLock::new(|| {
    Mutex::new(Global {
        stats: HashMap::new(),
        alias_stats: HashMap::new(),
        swaps: SwapRecord {
            count: 0,
            last_seconds: 0.0,
            last_from: None,
            last_to: None,
            last_ok: None,
        },
        wakes: WakeRecord {
            count: 0,
            failures: 0,
            last_seconds: 0.0,
            model: None,
        },
        inflight: HashMap::new(),
        vram_cache: (f64::NEG_INFINITY, None),
    })
});

/// Python's stat(): fetch-or-create a lane row.
pub fn stat<'a>(table: &'a mut HashMap<String, LaneStats>, key: &str) -> &'a mut LaneStats {
    table.entry(key.to_string()).or_default()
}

/// Fold one proxied request's counters into a lane's (or alias's) row —
/// Python's accumulate(). `status` is the upstream HTTP status (None = never
/// got one, e.g. connect failed).
pub fn accumulate(
    table: &mut HashMap<String, LaneStats>,
    key: &str,
    a: &ProxyAccumulator,
    status: Option<i64>,
    secs: f64,
) {
    let s = stat(table, key);
    s.requests += 1;
    s.seconds += secs;
    s.stream_bytes += a.bytes;
    if let Some(first) = a.first {
        s.first_token_seconds += first;
        s.first_token_count += 1;
    }
    s.tokens_out += a.out;
    s.tokens_in += a.in_;
    s.draft_attempts += a.draft;
    s.draft_accepted += a.accepted;
    s.reasoning_chars += a.reasoning;
    if a.reasoning > s.reasoning_chars_max {
        s.reasoning_chars_max = a.reasoning;
    }
    if a.tools_declared && !a.tool_calls {
        s.turns_no_tool_call += 1;
    }
    if status.unwrap_or(0) >= 400 {
        s.errors += 1;
    }
}

/// The per-request accumulator the proxy fills while streaming — Python's
/// `acc` dict.
#[derive(Default)]
pub struct ProxyAccumulator {
    pub bytes: i64,
    pub first: Option<f64>,
    pub out: i64,
    pub in_: i64,
    pub draft: i64,
    pub accepted: i64,
    pub reasoning: i64,
    pub tool_calls: bool,
    pub tools_declared: bool,
    /// Content capture (contentlog.rs): set per-request by the proxy when
    /// LLM_ROUTER_CONTENT_LOG is on and the path generates content; the raw
    /// response body accumulates here, bounded by contentlog::BODY_CAP.
    pub capture: bool,
    pub body: Vec<u8>,
    pub body_truncated: bool,
}

pub fn now_secs() -> f64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

/// Per-port in-flight proxy count (the vk drain rule). Python:
/// `INFLIGHT[port] = max(0, INFLIGHT.get(port, 0) + delta)` under INFLIGHT_LOCK.
pub fn count_proxy(port: u16, delta: i64) {
    let mut g = STATE.lock().unwrap();
    let cur = *g.inflight.get(&port).unwrap_or(&0);
    g.inflight.insert(port, std::cmp::max(0, cur + delta));
}
