//! The health surface: `/health` for the machine, `/` for the person, `/metrics` for Prometheus.
//!
//! `/health` is a status code, not a page: **503 when any link is broken, 200 otherwise.** That is
//! what makes it a monitoring row — `common/monitoring-endpoints.nix`'s `mkHttp` checks the status,
//! so a broken feed pages in Slack the way every other outage here does. The body is the same JSON
//! the probe verb prints, so the two never disagree about what "broken" means.
//!
//! The rule the verdict implements, and the one the old setup violated: **silence is not success.**
//! A feed that has seen no detections is `idle`, not `ok`, and it is `broken` when Frigate's own API
//! says there was something to see that the subscription never delivered. "The service is running"
//! was the claim that failed on 2026-12-12; this page answers the claim that actually matters.
//!
//! Hand-rolled HTTP, like every other server in this repo: `common-web` owns the request parsing
//! and the response framing, so this file is only the routing table and the verdict.

use crate::chain::{Chain, SharedChain};
use common_web as web;
use std::io;
use std::net::{TcpListener, TcpStream};

pub struct HealthCfg {
    pub bind: String,
    pub port: u16,
    pub grace_s: u64,
}

pub fn serve(chain: SharedChain, cfg: &HealthCfg) -> io::Result<()> {
    let listener = TcpListener::bind(format!("{}:{}", cfg.bind, cfg.port))?;
    // `filter_map(|s| s.ok())` rather than an `if let` in the body: a socket that fails to open is
    // not a request, and there is nothing to answer.
    for mut stream in listener.incoming().filter_map(|s| s.ok()) {
        answer(&mut stream, &chain, cfg.grace_s);
    }
    Ok(())
}

fn answer(stream: &mut TcpStream, chain: &SharedChain, grace: u64) {
    let req = match web::read_request(stream) {
        Some(r) => r,
        None => return,
    };
    let mut c = chain.lock().unwrap();
    c.now = common_ctime::now_unix();
    let (verdict, _) = c.verdict(grace);
    match req.path() {
        // 503 rather than 200-with-a-field, because every monitor in this repo checks a status.
        "/health" => {
            let status = if verdict == "broken" { 503 } else { 200 };
            web::respond(stream, status, "application/json", &c.json(grace)).ok();
        }
        "/metrics" => {
            web::respond(stream, 200, "text/plain; charset=utf-8", &c.metrics(grace)).ok();
        }
        "/" => {
            web::respond(stream, 200, "text/html; charset=utf-8", &page(&c, grace)).ok();
        }
        _ => {
            web::respond(stream, 404, "text/plain", "not found\n").ok();
        }
    }
}

/// A page a person can look at during an incident: the chain, in order, with the number that
/// answers each link. No CSS beyond legibility, no bundle — the whole point is that it is readable
/// in `curl` from a box that has nothing else installed.
fn page(c: &Chain, grace: u64) -> String {
    let (verdict, reason) = c.verdict(grace);
    let mut out = String::new();
    out.push_str("<!doctype html><html><head><meta charset=\"utf-8\"><title>camera feed</title>");
    out.push_str("<style>body{font-family:system-ui;margin:2rem;max-width:70ch}table{border-collapse:collapse}td,th{padding:.4rem .6rem;border-bottom:1px solid #ccc;text-align:left;vertical-align:top}</style>");
    out.push_str("</head><body><h1>camera feed</h1>");
    out.push_str(&format!(
        "<p>verdict: <strong>{verdict}</strong> — {reason}</p><p>uptime {} s</p>",
        c.now.saturating_sub(c.started)
    ));
    out.push_str("<table><tr><th>link</th><th>state</th><th>evidence</th></tr>");
    for l in c.links(grace) {
        out.push_str(&format!(
            "<tr><td>{}</td><td>{}</td><td>{}</td></tr>",
            l.name, l.state, l.detail
        ));
    }
    out.push_str("</table><p>JSON: <a href=\"/health\">/health</a> · Prometheus: <a href=\"/metrics\">/metrics</a></p></body></html>");
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::sync::{Arc, Mutex};

    // `answer` writes to a socket, so the test opens one: a loopback connection is the smallest
    // thing that can hold a real HTTP response, and reading it back is the same check gatus does.
    fn ask(chain: SharedChain, path: &str) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let owned = chain.clone();
        let handle = std::thread::spawn(move || {
            for mut s in listener.incoming().filter_map(|x| x.ok()) {
                answer(&mut s, &owned, 60);
            }
        });
        let mut stream = TcpStream::connect(format!("127.0.0.1:{port}")).unwrap();
        stream
            .write_all(format!("GET {path} HTTP/1.1\r\nHost: x\r\n\r\n").as_bytes())
            .unwrap();
        let mut body = String::new();
        stream.read_to_string(&mut body).unwrap();
        drop(handle);
        body
    }

    #[test]
    fn a_chain_with_nothing_observed_answers_503() {
        let chain: SharedChain = Arc::new(Mutex::new(Chain::new()));
        let resp = ask(chain, "/health");
        assert!(
            resp.starts_with("HTTP/1.1 503"),
            "nothing observed is not ok: {resp}"
        );
        assert!(
            resp.contains("\"verdict\": \"broken\""),
            "the body names the verdict: {resp}"
        );
    }

    #[test]
    fn the_page_names_every_link_in_order() {
        let chain: SharedChain = Arc::new(Mutex::new(Chain::new()));
        let resp = ask(chain, "/");
        for link in [
            "mqtt broker",
            "subscription",
            "frigate publisher",
            "detections",
            "slack",
            "attachment",
            "full frame",
        ] {
            assert!(resp.contains(link), "the page must name {link}");
        }
    }

    #[test]
    fn metrics_are_prometheus_text() {
        let chain: SharedChain = Arc::new(Mutex::new(Chain::new()));
        let resp = ask(chain, "/metrics");
        assert!(resp.contains("camera_feed_chain_ok 0"));
        assert!(resp.contains("# TYPE camera_feed_posts_total counter"));
        // The gauge an alert rules file uses. `chain_ok` is 0 for *idle* too, so a quiet building
        // would page; `broken_links` counts only links whose verdict is `broken`. A chain that has
        // observed nothing has the broker and Slack both broken — two, not zero.
        assert!(resp.contains("# TYPE camera_feed_broken_links gauge"));
        assert!(resp.contains("camera_feed_broken_links 2"));
    }
}
