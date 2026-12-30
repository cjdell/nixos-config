// The streaming reverse proxy — llm-router.py's `_proxy()`.
//
// The upstream leg runs in a worker thread; the CONNECTION thread watches the
// client socket (Python's `while t.is_alive(): ... t.join(CLIENT_POLL)`), and
// on downstream EOF it shutdown()s the upstream socket so the engine sees the
// disconnect and stops the request. The worker owns a try_clone() of the
// client stream for writing; the connection thread keeps the original for
// polling and subsequent keep-alive reads.
use std::io::{BufReader, BufWriter, Write};
use std::net::{SocketAddr, TcpStream};
use std::os::unix::io::AsRawFd;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use crate::absorb::absorb;
use crate::body::BodyStream;
use crate::contentlog;
use crate::engine::log;
use crate::httputil::{py_io_error, read_response_head};
use crate::pyjson::{dumps, dumps_compact, Json};
use crate::resp::Resp;
use crate::state::{accumulate, count_proxy, now_secs, ProxyAccumulator, STATE};

pub const CLIENT_POLL: f64 = 0.5; // seconds between downstream EOF checks

/// Endpoints whose response body is generated content worth capturing for
/// the content log (contentlog.rs). /v1/embeddings is deliberately absent:
/// vectors, not text. The list mirrors main.rs's MODEL_BODY_PATHS minus
/// embeddings; kept here because capture is a proxy-side concern.
const GENERATION_PATHS: [&str; 4] = [
    "/v1/chat/completions",
    "/v1/completions",
    "/v1/messages",
    "/v1/responses",
];
pub const PROXY_TIMEOUT: u64 = 3700; // http.client timeout=3700

/// Never forwarded: connection framing is ours, not the client's
/// (llm-router.py's HOP_BY_HOP set).
const HOP_BY_HOP: [&str; 10] = [
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
];

/// A request to stream through to an engine (the _proxy() arguments).
pub struct Outgoing {
    pub method: String,
    /// self.path — the raw request target, query string included.
    pub path: String,
    /// None for GET (http.client sends no Content-Length); Some for POST,
    /// even when empty (Content-Length: 0).
    pub body: Option<Vec<u8>>,
    /// Client headers with verbatim names and values, in arrival order.
    pub headers: Vec<(Vec<u8>, Vec<u8>)>,
    pub upstream_port: u16,
    /// Table lane id (stats) and virtual alias id (alias stats), if any.
    pub model_id: Option<String>,
    pub alias_id: Option<String>,
}

/// HOP_BY_HOP membership on the lowercased header name (bytes — header names
/// on the wire are verbatim, Python compares k.lower()).
fn is_hop_by_hop(name: &[u8]) -> bool {
    HOP_BY_HOP
        .iter()
        .any(|h| name.eq_ignore_ascii_case(h.as_bytes()))
}

/// True when the downstream peer has closed its end: poll() readable + a
/// MSG_PEEK recv of 0 bytes. Early pipelined data is NOT "gone" (Python
/// ignores it); any error is treated as gone.
fn client_gone(stream: &TcpStream) -> bool {
    let fd = stream.as_raw_fd();
    let mut pfd = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    // select.select(..., 0): not readable -> False; error -> True.
    let r = unsafe { libc::poll(&mut pfd, 1, 0) };
    if r < 0 {
        return true;
    }
    if r == 0 {
        return false;
    }
    let mut b = [0u8; 1];
    let n = unsafe { libc::recv(fd, b.as_mut_ptr() as *mut libc::c_void, 1, libc::MSG_PEEK) };
    // n == 0 is EOF and n < 0 is an OSError: both mean "gone" (Python's
    // `recv(...) == b""` plus the except -> True branch). Data waiting is
    // a pipelining client, which is NOT gone.
    n <= 0
}

