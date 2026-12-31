// Engine probes + the swap machinery: per-kind readiness/drain dialects,
// live-model resolution, VRAM gate, lease check, wake, do_swap with
// rollback, and route() — the decision core of the shim.
use std::process::Command;
use std::time::Duration;

use serde_json::{json, Value};

use crate::config::{t, Model};
use crate::httputil::{get_python_json, mono, py_round, sleep_secs};
use crate::params::PARAMS;
use crate::pyjson::Json;
use crate::state::STATE;

const PROBE_TIMEOUT: Duration = Duration::from_secs(3);
pub const WAIT_LOADED_TIMEOUT: f64 = 1500.0;

pub fn log(msg: &str) {
    println!("llm-router: {msg}");
}

// ---- probes (the five dialects) ----------------------------------------

/// The engine's /v1/status JSON, or None if its serve layer is not answering.
pub fn status_of(port: u16) -> Option<Json> {
    get_python_json(port, "/v1/status", PROBE_TIMEOUT)
}

/// (loaded, in_flight) from llama-server's /slots, or (None, None). An
/// answering /slots means loaded:true (llama-server serves only once the
/// model is fully loaded); the list counts busy slots (both spellings across
/// versions). A 404/absent endpoint counts as not-live.
pub fn llama_slots(port: u16) -> (Option<bool>, Option<i64>) {
    let Some(slots) = get_python_json(port, "/slots", PROBE_TIMEOUT) else {
        return (None, None);
    };
    let Json::Arr(arr) = slots else {
        return (None, None);
    };
    let busy = arr
        .iter()
        .filter(|s| {
            matches!(s, Json::Obj(_))
                && (s
                    .get("state")
                    .and_then(Json::as_str)
                    .map(|v| v.eq_ignore_ascii_case("processing"))
                    .unwrap_or(false)
                    || matches!(s.get("processing"), Some(Json::Bool(true))))
        })
        .count() as i64;
    (Some(true), Some(busy))
}

/// qwen4-vk's readiness endpoint, or None if the serve side is not up. It
/// opens its HTTP side only after the model is resident, so an answer means
/// loaded — no middle state.
pub fn vk_health(port: u16) -> Option<Json> {
    get_python_json(port, "/health", PROBE_TIMEOUT)
}

/// TensorFold's /v1/models JSON. Its server only answers this endpoint after
/// the checkpoint is resident; it has no separate /health contract.
pub fn tensorfold_models(port: u16) -> Option<Json> {
    get_python_json(port, "/v1/models", PROBE_TIMEOUT)
}

/// Radiance's /stats JSON, or None if its server is not up. An answer means
/// the weights are resident; /stats also carries in_flight (the drain signal).
pub fn radiance_stats(port: u16) -> Option<Json> {
    get_python_json(port, "/stats", PROBE_TIMEOUT)
}

// ---- per-model derived state -------------------------------------------

/// Is this table entry's engine loaded? (serve-up-but-loading -> False for
/// strata; the live_model() caller keeps that as a weaker "best" hint.)
pub fn loaded_of(m: &Model) -> bool {
    match m.kind() {
        "llama" => llama_slots(m.port).0.unwrap_or(false),
        "vk" => vk_health(m.port).is_some(),
        "tensorfold" => tensorfold_models(m.port).is_some(),
        "radiance" => radiance_stats(m.port).is_some(),
        _ => {
            let st = status_of(m.port);
            st.as_ref()
                .and_then(|s| s.get("loaded"))
                .map(|v| v.truthy())
                .unwrap_or(false)
        }
    }
}

/// Requests the engine is currently answering (best-effort: an unparseable
/// probe counts 0 — the same tolerance the strata path has).
pub fn inflight_of(m: &Model) -> i64 {
    match m.kind() {
        "llama" => llama_slots(m.port).1.unwrap_or(0),
        // vk and TensorFold report no in-flight count anywhere (one subprocess,
        // one lock): the shim's own per-port proxy count is the drain signal.
        "vk" | "tensorfold" => STATE
            .lock()
            .unwrap()
            .inflight
            .get(&m.port)
            .copied()
            .unwrap_or(0),
        "radiance" => {
            let st = radiance_stats(m.port);
            st.as_ref()
                .and_then(|s| s.get("in_flight"))
                .and_then(Json::int_saturating)
                .unwrap_or(0)
        }
        _ => {
            let st = status_of(m.port);
            st.as_ref()
                .and_then(|s| s.get("activity").and_then(|a| a.get("in_flight")))
                .and_then(Json::int_saturating)
                .unwrap_or(0)
        }
    }
}

