// Config table (LLM_ROUTER_CONFIG): the same JSON ./strata.nix writes, parsed once
// at startup. `default_port` is present in the file but unused by the shim —
// ignored here, exactly as the Python did.
use std::collections::HashMap;
use std::sync::OnceLock;

use serde::Deserialize;

/// The parsed table + its lookup indexes (Python's MODELS / BY_ID / BOOT /
/// ALIASES / BY_ALIAS module globals).
pub struct Tables {
    pub models: Vec<Model>,
    pub by_id: HashMap<String, usize>,
    pub boot: String,
    pub aliases: Vec<Alias>,
    pub by_alias: HashMap<String, usize>,
}

pub static TABLES: OnceLock<Tables> = OnceLock::new();

/// Python's module-level load: parse once, build indexes, BOOT = first id.
pub fn init(config_path: &str) -> Result<&'static Tables, String> {
    let raw = std::fs::read_to_string(config_path)
        .map_err(|e| format!("cannot read LLM_ROUTER_CONFIG {config_path}: {e}"))?;
    let cfg: Config = serde_json::from_str(&raw)
        .map_err(|e| format!("cannot parse LLM_ROUTER_CONFIG {config_path}: {e}"))?;
    let mut by_id = HashMap::new();
    for (i, m) in cfg.models.iter().enumerate() {
        by_id.insert(m.id.clone(), i);
    }
    let boot = cfg
        .models
        .first()
        .ok_or_else(|| "LLM_ROUTER_CONFIG has no models".to_string())?
        .id
        .clone();
    let mut by_alias = HashMap::new();
    for (i, a) in cfg.aliases.iter().flatten().enumerate() {
        by_alias.insert(a.id.clone(), i);
    }
    Ok(TABLES.get_or_init(|| Tables {
        models: cfg.models,
        by_id,
        boot,
        aliases: cfg.aliases.unwrap_or_default(),
        by_alias,
    }))
}

pub fn t() -> &'static Tables {
    TABLES.get().expect("config initialized")
}

#[derive(Debug, Deserialize)]
pub struct Config {
    pub models: Vec<Model>,
    #[serde(default)]
    pub aliases: Option<Vec<Alias>>,
}

#[derive(Debug, Deserialize)]
pub struct Model {
    pub id: String,
    pub unit: String,
    pub port: u16,
    // Python: m.get("vram_min_mib", 0) — absent means "no gate".
    #[serde(default)]
    pub vram_min_mib: Option<i64>,
    // Python: m.get("kind") — None means "strata".
    #[serde(default)]
    pub kind: Option<String>,
    // Python: m.get("max_ctx") — the window the shim injects into meta.n_ctx
    // for engines whose /v1/models reports only an id.
    #[serde(default)]
    pub max_ctx: Option<i64>,
    // An always-on engine on another GPU. It is advertised and routed directly,
    // but is not part of the single-R9700 live-model/swap/lease state machine.
    #[serde(default)]
    pub always: bool,
}

#[derive(Debug, Deserialize)]
pub struct Alias {
    pub id: String,
    // Python: a.get("wake") or BOOT — the table id to load when nothing is
    // resident (default: the primary/boot model).
    #[serde(default)]
    pub wake: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub modalities: Option<Vec<String>>,
}

impl Model {
    pub fn vram_min(&self) -> i64 {
        self.vram_min_mib.unwrap_or(0)
    }
    /// Python: `m.get("kind")` — the default is the string "strata" wherever
    /// it is compared, so normalise once here.
    pub fn kind(&self) -> &str {
        self.kind.as_deref().unwrap_or("strata")
    }
}

impl Alias {
    pub fn wake_id(&self, boot: &str) -> String {
        // Python's `a.get("wake") or BOOT`: an empty string is false too.
        self.wake
            .as_ref()
            .filter(|w| !w.is_empty())
            .cloned()
            .unwrap_or_else(|| boot.to_string())
    }
}