/// Is this an error Python's `except (BrokenPipeError, ConnectionResetError)`
/// would swallow silently?
fn is_client_gone_error(e: &std::io::Error) -> bool {
    use std::io::ErrorKind;
    matches!(e.kind(), ErrorKind::BrokenPipe | ErrorKind::ConnectionReset)
}

struct WorkerArgs {
    port: u16,
    method: String,
    path: String,
    body: Option<Vec<u8>>,
    /// _headers(): HOP_BY_HOP-filtered, dict-deduped, verbatim names/values.
    headers: Vec<(Vec<u8>, Vec<u8>)>,
    cancelled: Arc<AtomicBool>,
    /// The worker's upstream socket clone, for the watcher's shutdown().
    upstream_slot: Arc<Mutex<Option<Arc<TcpStream>>>>,
}

fn valid_upstream_header_name(name: &[u8]) -> bool {
    !name.is_empty()
        && name.iter().all(|b| *b <= 0x7f)
        && name[0] != b':'
        && !name[0].is_ascii_whitespace()
        && name.iter().all(|b| !matches!(*b, b':' | b'\r' | b'\n'))
}

fn illegal_upstream_header_value(value: &[u8]) -> bool {
    value.iter().enumerate().any(|(i, b)| {
        (*b == b'\n' && !matches!(value.get(i + 1), Some(b' ' | b'\t')))
            || (*b == b'\r' && !matches!(value.get(i + 1), Some(b' ' | b'\t' | b'\n')))
    })
}

/// http.client's absolute-URI Host rule: a URL beginning with `http` and
/// carrying a netloc uses that netloc instead of the loopback connection host.
fn absolute_uri_netloc(path: &str) -> Option<&str> {
    if !path.starts_with("http") {
        return None;
    }
    let scheme_end = path.find("://")?;
    if path[..scheme_end].contains('/') {
        return None;
    }
    let rest = &path[scheme_end + 3..];
    let end = rest
        .find(|c| ['/', '?', '#'].contains(&c))
        .unwrap_or(rest.len());
    let netloc = &rest[..end];
    (!netloc.is_empty()).then_some(netloc)
}

/// http.client's `_strip_ipv6_iface`: an interface scope in a bracketed
/// absolute-URI netloc is removed, including everything after the percent.
fn strip_ipv6_iface(netloc: &str) -> String {
    if let Some(percent) = netloc.find('%') {
        let prefix = &netloc[..percent];
        if prefix.starts_with('[') {
            return format!("{prefix}]");
        }
    }
    netloc.to_string()
}

/// Build http.client's upstream request head and body. Host and Content-Length
/// are filtered from the client headers, so they are generated here; an
/// explicit Accept-Encoding suppresses the automatic `identity` value.
fn upstream_request(
    method: &str,
    path: &str,
    port: u16,
    body: Option<&[u8]>,
    headers: &[(Vec<u8>, Vec<u8>)],
) -> Result<Vec<u8>, String> {
    // _validate_method/_validate_path followed by _encode_request's ASCII
    // requirement. DEL is accepted in a method but rejected in a URL path.
    if method
        .chars()
        .any(|c| (c as u32) <= 0x1f || (c as u32) > 0x7f)
    {
        return Err("invalid upstream method".to_string());
    }
    if path
        .chars()
        .any(|c| ((c as u32) <= 0x20) || (c as u32) == 0x7f || (c as u32) > 0x7f)
    {
        return Err("invalid upstream URL".to_string());
    }
    for (name, value) in headers {
        if !valid_upstream_header_name(name) || illegal_upstream_header_value(value) {
            return Err("invalid upstream header".to_string());
        }
    }

    let has_accept_encoding = headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case(b"accept-encoding"));
    let mut req = Vec::new();
    req.extend_from_slice(format!("{method} {path} HTTP/1.1\r\n").as_bytes());
    if let Some(netloc) = absolute_uri_netloc(path) {
        req.extend_from_slice(b"Host: ");
        req.extend_from_slice(strip_ipv6_iface(netloc).as_bytes());
        req.extend_from_slice(b"\r\n");
    } else if port == 80 {
        req.extend_from_slice(b"Host: 127.0.0.1\r\n");
    } else {
        req.extend_from_slice(format!("Host: 127.0.0.1:{port}\r\n").as_bytes());
    }
    if !has_accept_encoding {
        req.extend_from_slice(b"Accept-Encoding: identity\r\n");
    }
    if let Some(b) = body {
        req.extend_from_slice(format!("Content-Length: {}\r\n", b.len()).as_bytes());
    }
    for (k, v) in headers {
        req.extend_from_slice(k);
        req.extend_from_slice(b": ");
        req.extend_from_slice(v);
        req.extend_from_slice(b"\r\n");
    }
    req.extend_from_slice(b"\r\n");
    if let Some(b) = body {
        req.extend_from_slice(b);
    }
    Ok(req)
}

