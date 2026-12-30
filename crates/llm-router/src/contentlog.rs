// Generated-content capture — LLM_ROUTER_CONTENT_LOG names a JSONL file and
// every proxied GENERATION request appends one record when it finishes. The
// incident this exists for: 2026-12-30, breadchonk-nano compaction ran four
// attempts to finish=length at the 32,768-token cap and the generated text
// left no trace anywhere — the metrics said a loop, nothing said what it
// looped on. Off unless the env var names a file; strata.nix points it at
// /var/log/llm-router/content.jsonl.
//
// Std only, append-only, one line per record. Rotation renames the file to
// <name>.1 at ROTATE_BYTES and keeps a single generation: this is a debugging
// aid, not an archive.

use std::io::Write;
use std::sync::Mutex;
use std::sync::OnceLock;

/// Per-response capture bound: the body buffer stops growing here and the
/// excess is counted (body_truncated) but dropped. 32 MiB of raw response
/// body is far beyond any realistic completion, so the cap only ever clips
/// pathological streams — the very case this log exists to diagnose.
pub const BODY_CAP: usize = 32 * 1024 * 1024;

/// Rename threshold in bytes written: past this the file becomes <file>.1
/// (replacing the previous generation) and a fresh file starts.
const ROTATE_BYTES: u64 = 64 * 1024 * 1024;

struct Log {
    path: std::path::PathBuf,
    file: std::fs::File,
    written: u64,
}

enum Slot {
    /// Nothing tried yet.
    Unopened,
    Open(Log),
    /// Open (or a later write) failed: say so once on stderr and stay off for
    /// the rest of the process rather than spamming per request.
    Dead,
}

static LOG: OnceLock<Mutex<Slot>> = OnceLock::new();

/// Append one JSON line (the newline is added here). Best-effort: an I/O
/// error disables the log for the rest of the process rather than failing the
/// request — same posture as every other metrics hook in the shim.
pub fn write_line(line: &str) {
    let Some(path) = crate::params::PARAMS.get().and_then(|p| p.content_log.clone()) else {
        return;
    };
    let mut guard = LOG
        .get_or_init(|| Mutex::new(Slot::Unopened))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let dead = match &mut *guard {
        Slot::Dead => true,
        Slot::Open(log) => write_line_to(log, &path, line),
        Slot::Unopened => match open(path.as_ref()) {
            Ok(file) => {
                let written = file.metadata().map(|m| m.len()).unwrap_or(0);
                let mut log = Log {
                    path: std::path::PathBuf::from(&path),
                    file,
                    written,
                };
                let d = write_line_to(&mut log, &path, line);
                if !d {
                    *guard = Slot::Open(log);
                }
                d
            }
            Err(e) => {
                eprintln!("llm-router: content log off (cannot open {path}: {e})");
                true
            }
        },
    };
    if dead {
        *guard = Slot::Dead;
    }
}

fn open(path: &std::path::Path) -> std::io::Result<std::fs::File> {
    std::fs::OpenOptions::new()
        .append(true)
        .create(true)
        .open(path)
}

/// Write one line into `log`, rotating first when the file is already past
/// ROTATE_BYTES. Returns true when the log should be considered dead (a
/// failed reopen or write) — the caller then parks Slot::Dead.
fn write_line_to(log: &mut Log, path: &str, line: &str) -> bool {
    if log.written.saturating_add(line.len() as u64) > ROTATE_BYTES {
        let rotated = rotated_path(&log.path);
        let _ = std::fs::rename(&log.path, &rotated);
        match open(&log.path) {
            Ok(file) => {
                log.file = file;
                log.written = 0;
            }
            Err(e) => {
                eprintln!("llm-router: content log off (cannot reopen {path}: {e})");
                return true;
            }
        }
    }
    let payload = line.as_bytes();
    if log
        .file
        .write_all(payload)
        .and_then(|_| log.file.write_all(b"\n"))
        .is_err()
    {
        eprintln!("llm-router: content log disabled after write error ({path})");
        return true;
    }
    log.written += payload.len() as u64 + 1;
    false
}

fn rotated_path(path: &std::path::Path) -> std::path::PathBuf {
    let mut s = path.as_os_str().to_os_string();
    s.push(".1");
    std::path::PathBuf::from(s)
}