/// The id of the model currently served (loaded > loading > none), or None.
pub fn live_model() -> Option<String> {
    let tables = t();
    let mut best: Option<String> = None;
    for m in &tables.models {
        // Always-on second-card lanes have their own lifetime. They must not
        // become the "live R9700" model or trigger a cross-card swap.
        if m.always {
            continue;
        }
        if loaded_of(m) {
            return Some(m.id.clone());
        }
        // llama/vk/TensorFold/Radiance serve exactly when loaded; no middle state.
        if matches!(m.kind(), "llama" | "vk" | "tensorfold" | "radiance") {
            continue;
        }
        if status_of(m.port).is_some() {
            // serve is up but the engine is loading/unloaded
            if best.is_none() {
                best = Some(m.id.clone());
            }
        }
    }
    best
}

// ---- VRAM / lease --------------------------------------------------------

/// amd-smi's free VRAM in MiB, or None (skip the gate — like gpu-mode.sh).
pub fn free_vram_mib() -> Option<i64> {
    // Python uses subprocess.run(..., capture_output=True, timeout=15) and
    // does not check the exit status before parsing stdout.
    let out = run_cmd(
        &["amd-smi", "metric", "-m", "--json"],
        Duration::from_secs(15),
    )
    .ok()?;
    let data: Value = serde_json::from_slice(&out.stdout).ok()?;
    // amd-smi 7.2.4 shape: {"gpu_data": [{"mem_usage": {"free_vram":
    // {"value": N, "unit": "MB"}}}]}. The old flat [ {...} ] form stays as a
    // fallback; a miss returns None and the caller skips the gate.
    let item = if let Some(obj) = data.as_object() {
        obj.get("gpu_data")?.as_array()?.first()?
    } else {
        data.as_array()?.first()?
    };
    item.get("mem_usage")?
        .get("free_vram")?
        .get("value")
        .and_then(crate::httputil::json_int_saturating)
}

/// Cached amd-smi reading: forked at most once per 10 s. The subprocess runs
/// without STATE held: a wedged amd-smi must not stall metrics or proxy counts.
static VRAM_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

pub fn vram_free_mib_cached() -> Option<i64> {
    let _guard = VRAM_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let now = mono();
    {
        let st = STATE.lock().unwrap();
        if now - st.vram_cache.0 <= 10.0 {
            return st.vram_cache.1;
        }
    }
    let mib = free_vram_mib();
    let mut st = STATE.lock().unwrap();
    st.vram_cache.1 = mib;
    st.vram_cache.0 = now;
    mib
}

/// Who gpu-mode handed the card to last. A missing/empty file means gpu-mode
/// has never run since boot, which is the llm lease.
pub fn lease_mode() -> String {
    match std::fs::read_to_string(&PARAMS.get().unwrap().lease_file) {
        Ok(s) => {
            let m = s.trim();
            if m.is_empty() {
                "llm".to_string()
            } else {
                m.to_string()
            }
        }
        Err(_) => "llm".to_string(),
    }
}

/// Wait (<=120 s) for `need` MiB to be free. amd-smi not answering counts as
/// "go": the gate is a margin against a not-yet-dead predecessor, not a
/// reservation.
pub fn wait_for_vram(need: i64) -> bool {
    if need <= 0 {
        return true;
    }
    let start = std::time::Instant::now();
    while start.elapsed().as_secs_f64() < 120.0 {
        match free_vram_mib() {
            None => return true,
            Some(free) if free >= need => return true,
            _ => sleep_secs(2.0),
        }
    }
    false
}

// ---- systemctl -----------------------------------------------------------