/// The upstream leg (Python's `upstream()` closure). Err = Python's str(e);
/// BrokenPipe/ConnectionReset anywhere is swallowed as Ok(()) like the
/// `except (BrokenPipeError, ConnectionResetError): pass` clause.
fn run_upstream(
    args: &WorkerArgs,
    wresp: &mut Resp,
    acc: &mut ProxyAccumulator,
    status: &mut Option<i64>,
    t0: f64,
) -> Result<(), String> {
    let port = args.port;
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = match TcpStream::connect_timeout(&addr, Duration::from_secs(PROXY_TIMEOUT)) {
        Ok(s) => s,
        Err(e) => {
            if is_client_gone_error(&e) {
                return Ok(());
            }
            return Err(py_io_error(&e));
        }
    };
    let timeout = Some(Duration::from_secs(PROXY_TIMEOUT));
    let _ = stream.set_read_timeout(timeout);
    let _ = stream.set_write_timeout(timeout);

    // state["conn"] = conn — publish the socket so the watcher can shutdown()
    // it the moment the downstream client disappears.
    let clone = match stream.try_clone() {
        Ok(c) => c,
        Err(e) => return Err(py_io_error(&e)),
    };
    {
        let mut slot = args.upstream_slot.lock().unwrap_or_else(|e| e.into_inner());
        *slot = Some(Arc::new(clone));
    }
    if args.cancelled.load(Ordering::SeqCst) {
        return Ok(()); // Python: if cancelled.is_set(): return
    }

    // conn.request(method, self.path, body=body, headers=self._headers()).
    let req = upstream_request(
        &args.method,
        &args.path,
        port,
        args.body.as_deref(),
        &args.headers,
    )?;
    if let Err(e) = stream.write_all(&req) {
        return if is_client_gone_error(&e) {
            Ok(())
        } else {
            Err(py_io_error(&e))
        };
    }

    // resp = conn.getresponse(): the shared head reader skips interim 100
    // responses with CPython's bound and preserves raw header values.
    let mut reader = BufReader::with_capacity(64 * 1024, stream);
    let head = read_response_head(&mut reader)?;
    *status = Some(head.status as i64); // acc["status"] = resp.status
    if args.cancelled.load(Ordering::SeqCst) {
        return Ok(());
    }

    // self.send_response(resp.status, resp.reason) + the engine's headers
    // minus HOP_BY_HOP, names and values verbatim (duplicates included).
    wresp.send_response_msg(head.status, &head.reason);
    for (k, v) in &head.headers {
        if is_hop_by_hop(k) {
            continue;
        }
        wresp.header_bytes(k, v);
    }
    wresp.end_headers();

    // while not cancelled.is_set(): chunk = resp.read1(64 * 1024) ...
    let mut body = {
        let mut hh: Vec<httparse::Header> = Vec::new();
        for (k, v) in &head.headers {
            if let Ok(name) = std::str::from_utf8(k) {
                hh.push(httparse::Header { name, value: v });
            }
        }
        BodyStream::from_headers(&hh, head.status, &args.method)
    };
    loop {
        if args.cancelled.load(Ordering::SeqCst) {
            break;
        }
        let chunk = match body.next(&mut reader) {
            Ok(Some(c)) => c,
            Ok(None) => break,
            Err(e) => {
                return if is_client_gone_error(&e) {
                    Ok(())
                } else {
                    Err(py_io_error(&e))
                };
            }
        };
        absorb(acc, &chunk, t0);
        if let Err(e) = wresp.w.write_all(&chunk) {
            return if is_client_gone_error(&e) {
                Ok(())
            } else {
                Err(py_io_error(&e))
            };
        }
        let _ = wresp.w.flush();
    }
    Ok(())
}

