// llm-router — the Rust port of hosts/zen3-nixos/ai/llm-router.py (kept in
// the repo as the legacy reference). The systemd unit contract is unchanged:
// root, loopback-only 127.0.0.1:8080, the same env vars, the same swap logic
// and the same Prometheus metric names.
//
// Wire behaviour reproduces CPython's http.server/http.client:
// - thread-per-connection keep-alive loop (handle()/handle_one_request())
// - parse_request()'s version/0.9/`//`-reduction/Connection/Expect rules
// - send_response/send_error's Server+Date, HTML error pages, and the
//   HTTP/0.9 suppression of every header
// - json.dumps defaults (pyjson) for every JSON the shim emits itself
mod absorb;
mod body;
mod config;
mod contentlog;
mod engine;
mod httputil;
mod metrics;
mod params;
mod proxy;
mod pyint;
mod pyjson;
mod resp;
mod state;

use std::collections::{HashMap, HashSet};
use std::fmt::Write as _;
use std::io::{BufRead, BufReader, BufWriter, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::LazyLock;
use std::time::Duration;

use serde_json::{json, Value};

use crate::pyint::parse_python_int;
use crate::resp::Resp;
use crate::state::STATE;

/// Python's STARTED = time.time() at module load — pinned at process start.
pub static STARTED_SECS: LazyLock<f64> = LazyLock::new(state::now_secs);

/// Endpoints whose JSON body carries the OpenAI-style `model` field.
const MODEL_BODY_PATHS: [&str; 5] = [
    "/v1/chat/completions",
    "/v1/completions",
    "/v1/messages",
    "/v1/responses",
    "/v1/embeddings",
];

fn main() {
    LazyLock::force(&STARTED_SECS);
    let p = params::init();
    if let Err(e) = config::init(&p.config_path) {
        eprintln!("llm-router: {e}");
        std::process::exit(1);
    }
    // systemctl/amd-smi come from the unit's `path`. Warnings only: amd-smi
    // failing at boot skips the VRAM gate, it does not leave :8080 unbound.
    for u in ["systemctl", "amd-smi"] {
        if httputil::which(u).is_none() {
            engine::log(&format!(
                "WARNING: {u} not on PATH; swaps needing it will fail (check the unit's path=)"
            ));
        }
    }
    let t = config::t();
    engine::log(&format!(
        "listening on 127.0.0.1:{}; models: {}",
        p.listen_port,
        t.models
            .iter()
            .map(|m| format!("{} -> :{} ({})", m.id, m.port, m.unit))
            .collect::<Vec<_>>()
            .join(", ")
    ));
    if !t.aliases.is_empty() {
        engine::log(&format!(
            "virtual models: {}",
            t.aliases
                .iter()
                .map(|a| format!(
                    "{} -> whatever is resident (wake {})",
                    a.id,
                    a.wake_id(&t.boot)
                ))
                .collect::<Vec<_>>()
                .join(", ")
        ));
    }
    let listener = match bind_listener(p.listen_port) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("llm-router: cannot bind 127.0.0.1:{}: {e}", p.listen_port);
            std::process::exit(1);
        }
    };
    for stream in listener.incoming() {
        match stream {
            Ok(s) => {
                std::thread::spawn(move || handle_connection(s));
            }
            Err(_) => continue,
        }
    }
}

/// ThreadingHTTPServer's server_bind: SO_REUSEADDR=1 (allow_reuse_address)
/// BEFORE bind — otherwise a systemd restart inside TIME_WAIT fails with
/// EADDRINUSE and crash-loops. request_queue_size = 5 (socketserver default).
fn bind_listener(port: u16) -> std::io::Result<TcpListener> {
    use std::os::unix::io::FromRawFd;
    unsafe {
        let fd = libc::socket(libc::AF_INET, libc::SOCK_STREAM, 0);
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let one: libc::c_int = 1;
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_REUSEADDR,
            &one as *const libc::c_int as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        let mut addr: libc::sockaddr_in = std::mem::zeroed();
        addr.sin_family = libc::AF_INET as libc::sa_family_t;
        addr.sin_port = port.to_be();
        addr.sin_addr = libc::in_addr {
            s_addr: u32::from_be_bytes([127, 0, 0, 1]).to_be(),
        };
        if libc::bind(
            fd,
            &addr as *const libc::sockaddr_in as *const libc::sockaddr,
            std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
        ) < 0
        {
            let e = std::io::Error::last_os_error();
            libc::close(fd);
            return Err(e);
        }
        if libc::listen(fd, 5) < 0 {
            let e = std::io::Error::last_os_error();
            libc::close(fd);
            return Err(e);
        }
        Ok(TcpListener::from_raw_fd(fd))
    }
}

