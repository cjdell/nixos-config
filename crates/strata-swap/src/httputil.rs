// Minimal hand-rolled HTTP/1.1 client for the loopback probes (urllib's
// role), plus the small numeric helpers that keep JSON/Prometheus output
// byte-compatible with Python's json.dumps / f-string formatting.
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::body::BodyStream;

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

/// Read one full response (head + body): parse the head with httparse, then
/// use the same incremental decoder as the proxy. In particular, bytes read
/// together with the head are retained, and chunked encoding wins over a
/// Content-Length header just as it does in http.client.
pub fn read_response<R: Read>(stream: &mut R) -> Option<(u16, Vec<u8>)> {
    let mut buf = vec![0u8; 64 * 1024];
    let mut filled = 0usize;
    // Head phase: accumulate until \r\n\r\n.
    let head_end = loop {
        if filled >= buf.len() {
            return None;
        }
        let n = stream.read(&mut buf[filled..]).ok()?;
        if n == 0 {
            return None; // EOF before a complete head
        }
        filled += n;
        if let Some(pos) = buf[..filled].windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let mut headers = [httparse::EMPTY_HEADER; 32];
    let mut resp = httparse::Response::new(&mut headers);
    match resp.parse(&buf[..head_end]) {
        Ok(httparse::Status::Complete(_)) => {}
        _ => return None,
    }
    let status = resp.code?;
    let initial = buf[head_end..filled].to_vec();
    let body_headers: Vec<httparse::Header> = headers
        .iter()
        .map(|h| httparse::Header {
            name: h.name,
            value: h.value,
        })
        .collect();
    let mut body_stream = BodyStream::from_headers(&body_headers, status, "GET");
    let mut input = std::io::Cursor::new(initial).chain(stream);
    let mut body = Vec::new();
    loop {
        match body_stream.next(&mut input) {
            Ok(Some(chunk)) => body.extend_from_slice(&chunk),
            Ok(None) => break,
            Err(_) => return None,
        }
    }
    Some((status, body))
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

/// http.client._read_headers + email header_source_parse: one header per
/// universal line, name before the first ':', value lstripped of ' \t' (the
/// line's CR/LF are already off; trailing whitespace is PRESERVED like Python).
/// The length/count/terminator order retains CPython's 100-header off-by-one.
/// Obsolete line folding and colon-less lines are skipped (engines never emit
/// either).
pub fn read_headers<R: std::io::BufRead>(r: &mut R) -> Result<Headers, HeaderError> {
    let mut out: Headers = Vec::new();
    let mut count = 0;
    loop {
        let mut line = read_universal_line(r).map_err(|e| HeaderError::Io(py_io_error(&e)))?;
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
        // Strip the terminator for parsing only.
        if line.last() == Some(&b'\n') {
            line.pop();
        }
        if line.last() == Some(&b'\r') {
            line.pop();
        }
        let Some(colon) = line.iter().position(|&b| b == b':') else {
            continue;
        };
        let name = line[..colon].to_vec();
        let mut value = &line[colon + 1..];
        while !value.is_empty() && matches!(value[0], b' ' | b'\t') {
            value = &value[1..];
        }
        out.push((name, value.to_vec()));
    }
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

/// Python's int(x) on a JSON number: truncate toward zero.
pub fn json_int(v: &Value) -> i64 {
    match v {
        Value::Number(n) => n
            .as_i64()
            .unwrap_or_else(|| n.as_f64().map(|f| f.trunc() as i64).unwrap_or(0)),
        _ => 0,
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
}