/// The worker thread body: run the upstream leg, then Python's except/finally
/// semantics — log + try the 502 (no headers_sent suppression: a second
/// status line IS written if headers went out already), then count_proxy(-1),
/// accumulate the lane/alias stats, signal the watcher.
fn upstream_worker(
    args: WorkerArgs,
    client_w: TcpStream,
    model_id: Option<String>,
    alias_id: Option<String>,
    done: mpsc::Sender<()>,
) {
    let t0 = crate::httputil::mono();
    let mut acc = ProxyAccumulator {
        tools_declared: args
            .body
            .as_ref()
            .is_some_and(|b| b.windows(7).any(|w| w == b"\"tools\"")),
        // Capture only when the content log is on AND the endpoint generates
        // content — otherwise the body buffer stays empty and no record is
        // written at request end.
        capture: GENERATION_PATHS.contains(&args.path.as_str())
            && crate::params::PARAMS
                .get()
                .is_some_and(|p| p.content_log.is_some()),
        ..Default::default()
    };
    let mut status: Option<i64> = None;
    let mut wresp = Resp::new(BufWriter::new(client_w));
    let result = run_upstream(&args, &mut wresp, &mut acc, &mut status, t0);
    if let Err(msg) = result {
        if !args.cancelled.load(Ordering::SeqCst) {
            log(&format!(
                "proxy {} {} -> :{} failed: {}",
                args.method, args.path, args.port, msg
            ));
            // self._json(502, {...}) inside try/except: write errors ignored.
            let obj = Json::Obj(vec![(
                "error".into(),
                Json::Obj(vec![
                    ("type".into(), Json::from("bad_gateway")),
                    ("message".into(), Json::from(format!("llm-router: {}", msg))),
                ]),
            )]);
            let body = dumps(&obj);
            wresp.send_response(502);
            wresp.send_body("application/json", body.as_bytes());
        }
    }
    // finally:
    count_proxy(args.port, -1);
    let secs = crate::httputil::mono() - t0;
    {
        let mut g = STATE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(mid) = &model_id {
            accumulate(&mut g.stats, mid, &acc, status, secs);
        }
        if let Some(aid) = &alias_id {
            accumulate(&mut g.alias_stats, aid, &acc, status, secs);
        }
    }
    // One JSONL record per captured generation (contentlog.rs): the metrics
    // above say a completion ran away; this says what it said. Written even
    // on upstream failure (status null, empty body) so connect problems are
    // visible in the same stream.
    if acc.capture {
        let body = String::from_utf8_lossy(&acc.body);
        let obj = Json::Obj(vec![
            ("ts".into(), Json::Float(now_secs())),
            (
                "model".into(),
                model_id.as_deref().map(Json::from).unwrap_or(Json::Null),
            ),
            (
                "alias".into(),
                alias_id.as_deref().map(Json::from).unwrap_or(Json::Null),
            ),
            ("path".into(), Json::from(args.path.clone())),
            ("method".into(), Json::from(args.method.clone())),
            ("status".into(), status.map(Json::from).unwrap_or(Json::Null)),
            ("seconds".into(), Json::Float(secs)),
            ("tokens_in".into(), Json::from(acc.in_)),
            ("tokens_out".into(), Json::from(acc.out)),
            ("reasoning_chars".into(), Json::from(acc.reasoning)),
            ("tool_calls".into(), Json::from(acc.tool_calls)),
            ("response_bytes".into(), Json::from(acc.bytes)),
            ("body_truncated".into(), Json::from(acc.body_truncated)),
            ("body".into(), Json::from(&*body)),
        ]);
        contentlog::write_line(&dumps_compact(&obj));
    }
    let _ = done.send(());
}