/// One accepted connection: handle()'s keep-alive loop. The read half feeds
/// the BufReader, the write half feeds Resp; the original stream is what
/// proxy() polls for downstream EOF (Python polls self.connection, so
/// buffered pipelined data is invisible to the poll — identical here).
fn handle_connection(stream: TcpStream) {
    let read_half = match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let write_half = match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let mut reader = BufReader::with_capacity(64 * 1024, read_half);
    let mut resp = Resp::new(BufWriter::new(write_half));
    loop {
        // handle_one_request: raw_requestline = self.rfile.readline(65537)
        let mut line = Vec::new();
        let n = match reader.read_until(b'\n', &mut line) {
            Ok(n) => n,
            Err(_) => {
                resp.close_connection = true;
                break;
            }
        };
        if line.len() > 65_536 {
            resp.send_error(414, None, None, false); // REQUEST_URI_TOO_LONG
            break;
        }
        if n == 0 {
            resp.close_connection = true; // EOF
            break;
        }
        match parse_request(&mut resp, &mut reader, line) {
            Ok(Some(head)) => {
                resp.http09 = head.http09;
                dispatch(&stream, &mut resp, &mut reader, head);
                let _ = resp.w.flush(); // handle_one_request's wfile.flush()
            }
            // Empty request line (parse_request False with no error sent) or
            // an error response already sent: the connection closes.
            Ok(None) | Err(()) => {
                resp.close_connection = true;
                break;
            }
        }
        if resp.close_connection {
            break;
        }
    }
}

struct RequestHead {
    method: String,
    /// self.path after the gh-87389 `//` reduction; query string included.
    path: String,
    headers: Vec<(Vec<u8>, Vec<u8>)>,
    http09: bool,
}

/// CPython str repr (%r): single quotes unless the string holds a single
/// quote and no double quote; backslash/quote/control escapes; C0/C1
/// controls and DEL become \xNN, everything else printable stays raw.
fn py_repr(s: &str) -> String {
    let quote = if s.contains('\'') && !s.contains('"') {
        '"'
    } else {
        '\''
    };
    let mut out = String::with_capacity(s.len() + 2);
    out.push(quote);
    for c in s.chars() {
        let cp = c as u32;
        if c == '\\' {
            out.push_str("\\\\");
        } else if c == '\n' {
            out.push_str("\\n");
        } else if c == '\r' {
            out.push_str("\\r");
        } else if c == '\t' {
            out.push_str("\\t");
        } else if c == quote {
            out.push('\\');
            out.push(c);
        } else if cp < 0x20 || (0x7f..=0x9f).contains(&cp) {
            let _ = write!(out, "\\x{cp:02x}");
        } else {
            out.push(c);
        }
    }
    out.push(quote);
    out
}

/// parse_request's HTTP version validation: "HTTP/<major>.<minor>", both
/// components ASCII digits of at most 10 chars (Python ints are unbounded,
/// hence u64). Returns (major, minor, base_version_number).
fn parse_http_version(v: &str) -> Option<(u64, u64, String)> {
    let base = v.strip_prefix("HTTP/")?;
    let parts: Vec<&str> = base.split('.').collect();
    if parts.len() != 2 {
        return None;
    }
    for p in &parts {
        if p.is_empty() || p.len() > 10 || !p.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
    }
    Some((
        parts[0].parse::<u64>().ok()?,
        parts[1].parse::<u64>().ok()?,
        base.to_string(),
    ))
}