/// Run a command to completion with a timeout; kill it at the deadline.
/// (std's Child::wait_timeout is unstable; this poll loop is equivalent for
/// our purposes.)
fn run_cmd(args: &[&str], timeout: Duration) -> std::io::Result<std::process::Output> {
    let mut child = Command::new(args[0])
        .args(&args[1..])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()?;
    // Drain both pipes while the child runs. Reading them only after wait()
    // can deadlock a verbose command as soon as its pipe buffer fills.
    let mut stdout_handle = child.stdout.take().map(|mut pipe| {
        std::thread::spawn(move || {
            let mut v = Vec::new();
            let _ = std::io::Read::read_to_end(&mut pipe, &mut v);
            v
        })
    });
    let mut stderr_handle = child.stderr.take().map(|mut pipe| {
        std::thread::spawn(move || {
            let mut v = Vec::new();
            let _ = std::io::Read::read_to_end(&mut pipe, &mut v);
            v
        })
    });
    let start = std::time::Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let stdout = stdout_handle
                    .take()
                    .map(|h| h.join().unwrap_or_default())
                    .unwrap_or_default();
                let stderr = stderr_handle
                    .take()
                    .map(|h| h.join().unwrap_or_default())
                    .unwrap_or_default();
                return Ok(std::process::Output {
                    status,
                    stdout,
                    stderr,
                });
            }
            Ok(None) => {
                if start.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    if let Some(h) = stdout_handle.take() {
                        let _ = h.join();
                    }
                    if let Some(h) = stderr_handle.take() {
                        let _ = h.join();
                    }
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "command timed out",
                    ));
                }
                sleep_secs(0.1);
            }
            Err(e) => return Err(e),
        }
    }
}

/// Python's systemctl(): check=True — a non-zero exit is an error the caller
/// handles (never a traceback).
pub fn systemctl(action: &str, unit: &str) -> Result<(), String> {
    run_cmd(&["systemctl", action, unit], Duration::from_secs(300))
        .map_err(|e| format!("systemctl {action} {unit}: {e}"))?
        .status
        .success()
        .then_some(())
        .ok_or_else(|| format!("systemctl {action} {unit} failed"))
}

/// Poll until the target engine reports loaded. False if the unit gave up
/// (is-active fails) — do not wait it out. A spawn error counts as "active"
/// (Python's except-branch).
pub fn wait_loaded(m: &Model, timeout_s: f64) -> bool {
    let start = std::time::Instant::now();
    while start.elapsed().as_secs_f64() < timeout_s {
        if loaded_of(m) {
            return true;
        }
        // Python deliberately leaves this subprocess unbounded: only the
        // outer 1500 s deadline bounds the polling loop.
        let active = match Command::new("systemctl")
            .args(["is-active", "--quiet", &m.unit])
            .status()
        {
            Ok(status) => status.success(),
            Err(_) => true, // spawn error: treat as active
        };
        if !active {
            return false;
        }
        sleep_secs(5.0);
    }
    false
}

// ---- wake / swap ---------------------------------------------------------

/// Bring up the engine an alias falls back to when nothing is resident.
/// Called only with the swap lock held, only when live_model() is None and
/// the lease is the llm one. No engine is stopped — there is nothing to stop.
pub fn wake_default(alias: &crate::config::Alias) -> bool {
    let tables = t();
    let wake_id = alias.wake_id(&tables.boot);
    let Some(&idx) = tables.by_id.get(&wake_id) else {
        log(&format!(
            "alias {} names wake {}, which is not in the table",
            alias.id, wake_id
        ));
        return false;
    };
    let target = &tables.models[idx];
    let t0 = mono();
    log(&format!(
        "WAKE {wake_id} (nothing resident; unit {})",
        target.unit
    ));
    if !wait_for_vram(target.vram_min()) {
        log(&format!(
            "VRAM never reached {} MiB free; starting anyway",
            target.vram_min()
        ));
    }
    if let Err(e) = systemctl("start", &target.unit) {
        log(&format!("start {} failed: {e}", target.unit));
        STATE.lock().unwrap().wakes.failures += 1;
        return false;
    }
    if wait_loaded(target, WAIT_LOADED_TIMEOUT) {
        let secs = mono() - t0;
        let mut w = STATE.lock().unwrap();
        let rec = &mut w.wakes;
        rec.count += 1;
        rec.last_seconds = py_round(secs, 1);
        rec.model = Some(wake_id.clone());
        drop(w);
        log(&format!("wake done in {secs:.0}s: {wake_id} loaded"));
        return true;
    }
    STATE.lock().unwrap().wakes.failures += 1;
    log(&format!(
        "FAILED to bring up {wake_id}; journalctl -u {}",
        target.unit
    ));
    false
}

/// Outcome of do_swap — Python returned True / False / "busy" / None.
pub enum SwapOutcome {
    Ok,
    Failed,
    /// Still answering a request at the drain deadline; nothing was stopped.
    Busy,
    /// The live model went idle mid-swap (not ours to start).
    Idle,
}

fn record_swap(frm: &str, to: &str, seconds: f64, ok: bool) {
    let mut s = STATE.lock().unwrap();
    let r = &mut s.swaps;
    r.count += 1;
    r.last_seconds = py_round(seconds, 1);
    r.last_from = Some(frm.to_string());
    r.last_to = Some(to.to_string());
    r.last_ok = Some(ok);
}

