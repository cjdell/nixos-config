// Response writing. Reproduces http.server's wire behaviour exactly:
// send_response() emits status + Server + Date; our own responses carry no
// Connection header (keep-alive is the default); send_error() closes the
// connection and renders the DEFAULT_ERROR_MESSAGE HTML page; 100 Continue is
// a bare status line with no headers at all.
use std::io::{BufWriter, Write};
use std::net::TcpStream;

/// Server header value — byte-identical to what the live Python shim emits
/// (server_version "strata-swap/1" + CPython's sys_version suffix). Kept as-is
/// so the wire output does not change under the port.
pub const SERVER_STRING: &str = "strata-swap/1 Python/3.14.8";

/// Python 3.14 HTTPStatus phrases (send_error's default message).
pub fn reason(code: u16) -> &'static str {
    match code {
        100 => "Continue",
        101 => "Switching Protocols",
        102 => "Processing",
        103 => "Early Hints",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        203 => "Non-Authoritative Information",
        204 => "No Content",
        205 => "Reset Content",
        206 => "Partial Content",
        207 => "Multi-Status",
        208 => "Already Reported",
        226 => "IM Used",
        300 => "Multiple Choices",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        305 => "Use Proxy",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        407 => "Proxy Authentication Required",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Content Too Large",
        414 => "URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        417 => "Expectation Failed",
        418 => "I'm a Teapot",
        421 => "Misdirected Request",
        422 => "Unprocessable Content",
        423 => "Locked",
        424 => "Failed Dependency",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        506 => "Variant Also Negotiates",
        507 => "Insufficient Storage",
        508 => "Loop Detected",
        // 509 is NOT in CPython's HTTPStatus: send_error falls back to '???'.
        510 => "Not Extended",
        511 => "Network Authentication Required",
        _ => "???",
    }
}

/// Python 3.14 HTTPStatus descriptions (send_error's default explanation).
pub fn description(code: u16) -> &'static str {
    match code {
        100 => "Request received, please continue",
        101 => "Switching to new protocol; obey Upgrade header",
        102 => "Server is processing the request",
        103 => "Headers sent to prepare for the response",
        200 => "Request fulfilled, document follows",
        201 => "Document created, URL follows",
        202 => "Request accepted, processing continues off-line",
        203 => "Request fulfilled from cache",
        204 => "Request fulfilled, nothing follows",
        205 => "Clear input form for further input",
        206 => "Partial content follows",
        207 => "Response contains multiple statuses in the body",
        208 => "Operation has already been reported",
        226 => "Request completed using instance manipulations",
        300 => "Object has several resources -- see URI list",
        301 => "Object moved permanently -- see URI list",
        302 => "Object moved temporarily -- see URI list",
        303 => "Object moved -- see Method and URL list",
        304 => "Document has not changed since given time",
        305 => "You must use proxy specified in Location to access this resource",
        307 => "Object moved temporarily -- see URI list",
        308 => "Object moved permanently -- see URI list",
        400 => "Bad request syntax or unsupported method",
        401 => "No permission -- see authorization schemes",
        402 => "No payment -- see charging schemes",
        403 => "Request forbidden -- authorization will not help",
        404 => "Nothing matches the given URI",
        405 => "Specified method is invalid for this resource",
        406 => "URI not available in preferred format",
        407 => "You must authenticate with this proxy before proceeding",
        408 => "Request timed out; try again later",
        409 => "Request conflict",
        410 => "URI no longer exists and has been permanently removed",
        411 => "Client must specify Content-Length",
        412 => "Precondition in headers is false",
        413 => "Content is too large",
        414 => "URI is too long",
        415 => "Entity body in unsupported format",
        416 => "Cannot satisfy request range",
        417 => "Expect condition could not be satisfied",
        418 => "Server refuses to brew coffee because it is a teapot",
        421 => "Server is not able to produce a response",
        422 => "Server is not able to process the contained instructions",
        423 => "Resource of a method is locked",
        424 => "Dependent action of the request failed",
        425 => "Server refuses to process a request that might be replayed",
        426 => "Server refuses to perform the request using the current protocol",
        428 => "The origin server requires the request to be conditional",
        429 => "The user has sent too many requests in a given amount of time (\"rate limiting\")",
        431 => "The server is unwilling to process the request because its header fields are too large",
        451 => "Server is unavailable for legal reasons",
        500 => "Server got itself in trouble",
        501 => "Server does not support this operation",
        502 => "Invalid responses from another server/proxy",
        503 => "The server cannot process the request due to a high load",
        504 => "The server gateway is not responding or has timed out",
        505 => "Cannot fulfill request",
        506 => "Server internally negotiated a variant",
        507 => "There is not enough storage space to complete the request",
        508 => "The server detected an infinite loop while processing a request with \"Depth: infinite\"",
        510 => "Further extensions to the request are required for it to succeed",
        511 => "Client needs to authenticate itself to gain network access",
        _ => "???",
    }
}