/// parse_request(). Ok(Some(head)) on success; Ok(None) when the connection
/// should close silently (empty request line); Err(()) when an error
/// response was already sent. Updates resp.close_connection exactly like
/// CPython (True at entry, False for >= HTTP/1.1, Connection header wins).
fn parse_request(
    resp: &mut Resp,
    reader: &mut BufReader<TcpStream>,
    raw: Vec<u8>,
) -> Result<Option<RequestHead>, ()> {
    resp.close_connection = true;
    // requestline = str(raw, 'iso-8859-1').rstrip('\r\n')
    let mut bytes = raw;
    while matches!(bytes.last(), Some(b'\r') | Some(b'\n')) {
        bytes.pop();
    }
    let requestline: String = bytes.iter().map(|&b| b as char).collect();
    let words: Vec<&str> = requestline.split_whitespace().collect();
    if words.is_empty() {
        return Ok(None);
    }
    let mut version = "HTTP/0.9".to_string();
    let mut http09 = false;
    if words.len() >= 3 {
        let v = words[words.len() - 1];
        let Some((major, minor, base)) = parse_http_version(v) else {
            resp.send_error(
                400,
                Some(&format!("Bad request version ({})", py_repr(v))),
                None,
                false,
            );
            return Err(());
        };
        version = v.to_string();
        if (major, minor) >= (1, 1) {
            resp.close_connection = false; // protocol_version is HTTP/1.1
        }
        if (major, minor) >= (2, 0) {
            resp.send_error(
                505,
                Some(&format!("Invalid HTTP version ({base})")),
                None,
                false,
            );
            return Err(());
        }
    }
    if !(2..=3).contains(&words.len()) {
        resp.send_error(
            400,
            Some(&format!("Bad request syntax ({})", py_repr(&requestline))),
            None,
            false,
        );
        return Err(());
    }
    let command = words[0];
    let mut path = words[1].to_string();
    if words.len() == 2 {
        resp.close_connection = true;
        if command != "GET" {
            resp.send_error(
                400,
                Some(&format!("Bad HTTP/0.9 request type ({})", py_repr(command))),
                None,
                false,
            );
            return Err(());
        }
        http09 = true;
    }
    // gh-87389: reduce a leading '//' to a single '/'.
    if path.starts_with("//") {
        path = format!("/{}", path.trim_start_matches('/'));
    }
    if http09 {
        // For HTTP/0.9, headers are not expected at all.
        return Ok(Some(RequestHead {
            method: command.to_string(),
            path,
            headers: Vec::new(),
            http09,
        }));
    }
    let headers = match httputil::read_headers(reader) {
        Ok(h) => h,
        Err(httputil::HeaderError::LineTooLong) => {
            resp.send_error(431, Some("Line too long"), Some("header line"), false);
            return Err(());
        }
        Err(httputil::HeaderError::TooManyHeaders) => {
            resp.send_error(
                431,
                Some("Too many headers"),
                Some("got more than 100 headers"),
                false,
            );
            return Err(());
        }
        // An OSError here is uncaught in CPython: the handler thread dies and
        // the connection closes without a response.
        Err(httputil::HeaderError::Io(_)) => return Err(()),
    };
    // self.headers.get('Connection', "") — email Message.get is
    // case-insensitive on the name and returns the FIRST match.
    if let Some((_, v)) = headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(b"connection"))
    {
        let val = String::from_utf8_lossy(v).to_lowercase();
        if val == "close" {
            resp.close_connection = true;
        } else if val == "keep-alive" {
            resp.close_connection = false;
        }
    }
    // Expect: 100-continue (string comparison request_version >= "HTTP/1.1").
    if let Some((_, v)) = headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(b"expect"))
    {
        let val = String::from_utf8_lossy(v).to_lowercase();
        if val == "100-continue" && version.as_str() >= "HTTP/1.1" {
            resp.continue_100();
        }
    }
    Ok(Some(RequestHead {
        method: command.to_string(),
        path,
        headers,
        http09,
    }))
}