/// Stop the live engine, start BY_ID[target_id], wait ready.
/// Called ONLY with the swap lock held and a live model that is not
/// target_id. Every systemctl failure lands on the 503/rollback path: a
/// failure BEFORE the stop needs no rollback; after the start attempt we put
/// the old unit back.
pub fn do_swap(target_id: &str) -> SwapOutcome {
    let tables = t();
    let Some(&tidx) = tables.by_id.get(target_id) else {
        return SwapOutcome::Idle; // unreachable: caller checks membership
    };
    let target = &tables.models[tidx];
    let Some(cur_id) = live_model() else {
        return SwapOutcome::Idle; // not ours to start (lease invariant)
    };
    if cur_id == target_id {
        return SwapOutcome::Ok; // someone else already made the swap
    }
    let cur = &tables.models[*tables.by_id.get(&cur_id).unwrap()];
    // Never pull the model out from under a running request. Wait for it to
    // drain; if it is still busy at the deadline, answer 409 and leave it
    // alone — a single-slot engine queues, it does not cancel.
    let drain = PARAMS.get().unwrap().drain_secs as f64;
    let start = std::time::Instant::now();
    let mut broke = false;
    let mut waited = false;
    while start.elapsed().as_secs_f64() < drain {
        let busy = inflight_of(cur);
        if busy <= 0 {
            broke = true;
            break;
        }
        if !waited {
            log(&format!(
                "WAIT {cur_id}: {busy} request(s) in flight; swapping to {target_id} when it finishes (max {}s)",
                PARAMS.get().unwrap().drain_secs
            ));
            waited = true;
        }
        sleep_secs(2.0);
    }
    // Python's while/else: the else-branch runs only when the deadline hit
    // without a break. With DRAIN_SECS=0 the loop never runs and the
    // `if DRAIN_SECS > 0` guard is false — proceed without the busy check.
    if !broke && drain > 0.0 {
        let busy = inflight_of(cur);
        if busy > 0 {
            log(&format!(
                "BUSY {cur_id}: {busy} request(s) still in flight after {}s; not swapping to {target_id}",
                PARAMS.get().unwrap().drain_secs
            ));
            return SwapOutcome::Busy;
        }
    }
    log(&format!(
        "SWAP {cur_id} -> {target_id} (unit {})",
        target.unit
    ));
    let t0 = mono();
    if let Err(e) = systemctl("stop", &cur.unit) {
        log(&format!(
            "stop {} failed: {e}; the live model stays put",
            cur.unit
        ));
        return SwapOutcome::Failed;
    }
    if !wait_for_vram(target.vram_min()) {
        log(&format!(
            "VRAM did not reach {} MiB free; starting anyway (before_load may stop sd-server)",
            target.vram_min()
        ));
    }
    let started = systemctl("start", &target.unit).is_ok();
    if !started {
        log(&format!("start {} failed", target.unit));
    }
    if started && wait_loaded(target, WAIT_LOADED_TIMEOUT) {
        let secs = mono() - t0;
        record_swap(&cur_id, target_id, secs, true);
        log(&format!("swap done in {secs:.0}s: {target_id} loaded"));
        return SwapOutcome::Ok;
    }
    record_swap(&cur_id, target_id, mono() - t0, false);
    log(&format!(
        "FAILED to bring up {target_id}; rolling {cur_id} back"
    ));
    if let Err(e) = systemctl("start", &cur.unit) {
        log(&format!("rollback start of {} failed too: {e}", cur.unit));
    }
    SwapOutcome::Failed
}

// ---- route ---------------------------------------------------------------

/// An error route() could not answer with a lane: (status, JSON body).
pub struct RouteError {
    pub status: u16,
    pub body: Value,
}

