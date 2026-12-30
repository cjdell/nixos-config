// Minimal hand-rolled HTTP/1.1 client for the loopback probes (urllib's
// role), plus the small numeric helpers that keep JSON/Prometheus output
// byte-compatible with Python's json.dumps / f-string formatting.
use std::io::{BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::body::BodyStream;
use crate::pyint::parse_python_int;
use crate::pyjson::{self, Json};

/// Process-start monotonic reference — every "monotonic seconds" in the port
/// is measured against this (Python: time.monotonic()).
fn t0() -> Instant {
    static T0: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    *T0.get_or_init(Instant::now)
}

/// Monotonic seconds since process start.
pub fn mono() -> f64 {
    t0().elapsed().as_secs_f64()
}

/// Bounded sleep (Python's time.sleep).
pub fn sleep_secs(secs: f64) {
    std::thread::sleep(Duration::from_secs_f64(secs.max(0.0)));
}

/// GET `path` on 127.0.0.1:port, return the parsed JSON body, or None if the
/// serve layer is not answering (any error — connect refused, timeout, bad
/// JSON). This is exactly urllib.request.urlopen(...)+json.loads wrapped in
/// `except Exception: return None`.
pub fn get_json(port: u16, path: &str, timeout: Duration) -> Option<Value> {
    let (status, body) = raw_get(port, path, timeout)?;
    if !(200..300).contains(&status) {
        return None;
    }
    serde_json::from_slice(&body).ok()
}

/// Probe JSON uses CPython's decoder, including NaN/Infinity, arbitrary-size
/// integers, strict UTF-8, and lone-surrogate strings. `/v1/models` aggregation
/// keeps its typed serde path below; engine probes use this representation.
pub fn get_python_json(port: u16, path: &str, timeout: Duration) -> Option<Json> {
    let (status, body) = raw_get(port, path, timeout)?;
    if !(200..300).contains(&status) {
        return None;
    }
    let text = std::str::from_utf8(&body).ok()?;
    pyjson::parse_python(text)
}

/// Raw GET: (status, body bytes) or None on any failure.
pub fn raw_get(port: u16, path: &str, timeout: Duration) -> Option<(u16, Vec<u8>)> {
    let mut stream = connect(port, timeout)?;
    // urllib + http.client's automatic request headers, in their wire order.
    let req = format!("GET {path} HTTP/1.1\r\nAccept-Encoding: identity\r\nHost: 127.0.0.1:{port}\r\nUser-Agent: Python-urllib/3.14\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    read_response(&mut stream)
}

/// Connect to 127.0.0.1:port with connect+read+write timeouts.
pub fn connect(port: u16, timeout: Duration) -> Option<TcpStream> {
    let stream =
        TcpStream::connect_timeout(&SocketAddr::from(([127, 0, 0, 1], port)), timeout).ok()?;
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    Some(stream)
}

/// CPython http.client `_read_status()` + HTTPResponse.begin()'s
/// `self.reason = reason.strip()`. `line` is the raw status line as read
/// (trailing CRLF included). Err = Python's str(exception).
pub fn parse_status_line(line: &[u8]) -> Result<(u16, String), String> {
    if line.is_empty() {
        return Err("Remote end closed connection without response".to_string());
    }
    // http.client decodes the status line as iso-8859-1, not UTF-8.
    let text: String = line.iter().map(|&b| b as char).collect();
    let bad = || text.clone(); // BadStatusLine(line)
    let is_ws = |c: char| matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0b' | '\x0c');
    // str.split(None, 2): two whitespace-delimited tokens, then the rest.
    let mut chars = text.char_indices().peekable();
    let next_token = |chars: &mut std::iter::Peekable<std::str::CharIndices>| -> String {
        while chars.peek().is_some_and(|(_, c)| is_ws(*c)) {
            chars.next();
        }
        let start = chars.peek().map(|(i, _)| *i).unwrap_or(text.len());
        let mut end = text.len();
        for (i, c) in chars.by_ref() {
            if is_ws(c) {
                end = i;
                break;
            }
        }
        text[start..end].to_string()
    };
    let version = next_token(&mut chars);
    let status_s = next_token(&mut chars);
    // The remainder after the second token (Python's third split part).
    while chars.peek().is_some_and(|(_, c)| is_ws(*c)) {
        chars.next();
    }
    let rest_start = chars.peek().map(|(i, _)| *i).unwrap_or(text.len());
    let rest = &text[rest_start..];
    // Two-part line ("HTTP/1.1 200\r\n") -> the ValueError fallback sets
    // reason = ""; a third part is reason.strip().
    let reason = if rest.trim().is_empty() {
        String::new()
    } else {
        rest.trim().to_string()
    };
    if !version.starts_with("HTTP/") {
        return Err(bad());
    }
    if version != "HTTP/1.0" && version != "HTTP/0.9" && !version.starts_with("HTTP/1.") {
        return Err(version); // UnknownProtocol(version)
    }
    let status: i64 = match parse_python_int(&status_s, 10).and_then(|n| n.to_i64_checked()) {
        Some(s) if (100..=999).contains(&s) => s,
        _ => return Err(bad()),
    };
    Ok((status as u16, reason))
}

pub struct ResponseHead {
    pub status: u16,
    pub reason: String,
    pub headers: Headers,
}

/// Read a response head exactly as http.client does, including its 100
/// interim-response bound. The returned raw header values retain trailing
/// whitespace and obsolete folding; BodyStream therefore sees the same framing
/// decision as CPython.
pub fn read_response_head<R: std::io::BufRead>(r: &mut R) -> Result<ResponseHead, String> {
    let mut interim = 0usize;
    loop {
        let mut line = Vec::new();
        let n = r
            .read_until(b'\n', &mut line)
            .map_err(|e| py_io_error(&e))?;
        if n == 0 || line.is_empty() {
            return Err("Remote end closed connection without response".to_string());
        }
        if line.len() > 65_536 {
            return Err("status line".to_string());
        }
        let (status, reason) = parse_status_line(&line)?;
        let headers = read_headers(r).map_err(|e| e.py_str())?;
        if status == 100 {
            interim += 1;
            if interim >= 100 {
                return Err("got more than 100 interim responses".to_string());
            }
            continue;
        }
        return Ok(ResponseHead {
            status,
            reason,
            headers,
        });
    }
}

/// Read one full response (head + body) for engine probes. A short
/// Content-Length body is an error, like HTTPResponse.read()'s IncompleteRead;
/// the proxy's read1() path intentionally remains different.
pub fn read_response<R: Read>(stream: &mut R) -> Option<(u16, Vec<u8>)> {
    let mut reader = BufReader::new(stream);
    let head = read_response_head(&mut reader).ok()?;
    let mut body_headers = Vec::new();
    for (k, v) in &head.headers {
        if let Ok(name) = std::str::from_utf8(k) {
            body_headers.push(httparse::Header { name, value: v });
        }
    }
    let mut body_stream = BodyStream::from_headers(&body_headers, head.status, "GET");
    let mut body = Vec::new();
    loop {
        match body_stream.next(&mut reader) {
            Ok(Some(chunk)) => body.extend_from_slice(&chunk),
            Ok(None) => break,
            Err(_) => return None,
        }
    }
    if !body_stream.complete() {
        return None;
    }
    Some((head.status, body))
}

// ---- Header block parsing (http.client._read_headers) -------------------

/// Python's str(OSError): "[Errno N] message", or "timed out" for a timeout.
pub fn py_io_error(e: &std::io::Error) -> String {
    use std::io::ErrorKind;
    if matches!(e.kind(), ErrorKind::TimedOut | ErrorKind::WouldBlock) {
        return "timed out".to_string();
    }
    if let Some(errno) = e.raw_os_error() {
        let msg = unsafe {
            let p = libc::strerror(errno);
            if p.is_null() {
                return e.to_string();
            }
            std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned()
        };
        return format!("[Errno {}] {}", errno, msg);
    }
    e.to_string()
}

/// A parsed header block: verbatim names and values, in arrival order.
pub type Headers = Vec<(Vec<u8>, Vec<u8>)>;

/// _read_headers failures, with Python's str(exception) text.
#[derive(Debug)]
pub enum HeaderError {
    /// LineTooLong("header line")
    LineTooLong,
    /// HTTPException("got more than 100 headers")
    TooManyHeaders,
    /// An OSError while reading (Python lets it propagate uncaught).
    Io(String),
}

impl HeaderError {
    pub fn py_str(&self) -> String {
        match self {
            HeaderError::LineTooLong => "header line".to_string(),
            HeaderError::TooManyHeaders => "got more than 100 headers".to_string(),
            HeaderError::Io(m) => m.clone(),
        }
    }
}

/// Read one line using the email parser's universal CR/LF boundaries. The
/// outer http.client reader waits for LF, but the email parser subsequently
/// splits a bare CR too; doing both here keeps those bytes out of header
/// values and leaves any following body bytes in the BufReader.
fn read_universal_line<R: std::io::BufRead>(r: &mut R) -> std::io::Result<Vec<u8>> {
    let mut line = Vec::new();
    loop {
        let buf = r.fill_buf()?;
        if buf.is_empty() {
            return Ok(line);
        }
        let mut n = 0;
        while n < buf.len() && buf[n] != b'\r' && buf[n] != b'\n' {
            line.push(buf[n]);
            n += 1;
        }
        if n == buf.len() {
            r.consume(n);
            continue;
        }
        if buf[n] == b'\n' {
            line.push(b'\n');
            r.consume(n + 1);
            return Ok(line);
        }
        // A bare CR is a boundary too. If the next byte is LF, consume it as
        // part of this same CRLF line; otherwise leave it for the next line.
        line.push(b'\r');
        r.consume(n + 1);
        let next = r.fill_buf()?;
        if next.first() == Some(&b'\n') {
            line.push(b'\n');
            r.consume(1);
        }
        return Ok(line);
    }
}

/// The email package's headerRE accepts an empty name (later reported as a
/// defect), or a non-empty name made only of its permitted ASCII ranges.
fn valid_header_name(name: &[u8]) -> bool {
    !name.is_empty() && name.iter().all(|b| matches!(*b, 0x21..=0x39 | 0x3b..=0x7e))
}

fn finish_header(pending: &mut Option<(Vec<u8>, Vec<u8>)>, out: &mut Headers) {
    let Some((name, mut value)) = pending.take() else {
        return;
    };
    // email.policy.header_source_parse: lstrip(' \t\r\n'), then
    // rstrip('\r\n'). Embedded CRLF in folded values is preserved.
    let first = value
        .iter()
        .position(|b| !matches!(*b, b' ' | b'\t' | b'\r' | b'\n'))
        .unwrap_or(value.len());
    value.drain(..first);
    while matches!(value.last(), Some(b'\r' | b'\n')) {
        value.pop();
    }
    out.push((name, value));
}

/// http.client._read_headers + email header_source_parse. Raw lines are kept
/// until a header is complete so folded values retain their CRLF; a non-header
/// line stops further collection, but reading continues through the blank
/// separator just as _read_headers does on the socket.
pub fn read_headers<R: std::io::BufRead>(r: &mut R) -> Result<Headers, HeaderError> {
    let mut out: Headers = Vec::new();
    let mut pending: Option<(Vec<u8>, Vec<u8>)> = None;
    let mut parsing_headers = true;
    let mut count = 0;
    loop {
        let line = read_universal_line(r).map_err(|e| HeaderError::Io(py_io_error(&e)))?;
        if line.len() > 65_536 {
            return Err(HeaderError::LineTooLong);
        }
        count += 1;
        if count > 100 {
            return Err(HeaderError::TooManyHeaders);
        }
        if line.is_empty() || line == b"\r" || line == b"\r\n" || line == b"\n" {
            break;
        }
        if !parsing_headers {
            continue;
        }
        if matches!(line.first(), Some(b' ' | b'\t')) {
            if let Some((_, value)) = pending.as_mut() {
                value.extend_from_slice(&line);
            }
            // A leading continuation is a defect, not the end of the header
            // block; email continues with later valid fields.
            continue;
        }
        if line.starts_with(b"From ") {
            // Unix-from/envelope lines are not HTTP fields. This includes a
            // misplaced envelope and a final would-be body line; the socket's
            // blank separator has already been consumed either way.
            finish_header(&mut pending, &mut out);
            continue;
        }
        finish_header(&mut pending, &mut out);
        let Some(colon) = line.iter().position(|&b| b == b':') else {
            parsing_headers = false;
            continue;
        };
        let name = &line[..colon];
        if !name.is_empty() && !valid_header_name(name) {
            parsing_headers = false;
            continue;
        }
        if name.is_empty() {
            // InvalidHeaderDefect('Missing header name.'): omit this field and
            // continue with later valid fields, as email does.
            continue;
        }
        pending = Some((name.to_vec(), line[colon + 1..].to_vec()));
    }
    finish_header(&mut pending, &mut out);
    Ok(out)
}

// ---- Python-parity numeric helpers -------------------------------------

/// Python's round(x, places), then back to f64.
pub fn py_round(x: f64, places: u32) -> f64 {
    format!("{:.*}", places as usize, x)
        .parse::<f64>()
        .unwrap_or(x)
}

/// Python's float repr for Prometheus text: integral floats print as "X.0",
/// everything else shortest round-trip.
pub fn py_float_str(f: f64) -> String {
    if f.fract() == 0.0 && f.abs() < 1e15 {
        format!("{:.1}", f)
    } else {
        format!("{}", f)
    }
}

enum JsonNumberInt {
    Int(crate::pyint::PythonInt),
    Float(f64),
}

/// The JSON value as the result of Python's int(), or None when Python would
/// raise (invalid strings, containers, NaN, and infinity).
fn json_number_int(v: &Value) -> Option<JsonNumberInt> {
    match v {
        Value::Bool(b) => Some(JsonNumberInt::Int(crate::pyint::PythonInt::from_i64(
            i64::from(*b),
        ))),
        Value::Number(n) => {
            let text = n.to_string();
            if text.contains(['.', 'e', 'E']) {
                Some(JsonNumberInt::Float(text.parse::<f64>().ok()?))
            } else {
                Some(JsonNumberInt::Int(crate::pyint::parse_python_int(
                    &text, 10,
                )?))
            }
        }
        Value::String(s) => Some(JsonNumberInt::Int(crate::pyint::parse_python_int(s, 10)?)),
        _ => None,
    }
}

fn float_to_i64_checked(f: f64) -> Option<i64> {
    if !f.is_finite() {
        return None;
    }
    let truncated = f.trunc();
    // i64::MAX as f64 rounds to 2^63, so use an explicit exclusive bound.
    if truncated >= 9_223_372_036_854_775_808.0 || truncated < -9_223_372_036_854_775_808.0 {
        return None;
    }
    Some(truncated as i64)
}

/// Checked Python-int conversion for values that are rendered or used as a
/// context window. Overflow is not silently presented as a different number.
pub fn json_int(v: &Value) -> Option<i64> {
    match json_number_int(v)? {
        JsonNumberInt::Int(n) => n.to_i64_checked(),
        JsonNumberInt::Float(f) => float_to_i64_checked(f),
    }
}

/// Conversion for drain/VRAM comparisons. Valid arbitrary-precision integers
/// saturate at the machine boundary; malformed values remain None.
pub fn json_int_saturating(v: &Value) -> Option<i64> {
    match json_number_int(v)? {
        JsonNumberInt::Int(n) => Some(n.to_i64_saturating()),
        JsonNumberInt::Float(f) if f.is_finite() => Some(f.trunc() as i64),
        JsonNumberInt::Float(_) => None,
    }
}

/// Python truthiness for the values we check (loaded flags, tools lists,
/// numbers, strings).
pub fn py_truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(), // Python: {} is falsy
    }
}