/// mname = 'do_' + self.command — only GET, POST and PUT (do_PUT = do_POST)
/// exist; anything else is a 501.
fn dispatch(
    stream: &TcpStream,
    resp: &mut Resp,
    reader: &mut BufReader<TcpStream>,
    head: RequestHead,
) {
    match head.method.as_str() {
        "GET" => do_get(stream, resp, head),
        "POST" | "PUT" => do_post(stream, resp, reader, head),
        other => {
            resp.send_error(
                501,
                Some(&format!("Unsupported method ({})", py_repr(other))),
                None,
                false,
            );
        }
    }
}

/// _send(): send_response + Content-Type + Content-Length + body.
fn send(resp: &mut Resp, code: u16, body: &[u8], ctype: &str) {
    resp.send_response(code);
    resp.send_body(ctype, body);
}

fn send_json(resp: &mut Resp, code: u16, body: String) {
    send(resp, code, body.as_bytes(), "application/json");
}

fn dumps_json(v: &Value) -> String {
    pyjson::dumps(&pyjson::from_value(v))
}

fn lease_off_json() -> String {
    dumps_json(&json!({
        "error": {"type": "unavailable", "message": "the LLM lease is off: gpu-mode llm"}
    }))
}

fn model_ids() -> Vec<String> {
    config::t().models.iter().map(|m| m.id.clone()).collect()
}

fn do_get(stream: &TcpStream, resp: &mut Resp, head: RequestHead) {
    let path = head.path.split('?').next().unwrap_or("");
    if path == "/v1/models" {
        advertise(resp);
        return;
    }
    if path == "/swap/metrics" || path == "/v1/swap/metrics" {
        let snap = metrics::build();
        send_json(resp, 200, dumps_json(&metrics::render_json(&snap)));
        return;
    }
    if path == "/swap/metrics/prometheus" || path == "/v1/swap/metrics/prometheus" {
        let snap = metrics::build();
        let body = metrics::render_prometheus(&snap);
        send(resp, 200, body.as_bytes(), "text/plain; charset=utf-8");
        return;
    }
    let live = engine::live_model();
    let Some(live) = live else {
        if path == "/v1/status" {
            status_stub(resp);
            return;
        }
        send_json(resp, 503, lease_off_json());
        return;
    };
    let t = config::t();
    let m = &t.models[t.by_id[&live]];
    if path == "/v1/status" && matches!(m.kind(), "llama" | "vk" | "tensorfold" | "radiance") {
        // Synthesize the strata-dialect /v1/status for engines without one.
        let engine_name = match m.kind() {
            "llama" => "llama.cpp",
            "vk" => "qwen4-vk",
            "tensorfold" => "tensorfold",
            "radiance" => "radiance",
            _ => "strata",
        };
        let out = json!({
            "service": "llm-router",
            "engine": engine_name,
            "model": live,
            "loaded": true,
            "in_flight": engine::inflight_of(m),
            "auto_load": false,
            "models": model_ids(),
        });
        send_json(resp, 200, dumps_json(&out));
        return;
    }
    proxy::proxy(
        stream,
        resp,
        proxy::Outgoing {
            method: "GET".to_string(),
            path: head.path.clone(),
            body: None,
            headers: head.headers.clone(),
            upstream_port: m.port,
            model_id: Some(live),
            alias_id: None,
        },
    );
}

/// rfile.read(n): up to n bytes, partial data at EOF without raising.
fn read_up_to<R: Read>(r: &mut R, n: usize) -> Vec<u8> {
    let mut buf = vec![0u8; n];
    let mut filled = 0;
    while filled < n {
        match r.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(m) => filled += m,
            Err(_) => break, // CPython would propagate; we keep the partial body
        }
    }
    buf.truncate(filled);
    buf
}