/// _proxy(): stream `out` through to the engine, watching for downstream
/// EOF on this (the connection) thread.
pub fn proxy(client: &TcpStream, resp: &mut Resp, out: Outgoing) {
    resp.close_connection = true; // the proxied response is not keep-alive
    let port = out.upstream_port;
    count_proxy(port, 1); // the only in-flight signal a `vk` engine has

    // _headers(): the dict comprehension over self.headers.items() —
    // HOP_BY_HOP filter on the lowercased name; exact-name duplicates collapse
    // to the last value at the first position (Python dict semantics).
    let mut headers: Vec<(Vec<u8>, Vec<u8>)> = Vec::new();
    for (k, v) in out.headers {
        if is_hop_by_hop(&k) {
            continue;
        }
        if let Some(slot) = headers.iter_mut().find(|(ek, _)| ek == &k) {
            slot.1 = v;
        } else {
            headers.push((k, v));
        }
    }

    let client_w = match client.try_clone() {
        Ok(s) => s,
        Err(_) => {
            count_proxy(port, -1);
            return;
        }
    };
    let (done_tx, done_rx) = mpsc::channel::<()>();
    let cancelled = Arc::new(AtomicBool::new(false));
    let upstream_slot: Arc<Mutex<Option<Arc<TcpStream>>>> = Arc::new(Mutex::new(None));
    let args = WorkerArgs {
        port,
        method: out.method.clone(),
        path: out.path.clone(),
        body: out.body.clone(),
        headers,
        cancelled: cancelled.clone(),
        upstream_slot: upstream_slot.clone(),
    };
    let model_id = out.model_id.clone();
    let alias_id = out.alias_id.clone();
    std::thread::spawn(move || upstream_worker(args, client_w, model_id, alias_id, done_tx));

    // while t.is_alive(): if self._client_gone(): cancel + return;
    // t.join(CLIENT_POLL)
    loop {
        match done_rx.try_recv() {
            Ok(()) | Err(mpsc::TryRecvError::Disconnected) => return, // thread dead
            Err(mpsc::TryRecvError::Empty) => {}
        }
        if client_gone(client) {
            cancelled.store(true, Ordering::SeqCst);
            let usock = {
                let mut slot = upstream_slot.lock().unwrap_or_else(|e| e.into_inner());
                slot.take()
            };
            if let Some(s) = usock {
                // shutdown(), not close(): the worker's blocked read must be
                // unblocked and the engine must see the FIN immediately.
                unsafe {
                    libc::shutdown(s.as_raw_fd(), libc::SHUT_RDWR);
                }
            }
            log(&format!(
                "CANCEL {} {} -> :{} (client gone)",
                out.method, out.path, port
            ));
            return;
        }
        match done_rx.recv_timeout(Duration::from_secs_f64(CLIENT_POLL)) {
            Ok(()) | Err(mpsc::RecvTimeoutError::Disconnected) => return,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::httputil::parse_status_line;

    #[test]
    fn status_line_parsing() {
        assert_eq!(
            parse_status_line(b"HTTP/1.1 200 OK\r\n").unwrap(),
            (200, "OK".to_string())
        );
        // Two-part line: the ValueError fallback gives reason = "".
        assert_eq!(
            parse_status_line(b"HTTP/1.1 204\r\n").unwrap(),
            (204, String::new())
        );
        // Reason may contain spaces; strip() trims the CRLF.
        assert_eq!(
            parse_status_line(b"HTTP/1.1 502 Bad Gateway\r\n").unwrap(),
            (502, "Bad Gateway".to_string())
        );
        assert_eq!(
            parse_status_line(b"HTTP/1.1 2_00 OK\r\n").unwrap(),
            (200, "OK".to_string())
        );
        assert!(parse_status_line(b"garbage\r\n").is_err());
        assert!(parse_status_line(b"HTTP/1.1 abc OK\r\n").is_err());
        assert!(parse_status_line(b"HTTP/1.1 99 OK\r\n").is_err());
        assert!(parse_status_line(b"HTTP/2.0 200 OK\r\n").is_err()); // UnknownProtocol
        assert_eq!(
            parse_status_line(b"").unwrap_err(),
            "Remote end closed connection without response"
        );
    }

    #[test]
    fn hop_by_hop_filter() {
        // dict semantics: exact-name duplicates collapse, case variants stay.
        let input = vec![
            (b"X-A".to_vec(), b"1".to_vec()),
            (b"Host".to_vec(), b"x".to_vec()),
            (b"X-B".to_vec(), b"2".to_vec()),
            (b"X-A".to_vec(), b"3".to_vec()),
            (b"x-a".to_vec(), b"4".to_vec()),
        ];
        let mut headers: Vec<(Vec<u8>, Vec<u8>)> = Vec::new();
        for (k, v) in input {
            if is_hop_by_hop(&k) {
                continue;
            }
            if let Some(slot) = headers.iter_mut().find(|(ek, _)| ek == &k) {
                slot.1 = v;
            } else {
                headers.push((k, v));
            }
        }
        assert_eq!(headers.len(), 3);
        assert_eq!(headers[0], (b"X-A".to_vec(), b"3".to_vec()));
        assert_eq!(headers[1], (b"X-B".to_vec(), b"2".to_vec()));
        assert_eq!(headers[2], (b"x-a".to_vec(), b"4".to_vec()));
    }

    #[test]
    fn explicit_accept_encoding_suppresses_identity() {
        let headers = vec![(b"Accept-Encoding".to_vec(), b"gzip".to_vec())];
        let req =
            upstream_request("POST", "/v1/chat/completions", 8091, Some(b"{}"), &headers).unwrap();
        let text = String::from_utf8(req).unwrap();
        assert!(!text.contains("Accept-Encoding: identity"));
        assert_eq!(text.matches("Accept-Encoding:").count(), 1);
        assert!(text.contains("Accept-Encoding: gzip\r\n"));

        let get = upstream_request("GET", "/v1/status", 8091, None, &[]).unwrap();
        let get = String::from_utf8(get).unwrap();
        assert!(get.contains("Accept-Encoding: identity\r\n"));
        assert!(!get.contains("Content-Length:"));
    }

    #[test]
    fn upstream_validation_and_absolute_uri_host() {
        let req =
            upstream_request("GET", "http://[::1%25eth0]:8091/v1/status", 8091, None, &[]).unwrap();
        let text = String::from_utf8(req).unwrap();
        assert!(text.starts_with("GET http://[::1%25eth0]:8091/v1/status HTTP/1.1\r\n"));
        assert!(text.contains("Host: [::1]\r\n"));

        for path in ["/bad path", "/bad\x7f", "/bad\u{e9}"] {
            assert!(
                upstream_request("GET", path, 8091, None, &[]).is_err(),
                "{path:?}"
            );
        }
        assert!(upstream_request("BAD\u{1}", "/", 8091, None, &[]).is_err());
        let bad_name = vec![(b"Bad:Name".to_vec(), b"x".to_vec())];
        assert!(upstream_request("GET", "/", 8091, None, &bad_name).is_err());
        let bad_value = vec![(b"X-Test".to_vec(), b"ok\r\nInjected: yes".to_vec())];
        assert!(upstream_request("GET", "/", 8091, None, &bad_value).is_err());
    }
}
