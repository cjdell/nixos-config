// Environment knobs, parsed once at startup (Python read them at module
// load; the unit never changes them mid-run).
use std::sync::OnceLock;

pub struct Params {
    pub config_path: String,
    pub listen_port: u16,
    pub lease_file: String,
    pub probe_max_tokens: i64,
    pub probe_max_chars: i64,
    pub drain_secs: i64,
}

pub static PARAMS: OnceLock<Params> = OnceLock::new();

fn env_i(name: &str, default: i64) -> i64 {
    std::env::var(name)
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(default)
}

pub fn init() -> &'static Params {
    PARAMS.get_or_init(|| Params {
        config_path: std::env::var("SWAP_CONFIG")
            .unwrap_or_else(|_| "/etc/strata-swap.json".to_string()),
        listen_port: env_i("SWAP_LISTEN_PORT", 8080) as u16,
        // Absent lease file = gpu-mode never ran since boot = the llm lease.
        lease_file: std::env::var("SWAP_LEASE_FILE")
            .unwrap_or_else(|_| "/var/lib/gpu-mode/lease".to_string()),
        probe_max_tokens: env_i("SWAP_PROBE_MAX_TOKENS", 4),
        probe_max_chars: env_i("SWAP_PROBE_MAX_CHARS", 1024),
        drain_secs: env_i("SWAP_DRAIN_SECS", 180),
    })
}