fn do_post(
    stream: &TcpStream,
    resp: &mut Resp,
    reader: &mut BufReader<TcpStream>,
    head: RequestHead,
) {
    let path = head.path.split('?').next().unwrap_or("");
    // n = int(self.headers.get("Content-Length") or 0)
    let cl = head
        .headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(b"content-length"));
    let n: i128 = match cl {
        None => 0,
        Some((_, v)) => {
            if v.is_empty() {
                0 // "" is falsy -> `or 0`
            } else {
                let s = String::from_utf8_lossy(v);
                match parse_python_int(&s, 10) {
                    Some(n) => n.to_i128_saturating(),
                    None => {
                        // CPython's ValueError kills the handler thread with no
                        // response; the port answers 400 instead (deviation).
                        resp.send_error(400, Some("Bad Content-Length"), None, false);
                        return;
                    }
                }
            }
        }
    };
    if n < 0 {
        // CPython would call rfile.read(negative) and block to EOF; refuse.
        resp.send_error(400, Some("Bad Content-Length"), None, false);
        return;
    }
    if n > 64 * 1024 * 1024 {
        // 413 is answered BEFORE the body is read (CPython returns at once).
        send_json(
            resp,
            413,
            dumps_json(&json!({
                "error": {"type": "invalid_request", "message": "llm-router: body too large"}
            })),
        );
        return;
    }
    let body = read_up_to(reader, n as usize);
    let mut target = if MODEL_BODY_PATHS.contains(&path) {
        pick_target(&body)
    } else {
        None
    };
    if let Some(tg) = target.clone() {
        let always_target = config::t()
            .by_id
            .get(&tg)
            .is_some_and(|&i| config::t().models[i].always);
        if !config::t().by_alias.contains_key(&tg) && !always_target && is_probe(&body) {
            // "Are you still there?" is answered by whatever is live.
            let live_now = engine::live_model();
            if let Some(l) = &live_now {
                if l != &tg {
                    engine::log(&format!("NOD {tg} -> {l} (probe: {n} body bytes; no swap)"));
                }
            }
            target = None;
        }
    }
    let (port, lane, alias_id) = match target {
        None => {
            let Some(live) = engine::live_model() else {
                send_json(resp, 503, lease_off_json());
                return;
            };
            let t = config::t();
            let m = &t.models[t.by_id[&live]];
            (m.port, live, None)
        }
        Some(tg) => {
            let is_alias = config::t().by_alias.contains_key(&tg);
            match engine::route(&tg) {
                Ok((port, lane)) => (port, lane, if is_alias { Some(tg) } else { None }),
                Err(e) => {
                    if is_alias {
                        // The alias asked and the shim could not answer: count it.
                        let mut g = STATE.lock().unwrap_or_else(|x| x.into_inner());
                        let s = state::stat(&mut g.alias_stats, &tg);
                        s.requests += 1;
                        s.errors += 1;
                    }
                    send_json(resp, e.status, dumps_json(&e.body));
                    return;
                }
            }
        }
    };
    let body = if alias_id.is_some() {
        rewrite_alias_model(body, &lane)
    } else {
        body
    };
    proxy::proxy(
        stream,
        resp,
        proxy::Outgoing {
            // do_PUT = do_POST, and do_POST hardcodes _proxy("POST", ...):
            // a PUT is proxied upstream AS POST.
            method: "POST".to_string(),
            path: head.path.clone(),
            body: Some(body),
            headers: head.headers.clone(),
            upstream_port: port,
            model_id: Some(lane),
            alias_id,
        },
    );
}

/// _pick_target(): the model a request asks for, exactly — a table engine OR
/// a virtual alias. Unknown/absent -> None (the live engine untouched).
fn pick_target(body: &[u8]) -> Option<String> {
    if body.is_empty() {
        return None;
    }
    // decode("utf-8", "replace") then json.loads, all inside the try.
    let text = String::from_utf8_lossy(body);
    let b = pyjson::parse_python(&text)?;
    if let Some(s) = b.get("model").and_then(pyjson::Json::as_str) {
        let t = config::t();
        if t.by_id.contains_key(s) || t.by_alias.contains_key(s) {
            return Some(s.to_string());
        }
    }
    None
}

