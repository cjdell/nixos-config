//! The Servers tab's uptime channel: how long each box says it has been up,
//! read from the status-dashboard reply the verdict is already made from.
//!
//! There is no second dial and no second cadence: `servers.rs` asks each target's
//! `:8088/api/status` once, judges the verdict off the status line, and takes
//! `host.uptime` — that box's own `uptime -p` — from the head of the same body.
//! `status-dashboard` emits `host` first in its payload, so the uptime line is
//! inside the first few hundred bytes; the budget below is slack, not a scrape.
//!
//! What the column is, and what it is not: the box's **claim** about its own
//! runtime, printed beside the router's verdict rather than in place of it
//! (`docs/ups-and-fleet-shutdown.md` §8). A dial that did not answer has no body,
//! so those rows carry no uptime — inventing a zero for a refusal would be the
//! placeholder-MAC mistake one column over. Words that parse become seconds;
//! words that do not stay the box's own words, printed verbatim by the panel.

use common_json::quoted;

/// Body budget for the status dial. `host` is the first object in
/// `status-dashboard`'s payload, so the uptime line is inside the first few
/// hundred bytes; 8 KiB is slack, not a scrape — the verdict still comes from
/// the status line alone, exactly as it did when the dial threw the body away.
pub const BODY_BUDGET: usize = 8 * 1024;

/// Uptime as the box's own dashboard reported it: seconds when the
/// `up 3 days, 4 hours` line parses, and the box's words whether it parses or
/// not. Only present when the dial answered — the uptime is read from the
/// reply, and a refusal has nothing to read.
#[derive(Clone, Debug)]
pub struct UptimeInfo {
    pub secs: Option<i64>,
    pub text: Option<String>,
}

/// `uptime -p`'s words into seconds: "up 3 days, 4 hours, 12 minutes". A line
/// that does not parse stays the cell's raw text rather than becoming a
/// number — inventing a zero for an unparseable answer is the same class of
/// lie as a placeholder MAC.
fn parse_uptime(text: &str) -> Option<i64> {
    let body = text.trim();
    let body = body.strip_prefix("up").unwrap_or(body).trim();
    if body.is_empty() {
        return None;
    }
    let mut total: i64 = 0;
    for part in body.split(',') {
        let part = part.trim();
        let digits: String = part.chars().take_while(|c| c.is_ascii_digit()).collect();
        let n = digits.parse::<i64>().ok()?;
        // The word after the number, matched on its head: `day`/`days`,
        // `hour`/`hours`, `min`/`minute`/`minutes`, `sec`/`seconds`.
        let unit = part[digits.len()..].trim().to_ascii_lowercase();
        let mult = match unit {
            u if u.starts_with("day") => 86_400,
            u if u.starts_with("hour") => 3_600,
            u if u.starts_with("min") => 60,
            u if u.starts_with("sec") => 1,
            _ => return None,
        };
        total += n * mult;
    }
    Some(total)
}

/// The `host.uptime` string out of the dial's body — a quoted-JSON scan, the
/// same exactness habit `upsc`'s keys follow (§8), because the body is a
/// machine's, not a human's. A truncated read (the timeout's shape) simply
/// loses the closing quote and yields what arrived.
pub fn from(body: &[u8]) -> UptimeInfo {
    let text = String::from_utf8_lossy(body);
    let Some(i) = text.find("\"uptime\":\"") else {
        return UptimeInfo {
            secs: None,
            text: None,
        };
    };
    let after = &text[i + 10..];
    let end = after.find('"').unwrap_or(after.len());
    let uptime = &after[..end];
    UptimeInfo {
        secs: parse_uptime(uptime),
        text: Some(uptime.to_string()),
    }
}

/// The row's `uptime` cell, or `null` — the same shape rule as the status URL:
/// a null says "no dial answered", where `{}` would say "answered, nothing
/// there", and those are different facts.
pub fn row_json(u: &Option<UptimeInfo>) -> String {
    match u {
        Some(u) => format!(
            "{{\"secs\":{},\"text\":{}}}",
            u.secs
                .map(|v| v.to_string())
                .unwrap_or_else(|| "null".into()),
            u.text.as_deref().map(quoted).unwrap_or_else(|| "null".into()),
        ),
        None => "null".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uptime_words_become_seconds_or_stay_words() {
        // The exact shapes `uptime -p` produces on the fleet, and the shapes it
        // cannot produce: an unparseable line is kept as text by the cell and
        // never turns into a number.
        assert_eq!(parse_uptime("up 3 days, 4 hours, 12 minutes"), Some(274_320));
        assert_eq!(parse_uptime("up 1 day, 1 hour"), Some(90_000));
        assert_eq!(parse_uptime("up 5 minutes"), Some(300));
        assert_eq!(parse_uptime("up 1 minute"), Some(60));
        assert_eq!(parse_uptime("up"), None);
        assert_eq!(parse_uptime(""), None);
        assert_eq!(parse_uptime("nonsense 12 days"), None);
    }

    #[test]
    fn the_uptime_is_read_from_the_dashboard_reply_it_carries() {
        // The payload shape `status-dashboard`'s `status_payload` actually emits,
        // host first. A body with no such key (a different service on :8088, an
        // empty answer) yields no uptime rather than a zero.
        let body = br#"{"host":{"hostname":"services1","uptime":"up 3 days, 4 hours","load":"0.1, 0.2, 0.3"},"nas":{"ip":"10.3.1.6","reachable":false},"summary":{"good":14},"groups":[],"failed":[],"now":1765432100}"#;
        let u = from(body);
        assert_eq!(u.secs, Some(273_600));
        assert_eq!(u.text.as_deref(), Some("up 3 days, 4 hours"));
        let none = from(b"{}");
        assert_eq!(none.secs, None);
        assert_eq!(none.text, None);
    }

    #[test]
    fn a_missing_cell_is_null_not_an_empty_object() {
        assert_eq!(row_json(&None), "null");
        assert!(row_json(&Some(UptimeInfo { secs: Some(60), text: Some("up 1 minute".into()) })).contains("\"secs\":60"));
    }
}