/// Resolve a request to (engine port, lane id), or the error JSON to answer
/// with. `target_id` is a table id OR a virtual alias.
pub fn route(target_id: &str) -> Result<(u16, String), RouteError> {
    let tables = t();
    // Always-on second-card lanes bypass the R9700 live-model, lease and
    // swap machinery entirely. Starting the unit here is only a recovery path
    // for an operator who stopped it; normal operation is wantedBy at boot.
    if let Some(&idx) = tables.by_id.get(target_id) {
        let target = &tables.models[idx];
        if target.always {
            if !loaded_of(target) {
                if let Err(e) = systemctl("start", &target.unit) {
                    return Err(RouteError {
                        status: 503,
                        body: json!({"error": {"type": "server_error", "message": format!(
                            "could not start always-on model {target_id} ({}): {e}", target.unit
                        )}}),
                    });
                }
                if !wait_loaded(target, WAIT_LOADED_TIMEOUT) {
                    return Err(RouteError {
                        status: 503,
                        body: json!({"error": {"type": "unavailable", "message": format!(
                            "always-on model {target_id} did not become ready; journalctl -u {}", target.unit
                        )}}),
                    });
                }
            }
            return Ok((target.port, target.id.clone()));
        }
    }
    if let Some(&aidx) = tables.by_alias.get(target_id) {
        // A virtual model names the CARD, not an engine: whatever is resident
        // answers and a swap is never considered. If nothing is resident the
        // alias may wake its `wake` target, but only while gpu-mode says the
        // card is on the llm lease.
        let mut live = live_model();
        if live.is_none() {
            let mode = lease_mode();
            if mode != "llm" {
                return Err(RouteError {
                    status: 503,
                    body: json!({"error": {"type": "unavailable", "message": format!(
                        "the R9700 is leased to gpu-mode {mode}: nothing is loaded, and \
                         the shim will not start a model while the card belongs to something else \
                         — run `gpu-mode llm` on zen3-nixos"
                    )}}),
                });
            }
            // A parallel request may have woken it while we queued.
            let _guard = SWAP_LOCK.lock().unwrap();
            live = live_model();
            if live.is_none() {
                let wake_id = tables.aliases[aidx].wake_id(&tables.boot);
                if !wake_default(&tables.aliases[aidx]) {
                    // Safe deviation: Python would KeyError here if the wake
                    // id is not in the table (wake_default already refused
                    // it) — answer with the same shape, minus the unit hint.
                    let hint = tables
                        .by_id
                        .get(&wake_id)
                        .map(|&i| format!(": journalctl -u {}", tables.models[i].unit))
                        .unwrap_or_default();
                    return Err(RouteError {
                        status: 503,
                        body: json!({"error": {"type": "server_error", "message": format!(
                            "alias {target_id} could not load {wake_id}{hint}"
                        )}}),
                    });
                }
                live = live_model();
            }
        }
        let live = live.unwrap_or_default();
        // Python's final "card went idle mid-wake" check:
        if !tables.by_id.contains_key(&live) {
            return Err(RouteError {
                status: 503,
                body: json!({"error": {"type": "unavailable", "message": "the card went idle mid-wake"}}),
            });
        }
        let port = tables.by_id[&live];
        return Ok((tables.models[port].port, live));
    }

    let Some(live) = live_model() else {
        return Err(RouteError {
            status: 503,
            body: json!({"error": {"type": "unavailable", "message":
                "no Strata engine is running: the R9700 is off the llm lease \
                 — run `gpu-mode llm` on zen3-nixos (the shim never starts a model itself)"}}),
        });
    };
    if live != target_id && tables.by_id.contains_key(target_id) {
        let _guard = SWAP_LOCK.lock().unwrap();
        match do_swap(target_id) {
            SwapOutcome::Ok => {}
            SwapOutcome::Idle => {
                return Err(RouteError {
                    status: 503,
                    body: json!({"error": {"type": "unavailable", "message": "the card went idle mid-swap"}}),
                });
            }
            SwapOutcome::Busy => {
                let lidx = tables.by_id[&live];
                return Err(RouteError {
                    status: 409,
                    // Python carries "_status" in the body and pops it before
                    // sending; the struct field is the single source of truth.
                    body: json!({"error": {"type": "conflict", "message": format!(
                        "{} is still answering a request; retry to switch to {} when it finishes (nothing was stopped)",
                        tables.models[lidx].id, target_id
                    )}}),
                });
            }
            SwapOutcome::Failed => {
                let lidx = tables.by_id[&live];
                let tidx = tables.by_id[target_id];
                return Err(RouteError {
                    status: 503,
                    body: json!({"error": {"type": "server_error", "message": format!(
                        "swap to {target_id} failed and {} was restarted; journalctl -u {} -u {}",
                        tables.models[lidx].id, tables.models[lidx].unit, tables.models[tidx].unit
                    )}}),
                });
            }
        }
    }
    let port = tables.by_id[target_id];
    Ok((tables.models[port].port, target_id.to_string()))
}

/// The swap lock — one swap at a time; requests for the other model queue
/// behind it. (Python: threading.Lock.)
pub static SWAP_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