/// _is_probe(): tiny prompt AND tiny answer — a liveness/readiness
/// completion must never cost a swap.
fn is_probe(body: &[u8]) -> bool {
    if body.is_empty() {
        return false;
    }
    let text = String::from_utf8_lossy(body); // decode("utf-8", "replace")
    let Some(b) = pyjson::parse_python(&text) else {
        return false;
    };
    if !matches!(b, pyjson::Json::Obj(_)) {
        return false; // CPython's b.get would raise AttributeError uncaught
    }
    let p = params::PARAMS.get().expect("params initialised at startup");
    // mt = b.get("max_tokens", b.get("max_completion_tokens"))
    let mt = b
        .get("max_tokens")
        .or_else(|| b.get("max_completion_tokens"));
    // isinstance(mt, int) and not isinstance(mt, bool): floats and bools are
    // rejected. RawNumber is an arbitrary-precision Python int; a positive
    // value outside i64 is necessarily above the tiny probe budget, while a
    // negative one is below it.
    let mt = match mt {
        Some(pyjson::Json::Int(i)) => *i,
        Some(pyjson::Json::RawNumber(n)) if n.starts_with('-') => i64::MIN,
        Some(pyjson::Json::RawNumber(_)) => return false,
        _ => return false,
    };
    if mt > p.probe_max_tokens {
        return false;
    }
    if b.get("tools").is_some_and(|v| v.truthy()) {
        return false;
    }
    let Some(pyjson::Json::Arr(msgs)) = b.get("messages") else {
        return false;
    };
    if msgs.is_empty() {
        return false;
    }
    let mut chars: i64 = 0;
    for m in msgs {
        let c = m.get("content");
        match c {
            Some(pyjson::Json::Str(s)) => chars += s.len() as i64,
            Some(pyjson::Json::Arr(parts)) => {
                for part in parts {
                    if !matches!(part, pyjson::Json::Obj(_)) {
                        return false;
                    }
                    // p.get("type", "text") != "text" -> not a probe
                    match part.get("type") {
                        None => {}
                        Some(pyjson::Json::Str(t)) if t.matches("text") => {}
                        Some(_) => return false,
                    }
                    // chars += len(p.get("text") or "")
                    match part.get("text") {
                        None => {}
                        Some(pyjson::Json::Str(s)) => chars += s.len() as i64,
                        // len() also accepts nonempty lists and dictionaries;
                        // empty containers take the `or ""` branch and add 0.
                        Some(pyjson::Json::Arr(a)) => chars += a.len() as i64,
                        Some(pyjson::Json::Obj(o)) => chars += o.len() as i64,
                        Some(v) if !v.truthy() => {}
                        // len() of a truthy non-string raises TypeError in
                        // CPython; treat it as "not a probe" instead.
                        Some(_) => return false,
                    }
                }
            }
            // content missing or null: nothing to count
            None | Some(pyjson::Json::Null) => {}
            // numbers/bools/objects: content parts we do not understand
            Some(_) => return false,
        }
    }
    chars <= p.probe_max_chars
}

/// rewrite_alias_model(): send the lane's real id upstream instead of the
/// virtual name (Radiance validates `model` and 404s on a foreign name).
/// json.dumps(payload, separators=(",", ":")) — compact, ensure_ascii.
fn rewrite_alias_model(body: Vec<u8>, lane: &str) -> Vec<u8> {
    // json.loads(body_bytes.decode("utf-8")) — STRICT utf-8, no "replace".
    let Ok(text) = String::from_utf8(body.clone()) else {
        return body;
    };
    let Some(payload) = pyjson::parse_python(&text) else {
        return body;
    };
    let pyjson::Json::Obj(mut obj) = payload else {
        return body; // .get on a non-dict -> AttributeError -> caught
    };
    let model =
        obj.iter()
            .find(|(key, _)| key.matches("model"))
            .and_then(|(_, value)| match value {
                pyjson::Json::Str(s) => s.as_str().map(str::to_string),
                _ => None,
            });
    let Some(m) = model else {
        // A non-string `model` makes Python's `in BY_ALIAS` raise TypeError
        // uncaught; leave the body unchanged (safe deviation).
        return body;
    };
    if !config::t().by_alias.contains_key(&m) {
        return body;
    }
    if let Some((_, value)) = obj.iter_mut().find(|(key, _)| key.matches("model")) {
        *value = pyjson::Json::from(lane);
    }
    pyjson::dumps_compact(&pyjson::Json::Obj(obj)).into_bytes()
}