const WEEKDAYS: [&str; 7] = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
const MONTHS: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];

/// email.utils.formatdate(usegmt=True) — RFC 2822 GMT date from epoch seconds.
pub fn rfc2822_gmt(secs: i64) -> String {
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let (hh, mm, ss) = (rem / 3600, (rem % 3600) / 60, rem % 60);
    // days since 1970-01-01 (a Thursday): wday index with Monday=0.
    let wday = (days + 3).rem_euclid(7) as usize;
    let (y, m, d) = civil_from_days(days);
    format!(
        "{}, {:02} {} {:04} {:02}:{:02}:{:02} GMT",
        WEEKDAYS[wday],
        d,
        MONTHS[m - 1],
        y,
        hh,
        mm,
        ss
    )
}

/// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01).
fn civil_from_days(z: i64) -> (i64, usize, u32) {
    let z = z + 719_468; // shift to days since 0000-03-01
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as usize;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

/// html.escape(s, quote=False) — only &, <, > are escaped.
pub fn html_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(c),
        }
    }
    out
}

/// The response writer. `close_connection` is set by the proxy path before
/// sending (Python's close_connection=True) — it only affects whether the
/// caller keeps the connection open afterwards, not what goes on the wire
/// (we never emit a Connection header, matching the live shim).
pub struct Resp {
    pub w: BufWriter<TcpStream>,
    pub protocol_version: String,
    pub server_version: String,
    pub close_connection: bool,
    pub headers_sent: bool,
    /// request_version == "HTTP/0.9": send_response_only/send_header/
    /// end_headers emit NOTHING (CPython guards every one of them); only the
    /// body write still happens. Set per request by the connection loop.
    pub http09: bool,
}

impl Resp {
    pub fn new(w: BufWriter<TcpStream>) -> Self {
        Resp {
            w,
            protocol_version: "HTTP/1.1".into(),
            server_version: SERVER_STRING.into(),
            close_connection: false,
            headers_sent: false,
            http09: false,
        }
    }

    /// Status line only — "HTTP/1.1 {code} {message}\r\n" with the trailing
    /// space even when the message is empty (Python's "%s %d %s\r\n").
    pub fn send_response_only(&mut self, code: u16, message: &str) {
        if self.http09 {
            return; // CPython: `if self.request_version != 'HTTP/0.9'`
        }
        // write!, not writeln!: the format string carries the CRLF itself.
        let _ = write!(self.w, "{} {} {}\r\n", self.protocol_version, code, message);
    }

    /// Status + Server + Date (Python's send_response()).
    pub fn send_response(&mut self, code: u16) {
        self.send_response_msg(code, reason(code));
    }

    pub fn send_response_msg(&mut self, code: u16, message: &str) {
        self.send_response_only(code, message);
        let server = self.server_version.clone();
        self.header("Server", &server);
        self.header("Date", &rfc2822_gmt(crate::state::now_secs() as i64));
    }

    pub fn header(&mut self, name: &str, value: &str) {
        if self.http09 {
            return;
        }
        let _ = write!(self.w, "{}: {}\r\n", name, value);
    }