/// shutil.which(): first executable named `name` on PATH (manual scan).
pub fn which(name: &str) -> Option<std::path::PathBuf> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let cand = dir.join(name);
        if cand.is_file() {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if let Ok(md) = cand.metadata() {
                    if md.permissions().mode() & 0o111 != 0 {
                        return Some(cand);
                    }
                }
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn chunked_response_uses_buffered_body_bytes() {
        let raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 999\r\n\r\n5;foo=bar\r\nhello\r\n0\r\n\r\n";
        let mut cur = Cursor::new(raw.to_vec());
        let (status, body) = read_response(&mut cur).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, b"hello");
    }

    #[test]
    fn content_length_response_is_decoded() {
        let raw = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
        let mut cur = Cursor::new(raw.to_vec());
        let (status, body) = read_response(&mut cur).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, b"hello");
    }

    #[test]
    fn interim_response_is_skipped_with_buffered_bytes() {
        let raw = b"HTTP/1.1 100 Continue\r\nX-Ignored: yes\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
        let mut cur = Cursor::new(raw.to_vec());
        let (status, body) = read_response(&mut cur).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, b"hello");
    }

    #[test]
    fn short_content_length_body_is_rejected() {
        let raw = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhell";
        let mut cur = Cursor::new(raw.to_vec());
        assert!(read_response(&mut cur).is_none());
    }

    #[test]
    fn bare_cr_splits_headers_and_preserves_body() {
        let raw = b"X: a\rb: c\r\nY: d\r\n\r\nBODY";
        let mut cur = Cursor::new(raw.to_vec());
        let headers = read_headers(&mut cur).unwrap();
        assert_eq!(
            headers,
            vec![
                (b"X".to_vec(), b"a".to_vec()),
                (b"b".to_vec(), b"c".to_vec()),
                (b"Y".to_vec(), b"d".to_vec()),
            ]
        );
        let mut rest = Vec::new();
        std::io::Read::read_to_end(&mut cur, &mut rest).unwrap();
        assert_eq!(rest, b"BODY");
    }

    #[test]
    fn folded_envelope_and_leading_continuation_follow_email_parser() {
        let raw = b" folded\r\nFrom sender\r\nX: a\r\n b\r\nContent-Length: 5\r\n\r\nBODY";
        let mut cur = Cursor::new(raw.to_vec());
        let headers = read_headers(&mut cur).unwrap();
        assert_eq!(
            headers,
            vec![
                (b"X".to_vec(), b"a\r\n b".to_vec()),
                (b"Content-Length".to_vec(), b"5".to_vec()),
            ]
        );
        let mut rest = Vec::new();
        std::io::Read::read_to_end(&mut cur, &mut rest).unwrap();
        assert_eq!(rest, b"BODY");
    }

    #[test]
    fn trailing_header_whitespace_is_not_trimmed_for_framing() {
        let raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked \r\n\r\n{\"loaded\":true}";
        let mut cur = Cursor::new(raw.to_vec());
        let (status, body) = read_response(&mut cur).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, b"{\"loaded\":true}");
    }

    #[test]
    fn interim_response_limit_matches_http_client() {
        let mut raw = Vec::new();
        for _ in 0..99 {
            raw.extend_from_slice(b"HTTP/1.1 100 Continue\r\n\r\n");
        }
        raw.extend_from_slice(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        let mut cur = Cursor::new(raw.clone());
        assert_eq!(read_response_head(&mut cur).unwrap().status, 200);

        raw = Vec::new();
        for _ in 0..100 {
            raw.extend_from_slice(b"HTTP/1.1 100 Continue\r\n\r\n");
        }
        raw.extend_from_slice(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        let mut cur = Cursor::new(raw);
        assert!(read_response_head(&mut cur).is_err());
    }

    #[test]
    fn json_int_follows_python_and_never_turns_busy_into_zero() {
        assert_eq!(json_int(&serde_json::json!(true)), Some(1));
        assert_eq!(json_int(&serde_json::json!(false)), Some(0));
        assert_eq!(json_int(&serde_json::json!(" 2 ")), Some(2));
        assert_eq!(json_int(&serde_json::json!("-3")), Some(-3));
        assert_eq!(json_int(&serde_json::json!("1_000")), Some(1000));
        for invalid in ["1__0", "_", "1_"] {
            assert_eq!(json_int(&serde_json::json!(invalid)), None);
        }
        assert_eq!(json_int(&serde_json::json!(["x"])), None);
        let large: Value = serde_json::from_str("123456789012345678901234567890").unwrap();
        let negative: Value = serde_json::from_str("-123456789012345678901234567890").unwrap();
        assert_eq!(json_int(&large), None);
        assert_eq!(json_int_saturating(&large), Some(i64::MAX));
        assert_eq!(json_int_saturating(&negative), Some(i64::MIN));
    }
}