/// _advertise(): GET /v1/models — every family, llama-router-style.
fn advertise(resp: &mut Resp) {
    let t = config::t();
    let live = engine::live_model();
    let mut data: Vec<Value> = Vec::new();
    // seen keys are d.get("id") — Option<String> (missing/non-string -> None,
    // like Python's hashable None key).
    let mut seen: HashSet<Option<String>> = HashSet::new();
    for m in &t.models {
        // try: urlopen(...) except Exception: pass — any failure (including a
        // non-dict item, whose .get raises) skips the rest of THIS engine.
        if let Some(root) = httputil::get_json(m.port, "/v1/models", Duration::from_secs(4)) {
            let theirs = root
                .get("data")
                .and_then(|d| d.as_array())
                .cloned()
                .unwrap_or_default();
            for d in theirs {
                let Some(obj) = d.as_object() else {
                    break; // d.get -> AttributeError -> except: pass
                };
                let id = obj
                    .get("id")
                    .and_then(|i| i.as_str())
                    .map(|s| s.to_string());
                if seen.contains(&id) {
                    continue;
                }
                seen.insert(id.clone());
                let has_status = obj.contains_key("status");
                let has_meta = obj.contains_key("meta");
                let mut d = d;
                // None == None is True in Python: an id-less entry is
                // "loaded" while nothing is resident — reproduced exactly.
                let is_live = if m.always {
                    engine::loaded_of(m)
                } else {
                    id == live
                };
                if !has_status {
                    d.as_object_mut().unwrap().insert(
                        "status".to_string(),
                        json!({"value": if is_live { "loaded" } else { "unloaded" }}),
                    );
                }
                if !has_meta {
                    if let Some(ctx) = m.max_ctx.filter(|&c| c != 0) {
                        d.as_object_mut()
                            .unwrap()
                            .insert("meta".to_string(), json!({"n_ctx": ctx}));
                    }
                }
                data.push(d);
            }
        }
        if !seen.contains(&Some(m.id.clone())) {
            seen.insert(Some(m.id.clone()));
            let is_live = if m.always {
                engine::loaded_of(m)
            } else {
                Some(m.id.clone()) == live
            };
            let mut entry = json!({
                "id": m.id,
                "object": "model",
                "status": {"value": if is_live { "loaded" } else { "unloaded" }},
            });
            if let Some(ctx) = m.max_ctx.filter(|&c| c != 0) {
                entry
                    .as_object_mut()
                    .unwrap()
                    .insert("meta".to_string(), json!({"n_ctx": ctx}));
            }
            data.push(entry);
        }
    }
    // by_id = {d.get("id"): d for d in data} — last wins; string ids only.
    // Indices into `data` (not references: the alias loop pushes to data).
    let mut by_id: HashMap<String, usize> = HashMap::new();
    for (i, d) in data.iter().enumerate() {
        if let Some(id) = d.get("id").and_then(|i| i.as_str()) {
            by_id.insert(id.to_string(), i);
        }
    }
    for a in &t.aliases {
        // ctx_src = BY_ID[live] if live else BY_ID[a.get("wake") or BOOT]
        let ctx_src: Option<&config::Model> = match &live {
            Some(l) => t.by_id.get(l).map(|&i| &t.models[i]),
            None => {
                let wake = a.wake_id(&t.boot);
                t.by_id.get(&wake).map(|&i| &t.models[i])
            }
        };
        // Owned clone so the immutable borrow of `data` ends before push().
        let arch_src: Option<Value> = match &live {
            Some(l) => by_id.get(l).map(|&i| data[i].clone()),
            None => None,
        };
        let mut entry = json!({
            "id": a.id,
            "object": "model",
            "status": {"value": if live.is_some() { "loaded" } else { "unloaded" }},
        });
        // "architecture": (arch_src or {}).get("architecture") or {default}
        let arch = arch_src
            .as_ref()
            .and_then(|d| d.get("architecture"))
            .filter(|v| httputil::py_truthy(v))
            .cloned()
            .unwrap_or_else(|| {
                let mods = a
                    .modalities
                    .clone()
                    .filter(|v| !v.is_empty())
                    .unwrap_or_else(|| vec!["text".to_string(), "image".to_string()]);
                json!({
                    "input_modalities": mods,
                    "output_modalities": ["text"],
                })
            });
        entry
            .as_object_mut()
            .unwrap()
            .insert("architecture".to_string(), arch);
        // meta: the live entry's n_ctx, else the ctx source's max_ctx.
        let arch_ctx = arch_src
            .as_ref()
            .and_then(|d| d.get("meta"))
            .and_then(|m| m.get("n_ctx"))
            .filter(|v| httputil::py_truthy(v))
            .and_then(httputil::json_int);
        let meta_nctx = match arch_ctx {
            Some(n) => Some(n),
            None => ctx_src.and_then(|m| m.max_ctx).filter(|&c| c != 0),
        };
        if let Some(n) = meta_nctx {
            entry
                .as_object_mut()
                .unwrap()
                .insert("meta".to_string(), json!({"n_ctx": n}));
        }
        if let Some(desc) = &a.description {
            if !desc.is_empty() {
                entry
                    .as_object_mut()
                    .unwrap()
                    .insert("description".to_string(), json!(desc));
            }
        }
        if !seen.contains(&Some(a.id.clone())) {
            seen.insert(Some(a.id.clone()));
            data.push(entry);
        }
    }
    let out = json!({
        "object": "list",
        "data": data,
        "swap": {
            "live": live,
            "default": t.boot,
            "aliases": t.aliases.iter().map(|a| a.id.clone()).collect::<Vec<String>>(),
        },
    });
    send_json(resp, 200, dumps_json(&out));
}

