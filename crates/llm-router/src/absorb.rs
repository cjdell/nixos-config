// Byte-level replacement for the five metrics regexes in llm-router.py.
// The chunks are bytes and JSON keys are ASCII, so exact byte scanners are the
// right tool — and they are immune to a chunk boundary splitting a multi-byte
// UTF-8 sequence mid-character (a regex over decoded text could not be).
//
// Each key is searched per-chunk and only counted when fully inside that
// chunk — a missed tail costs one number, never a wrong one (same as Python).
use crate::state::ProxyAccumulator;

fn is_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | 0x0c | 0x0b)
}

/// Safe `contains` for a byte pattern (windows() panics on short slices).
fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.len() >= needle.len() && hay.windows(needle.len()).any(|w| w == needle)
}

/// Find the first occurrence of `key` (the quoted JSON key, e.g.
/// b"\"completion_tokens\"") followed by `:` + whitespace + digits; return
/// that integer. None if no full match exists inside this chunk.
fn scan_int_after(chunk: &[u8], key: &[u8]) -> Option<i64> {
    let mut from = 0usize;
    while chunk[from..].len() >= key.len() {
        let rel = chunk[from..].windows(key.len()).position(|w| w == key)?;
        let kstart = from + rel;
        let after_key = kstart + key.len();
        // The pattern is "<key>":\s*(\d+) — a colon must follow the key.
        if chunk.get(after_key) == Some(&b':') {
            let mut p = after_key + 1;
            while p < chunk.len() && is_ws(chunk[p]) {
                p += 1;
            }
            let mut val: i64 = 0;
            let mut any = false;
            while p < chunk.len() && chunk[p].is_ascii_digit() {
                val = val
                    .saturating_mul(10)
                    .saturating_add((chunk[p] - b'0') as i64);
                p += 1;
                any = true;
            }
            if any {
                return Some(val);
            }
        }
        from = kstart + 1;
    }
    None
}

/// Sum the byte-lengths of every `"reasoning_content":\s*"..."` capture in
/// this chunk. The capture is the RAW bytes between the quotes (escape
/// sequences included as they appear in the source), exactly like Python's
/// len(m.group(1)) over the bytes regex.
fn scan_reasoning(chunk: &[u8]) -> i64 {
    let key = b"\"reasoning_content\"";
    let mut total: i64 = 0;
    let mut from = 0usize;
    while chunk[from..].len() >= key.len() {
        let Some(rel) = chunk[from..].windows(key.len()).position(|w| w == key) else {
            break;
        };
        let kstart = from + rel;
        let after_key = kstart + key.len();
        if chunk.get(after_key) == Some(&b':') {
            let mut p = after_key + 1;
            while p < chunk.len() && is_ws(chunk[p]) {
                p += 1;
            }
            if chunk.get(p) == Some(&b'"') {
                // Scan the string body: (?:[^"\\]|\\.)* — consume escape pairs
                // as units, stop at a bare closing quote. The regex REQUIRES
                // that closing quote inside this chunk; an unterminated tail
                // is not a match and counts nothing.
                let content_start = p + 1;
                let mut q = content_start;
                let mut closed = false;
                while q < chunk.len() {
                    let c = chunk[q];
                    if c == b'"' {
                        closed = true;
                        break;
                    } else if c == b'\\' && q + 1 < chunk.len() {
                        q += 2; // escape pair
                        continue;
                    }
                    q += 1;
                }
                if !closed {
                    from = kstart + 1;
                    continue;
                }
                total += (q - content_start) as i64;
                from = q + 1; // continue searching after this match
                continue;
            }
        }
        from = kstart + 1;
    }
    total
}

/// Count the streamed bytes and lift `usage` / `timings` out of them (Python's
/// absorb()). Call once per non-empty chunk the proxy forwards.
pub fn absorb(acc: &mut ProxyAccumulator, chunk: &[u8], t0: f64) {
    acc.bytes += chunk.len() as i64;
    if acc.first.is_none() {
        acc.first = Some(crate::httputil::mono() - t0);
    }
    if acc.capture {
        // Bounded capture for the content log: past BODY_CAP the excess is
        // counted but dropped — a 32 MiB body is already far beyond any
        // realistic completion, so only pathological streams hit this.
        let room = crate::contentlog::BODY_CAP.saturating_sub(acc.body.len());
        acc.body.extend_from_slice(&chunk[..room.min(chunk.len())]);
        if chunk.len() > room {
            acc.body_truncated = true;
        }
    }
    if let Some(v) = scan_int_after(chunk, b"\"completion_tokens\"") {
        acc.out += v;
    }
    if let Some(v) = scan_int_after(chunk, b"\"prompt_tokens\"") {
        acc.in_ += v;
    }
    // Python guards BOTH draft counters on the presence of draft_n_accepted
    // in the chunk — a stray "draft_n" without it is not counted. Reproduce
    // the guard exactly (the engines always emit the pair together, but the
    // metrics are compared by hand during deploys).
    if contains(chunk, b"\"draft_n_accepted\"") {
        if let Some(v) = scan_int_after(chunk, b"\"draft_n_accepted\"") {
            acc.accepted += v;
        }
        if let Some(v) = scan_int_after(chunk, b"\"draft_n\"") {
            acc.draft += v;
        }
    }
    acc.reasoning += scan_reasoning(chunk);
    if contains(chunk, b"\"tool_calls\"") {
        acc.tool_calls = true;
    }
}