    /// Raw-byte header line — header values on the wire are Latin-1 in
    /// Python (http.client decodes iso-8859-1, send_header re-encodes), so
    /// forwarding preserves the original bytes verbatim.
    pub fn header_bytes(&mut self, name: &[u8], value: &[u8]) {
        if self.http09 {
            return;
        }
        let _ = self.w.write_all(name);
        let _ = self.w.write_all(b": ");
        let _ = self.w.write_all(value);
        let _ = self.w.write_all(b"\r\n");
    }

    pub fn end_headers(&mut self) {
        if !self.http09 {
            let _ = self.w.write_all(b"\r\n");
            let _ = self.w.flush();
        }
        self.headers_sent = true;
    }

    /// 100 Continue: status line + blank line (handle_expect_100 calls
    /// send_response_only + end_headers), no Server/Date.
    pub fn continue_100(&mut self) {
        if self.http09 {
            return;
        }
        let _ = self.w.write_all(b"HTTP/1.1 100 Continue\r\n\r\n");
        let _ = self.w.flush();
    }

    /// Python's send_error(): status + Server + Date, Connection: close
    /// (whose send_header side effect sets close_connection), Content-Type:
    /// text/html;charset=utf-8, Content-Length, the HTML page. The body is
    /// omitted for 1xx/204/205/304 and HEAD; `explain` overrides the default
    /// long description (parse_request passes str(err) for the 431s).
    pub fn send_error(
        &mut self,
        code: u16,
        message: Option<&str>,
        explain: Option<&str>,
        head: bool,
    ) {
        self.close_connection = true; // send_header('Connection', 'close')
        let msg = message.unwrap_or_else(|| reason(code));
        self.send_response_msg(code, msg);
        self.header("Connection", "close");
        let explain = explain.unwrap_or_else(|| description(code));
        let omit = code < 200 || code == 204 || code == 205 || code == 304 || head;
        let body = if omit {
            String::new()
        } else {
            error_page(code, msg, explain)
        };
        if !omit {
            self.header("Content-Type", "text/html;charset=utf-8");
            self.header("Content-Length", &body.len().to_string());
        }
        self.end_headers();
        if !body.is_empty() {
            let _ = self.w.write_all(body.as_bytes());
            let _ = self.w.flush();
        }
    }

    /// Arbitrary body with explicit headers already sent (JSON payloads).
    pub fn send_body(&mut self, content_type: &str, body: &[u8]) {
        self.header("Content-Type", content_type);
        self.header("Content-Length", &body.len().to_string());
        self.end_headers();
        let _ = self.w.write_all(body);
        let _ = self.w.flush();
    }
}

/// DEFAULT_ERROR_MESSAGE (CPython 3.14, including the color-scheme style
/// block) rendered with Python's %-formatting.
fn error_page(code: u16, message: &str, explain: &str) -> String {
    format!(
        r#"<!DOCTYPE HTML>
<html lang="en">
    <head>
        <meta charset="utf-8">
        <style type="text/css">
            :root {{
                color-scheme: light dark;
            }}
        </style>
        <title>Error response</title>
    </head>
    <body>
        <h1>Error response</h1>
        <p>Error code: {code}</p>
        <p>Message: {msg}.</p>
        <p>Error code explanation: {code} - {exp}.</p>
    </body>
</html>
"#,
        code = code,
        msg = html_escape(message),
        exp = html_escape(explain),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn date_formatting() {
        assert_eq!(rfc2822_gmt(0), "Thu, 01 Jan 1970 00:00:00 GMT");
        assert_eq!(rfc2822_gmt(1766584496), "Wed, 24 Dec 2025 13:54:56 GMT");
    }

    #[test]
    fn html_escape_only_three() {
        assert_eq!(
            html_escape("a & b < c > d \" e ' f"),
            "a &amp; b &lt; c &gt; d \" e ' f"
        );
    }

    #[test]
    fn error_page_matches_python() {
        let page = error_page(400, "Bad request syntax ('foo')", description(400));
        assert!(page.starts_with("<!DOCTYPE HTML>\n<html lang=\"en\">\n"));
        assert!(page.contains("<p>Error code: 400</p>"));
        // quote=False: single quotes are NOT escaped by html.escape
        assert!(page.contains("<p>Message: Bad request syntax ('foo').</p>"));
        assert!(page.ends_with("</html>\n"));
    }
}