/// _status_stub(): GET /v1/status with nothing live.
fn status_stub(resp: &mut Resp) {
    let out = json!({
        "service": "llm-router",
        "model": Value::Null,
        "loaded": false,
        "auto_load": false,
        "models": model_ids(),
        "hint": "gpu-mode llm",
    });
    send_json(resp, 503, dumps_json(&out));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repr_quoting() {
        assert_eq!(py_repr("GET / HTTP/1.1"), "'GET / HTTP/1.1'");
        assert_eq!(py_repr("it's"), "\"it's\"");
        assert_eq!(py_repr("a\"b"), "'a\"b'");
        assert_eq!(py_repr("a'b\"c"), "'a\\'b\"c'");
        assert_eq!(py_repr("a\nb"), "'a\\nb'");
        assert_eq!(py_repr("a\\b"), "'a\\\\b'");
        assert_eq!(py_repr("\u{7}"), "'\\x07'");
        assert_eq!(py_repr("é"), "'é'"); // printable stays raw
    }

    #[test]
    fn http_version_validation() {
        assert_eq!(
            parse_http_version("HTTP/1.1"),
            Some((1, 1, "1.1".to_string()))
        );
        assert_eq!(
            parse_http_version("HTTP/12.3"),
            Some((12, 3, "12.3".to_string()))
        );
        assert_eq!(parse_http_version("HTTP/1"), None);
        assert_eq!(parse_http_version("HTTP/1.1.1"), None);
        assert_eq!(parse_http_version("HTTP/1.x"), None);
        assert_eq!(parse_http_version("XYZ/1.1"), None);
        assert_eq!(parse_http_version("HTTP/"), None);
        // 10 digits fit u64 (Python ints are unbounded; >= 2.0 -> 505).
        assert_eq!(
            parse_http_version("HTTP/9999999999.1"),
            Some((9_999_999_999, 1, "9999999999.1".to_string()))
        );
    }
}
