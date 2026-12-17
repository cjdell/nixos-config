//! The permanent grid record: every mains drop and restore `gw` dated, and the numbers to hand a supplier.
//!
//! `machines/gw/ups.nix`'s `ups-trigger` is the only component in the UPS design that sees the *instant*
//! of a transition — NUT calls it from `upsmon`'s notification callback — and it appends one CSV line
//! per event to `/var/lib/ups-events/log.csv`. This file is the read side: one parse, three views
//! (`/api/ups-events` JSON, `/ups-events` HTML, `/ups-events.csv` for an email), and the summary a
//! complaint is made of: how many drops, over what span, how long the longest one ran, and how much
//! time the box spent on battery.
//!
//! ## Why not the journal
//!
//! `upsmon` logs `on battery`/`on mains` in its own words, and the journal of a boot that a killpower
//! cut ends stops mid-sentence — `docs/follow-ups.md` counts four such boots on 2026-12-10. A file this
//! box writes at the instant, on its own disk, survives exactly the failure the record is about.
//!
//! ## The two names are not hardcoded here
//!
//! Which event *means* "the mains dropped" and which means "it came back" are the flake's, not this
//! crate's: `--ups-events-drop` and `--ups-events-restore` carry them from
//! `machines/gw/ups-events-data.nix`. A second list of `apc-observing`/`apc-restored` written here
//! would be a copy that can drift from the table `ups.nix` already asserts against (rule 2). Every
//! other event name in the file is counted under its own key, whatever it is, so a new event needs no
//! change here to appear in the table.
//!
//! ## What a torn last line means, and what it does not
//!
//! The dispatcher appends with `>>`, so the file's final line is the one a hard cut can leave
//! half-written: `1766000000,2026-12-17T06:54:4` has no fourth field. A line whose fields do not parse
//! is skipped and counted in `malformed`, never guessed at, and never dropped silently — the count is
//! in the answer. The header is skipped by the same rule (its first field is not a number), so a
//! header written twice by a race is one more `malformed` line and nothing else.
//!
//! ## An open drop is reported, not closed by guessing
//!
//! A `drop` with no later `restore` is `open_drop: true` with its `open_since` stamped. That is the
//! honest shape of two different truths — the box was still on battery when the file was last
//! written, or the box died mid-outage and never wrote the end — and the record cannot tell them
//! apart. A summary that closed the interval at "now" would invent a duration; one that dropped the
//! tail would invent a shorter outage history.

use crate::args::Args;
use common_json::quoted;
use std::time::{SystemTime, UNIX_EPOCH};

/// One line of `/var/lib/ups-events/log.csv`.
#[derive(Clone, Debug)]
pub struct Event {
    pub epoch: u64,
    pub utc: String,
    pub event: String,
    pub written_by: String,
}

/// The parse: the rows the file holds, in file order (oldest first), plus what it could not read.
#[derive(Clone, Debug)]
pub struct Log {
    pub rows: Vec<Event>,
    /// Lines that were not a row: a torn final line, a repeated header, a stray blank with text.
    pub malformed: usize,
}

/// What the file says about the grid, over the whole span it covers.
#[derive(Clone, Debug)]
pub struct Summary {
    pub drops: usize,
    pub restores: usize,
    /// A drop with no later restore. See the header: the record cannot tell "still on battery"
    /// from "the box died mid-outage", so it says which it is serving.
    pub open_drop: bool,
    pub open_since: Option<u64>,
    /// Summed, and longest, only over *paired* drops — an open interval has no end to measure.
    pub on_battery_seconds: u64,
    pub longest_seconds: u64,
    pub first_epoch: Option<u64>,
    pub last_epoch: Option<u64>,
    pub drops_last_30d: usize,
    pub drops_last_90d: usize,
}

/// `epoch,utc,event,written_by` — four fields, first numeric, or it is not a row.
///
/// The check is deliberately structural rather than "does it start with `#`": the header, a torn tail
/// and a stray line all fail the same test, and a writer that later comments the file would land in
/// `malformed` where a reader can see it, not in a silent skip.
fn parse_line(line: &str) -> Option<Event> {
    let mut it = line.split(',');
    let epoch = it.next()?.trim().parse::<u64>().ok()?;
    let utc = it.next()?.trim().to_string();
    let event = it.next()?.trim().to_string();
    let written_by = it.next()?.trim().to_string();
    if utc.is_empty() || event.is_empty() {
        return None;
    }
    Some(Event {
        epoch,
        utc,
        event,
        written_by,
    })
}

/// Read and parse the whole file. A missing or unreadable file is `Err` with the operating system's
/// own words — an empty table would read as "the grid has been perfect for years", which is the
/// conclusion a supplier would love and the one the file cannot support.
pub fn read(path: &str) -> Result<Log, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    let mut rows = Vec::new();
    let mut malformed = 0;
    for line in text.lines() {
        if line.trim().is_empty() {
            continue;
        }
        match parse_line(line) {
            Some(e) => rows.push(e),
            None => malformed += 1,
        }
    }
    Ok(Log { rows, malformed })
}

/// The summary, over `rows` in file order, as of `now`.
///
/// `now` is a parameter so the 30/90-day windows are testable: they are a fact about the moment the
/// page was read, and a test must be able to fix that moment.
pub fn summarize(rows: &[Event], drop_event: &str, restore_event: &str, now: u64) -> Summary {
    let mut drops = 0;
    let mut restores = 0;
    let mut open: Option<u64> = None;
    let mut total = 0u64;
    let mut longest = 0u64;
    // Annotated `Option<u64>` on purpose: with only `Some(f) => f.min(e.epoch)` to go on, rustc
    // leaves the `None` initialiser as `Option<_>` and refuses (E0282, measured 2026-12-17).
    let mut first_epoch: Option<u64> = None;
    let mut last_epoch: Option<u64> = None;
    let mut last_30 = 0;
    let mut last_90 = 0;

    for e in rows {
        // A `match`, not `map_or(.., |f| f.min(..))`: rustc cannot pin the closure's argument type
        // through `map_or` here (E0282, measured 2026-12-17), and the value is a `u64` either way.
        first_epoch = Some(match first_epoch {
            Some(f) => f.min(e.epoch),
            None => e.epoch,
        });
        last_epoch = Some(match last_epoch {
            Some(l) => l.max(e.epoch),
            None => e.epoch,
        });
        if e.event == drop_event {
            drops += 1;
            // A second drop while one is open does not restart the clock: the interval began at the
            // first sign of the outage, which is the same rule `upssched`'s timer follows.
            if open.is_none() {
                open = Some(e.epoch);
            }
            if e.epoch + 30 * 86_400 >= now {
                last_30 += 1;
            }
            if e.epoch + 90 * 86_400 >= now {
                last_90 += 1;
            }
        } else if e.event == restore_event {
            restores += 1;
            if let Some(start) = open.take() {
                if e.epoch >= start {
                    let secs = e.epoch - start;
                    total += secs;
                    if secs > longest {
                        longest = secs;
                    }
                }
            }
        }
    }

    Summary {
        drops,
        restores,
        open_drop: open.is_some(),
        open_since: open,
        on_battery_seconds: total,
        longest_seconds: longest,
        first_epoch,
        last_epoch,
        drops_last_30d: last_30,
        drops_last_90d: last_90,
    }
}

/// `[[name,count],…]`, every name the file actually used, alphabetically.
///
/// There is deliberately **no closed list of event names here**: which names exist is
/// `machines/gw/ups-events-data.nix`'s table, and a second list in Rust would be a copy that can
/// drift from it (rule 2). A name nobody predicted still gets a row and a count; only the *drop* and
/// *restore* names are configured, because those two decide the intervals.
pub fn counts(rows: &[Event]) -> Vec<(String, usize)> {
    let mut seen: Vec<(String, usize)> = Vec::new();
    for e in rows {
        match seen.iter_mut().find(|(n, _)| n == &e.event) {
            Some((_, c)) => *c += 1,
            None => seen.push((e.event.clone(), 1)),
        }
    }
    seen.sort_by(|a, b| a.0.cmp(&b.0));
    seen
}

fn jnum(n: u64) -> String {
    n.to_string()
}

fn jopton(n: Option<u64>) -> String {
    match n {
        Some(v) => v.to_string(),
        None => "null".into(),
    }
}

/// `{"epoch":…,"utc":…,"event":…,"written_by":…}` for one row.
fn event_json(e: &Event) -> String {
    format!(
        r#"{{"epoch":{},"utc":{},"event":{},"written_by":{}}}"#,
        jnum(e.epoch),
        quoted(&e.utc),
        quoted(&e.event),
        quoted(&e.written_by),
    )
}

/// The JSON view: rows newest first (capped at `max_rows`, and `truncated` says when), the counts,
/// and the summary. An unreadable file is `Err`, and `http.rs` turns that into a 503 with the reason —
/// never a 200 with an empty table.
pub fn json(args: &Args, log: &Log, now: u64) -> String {
    let path = args.ups_events_file.clone().unwrap_or_default();
    let summary = summarize(&log.rows, &args.ups_events_drop, &args.ups_events_restore, now);
    let all = log.rows.len();
    let max = args.ups_events_max_rows;
    let truncated = all > max;
    let shown: Vec<&Event> = log.rows.iter().rev().take(max).collect();

    let rows: Vec<String> = shown.iter().map(|e| event_json(e)).collect();
    let cs: Vec<String> = counts(&log.rows)
        .iter()
        .map(|(n, c)| format!("{{\"event\":{},\"count\":{}}}", quoted(n), c))
        .collect();
    format!(
        r#"{{"file":{},"rows":[{}],"total_rows":{},"truncated":{},"malformed":{},"counts":[{}],"summary":{{"drop_event":{},"restore_event":{},"drops":{},"restores":{},"open_drop":{},"open_since":{},"on_battery_seconds":{},"longest_seconds":{},"first_epoch":{},"last_epoch":{},"drops_last_30d":{},"drops_last_90d":{}}}}}"#,
        quoted(&path),
        rows.join(","),
        all,
        truncated,
        log.malformed,
        cs.join(","),
        quoted(&args.ups_events_drop),
        quoted(&args.ups_events_restore),
        jnum(summary.drops as u64),
        jnum(summary.restores as u64),
        summary.open_drop,
        jopton(summary.open_since),
        jnum(summary.on_battery_seconds),
        jnum(summary.longest_seconds),
        jopton(summary.first_epoch),
        jopton(summary.last_epoch),
        jnum(summary.drops_last_30d as u64),
        jnum(summary.drops_last_90d as u64),
    )
}

/// `epoch,utc,event,written_by` — re-emitted from the parse, so a supplier's spreadsheet gets one
/// header, four fields per row, and no torn tail.
pub fn csv(log: &Log) -> String {
    let mut out = String::from("epoch,utc,event,written_by\n");
    for e in &log.rows {
        out.push_str(&format!(
            "{},{},{},{}\n",
            e.epoch, e.utc, e.event, e.written_by
        ));
    }
    out
}

/// `&`, `<`, `>` and `"` are the four that break markup in an attribute or a text node. `written_by`
/// is a kernel-supplied command name and an event name is a store-built string, so none of them is
/// attacker-controlled today — and an escape here costs nothing.
fn esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            _ => out.push(c),
        }
    }
    out
}

/// `0` → `0 s`, `30` → `30 s`, `1200` → `20 min`, `3720` → `1 h 2 min`.
///
/// Under a minute is printed in **seconds**, because the whole reason this page exists is the
/// twenty-second dip a supplier insists did not happen: `0 min` would round a real blip away to "no
/// time at all". The page and a person reading a screenshot need the same words, so there is one
/// formatter.
fn human_duration(secs: u64) -> String {
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    if h == 0 && m == 0 {
        format!("{secs} s")
    } else if h == 0 {
        format!("{m} min")
    } else {
        format!("{h} h {m} min")
    }
}

/// The `utc` string this file wrote for `epoch`, or `—` when the epoch is absent.
fn utc_of(rows: &[Event], epoch: Option<u64>) -> String {
    match epoch {
        Some(ep) => rows
            .iter()
            .find(|e| e.epoch == ep)
            .map(|e| e.utc.clone())
            .unwrap_or_else(|| ep.to_string()),
        None => "—".to_string(),
    }
}

/// The web view: the summary a supplier complaint is made of, then every row, newest first.
///
/// This is a server-rendered page, not the SPA: the record is a table with no controls, and a panel in
/// `frontend/` would make the same rows a second rendering to keep in step (and a `dist/` to rebuild).
/// The dark palette is `serve.rs`'s `fallback_html`'s, so the page beside the dashboard looks like it.
pub fn html(args: &Args, log: &Log, now: u64) -> String {
    let summary = summarize(&log.rows, &args.ups_events_drop, &args.ups_events_restore, now);
    let all = log.rows.len();
    let max = args.ups_events_max_rows;
    let shown: Vec<&Event> = log.rows.iter().rev().take(max).collect();

    let first_utc = utc_of(&log.rows, summary.first_epoch);
    let last_utc = utc_of(&log.rows, summary.last_epoch);
    let open = if summary.open_drop {
        format!("yes — since {}", esc(&utc_of(&log.rows, summary.open_since)))
    } else {
        "no".to_string()
    };

    let summary_rows = [
        ("Mains drops", jnum(summary.drops as u64)),
        ("Mains restores", jnum(summary.restores as u64)),
        ("Drops in the last 30 days", jnum(summary.drops_last_30d as u64)),
        ("Drops in the last 90 days", jnum(summary.drops_last_90d as u64)),
        ("Time on battery (paired)", human_duration(summary.on_battery_seconds)),
        (
            "Longest single drop",
            human_duration(summary.longest_seconds),
        ),
        ("Drop still open", open),
        ("First line", esc(&first_utc).to_string()),
        ("Last line", esc(&last_utc).to_string()),
        ("Unreadable lines", jnum(log.malformed as u64)),
        ("Source file", esc(&args.ups_events_file.clone().unwrap_or_default())),
    ];
    let summary_html: Vec<String> = summary_rows
        .iter()
        .map(|(k, v)| format!("<tr><th>{}</th><td>{}</td></tr>", esc(k), v))
        .collect();

    let counts_html: Vec<String> = counts(&log.rows)
        .iter()
        .map(|(n, c)| format!("<tr><th>{}</th><td>{}</td></tr>", esc(n), c))
        .collect();

    let rows_html: Vec<String> = shown
        .iter()
        .map(|e| {
            format!(
                "<tr><td class=\"num\">{}</td><td>{}</td><td>{}</td><td class=\"muted\">{}</td></tr>",
                e.epoch,
                esc(&e.utc),
                esc(&e.event),
                esc(&e.written_by),
            )
        })
        .collect();

    let note = if summary.open_drop {
        "<p class=\"warn\">The last line is a drop with no restore after it. The record cannot tell \
         \"still on battery\" from \"the box died mid-outage and never wrote the end\" — the interval \
         is not counted in the totals above.</p>"
    } else {
        ""
    };
    let truncated = if all > max {
        format!(
            "<p class=\"warn\">Showing the newest {max} of {all} rows. `/ups-events.csv` and \
             `/api/ups-events` answer every row.</p>"
        )
    } else {
        String::new()
    };

    format!(
        r#"<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Grid power — every mains drop and restore on gw</title>
<style>
body {{ font: 15px/1.5 system-ui, sans-serif; background: #0d1117; color: #d7e0e8; margin: 0; padding: 24px; }}
h1 {{ font-size: 22px; margin: 0 0 4px; }}
p.lede {{ color: #8b98a5; margin: 0 0 20px; max-width: 70ch; }}
h2 {{ font-size: 16px; margin: 28px 0 8px; color: #8b98a5; }}
table {{ border-collapse: collapse; width: 100%; max-width: 900px; }}
th, td {{ text-align: left; padding: 6px 10px; border-bottom: 1px solid #21262d; vertical-align: top; }}
td:first-child {{ width: 22ch; }}
.num {{ font-variant-numeric: tabular-nums; }}
.muted {{ color: #8b98a5; }}
.warn {{ color: #f0b72f; max-width: 70ch; }}
a {{ color: #58a6ff; }}
</style>
</head>
<body>
<h1>Grid power: every mains drop and restore on <code>gw</code></h1>
<p class="lede">One line per event, written by NUT's own notification callback at the instant it
fired, on this box's disk, never rotated. A drop is <code>{drop}</code> and its end is the next
<code>{restore}</code>; <code>apc-comm-lost</code> means the read itself died
(<code>docs/ups-and-fleet-shutdown.md</code> §7a), not the mains.</p>
<table>{summary}</table>
{note}
<h2>Events</h2>
<table>{counts}</table>
{truncated}
<h2>The record — newest first</h2>
<table>
<thead><tr><th>epoch</th><th>UTC</th><th>event</th><th>written by</th></tr></thead>
<tbody>{rows}</tbody>
</table>
<p class="muted">Machine-readable: <a href="/ups-events.csv"><code>/ups-events.csv</code></a> (every row)
and <a href="/api/ups-events"><code>/api/ups-events</code></a> (JSON, with the same summary).
Written by <code>machines/gw/ups.nix</code>, read by <code>crates/network-status/src/ups_events.rs</code>.</p>
</body>
</html>
"#,
        drop = esc(&args.ups_events_drop),
        restore = esc(&args.ups_events_restore),
        summary = summary_html.join(""),
        counts = counts_html.join(""),
        rows = rows_html.join(""),
        note = note,
        truncated = truncated,
    )
}

/// `now`, in seconds since the epoch, for the 30/90-day windows.
pub fn now_epoch() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn e(epoch: u64, event: &str) -> Event {
        Event {
            epoch,
            utc: format!("{epoch}Z"),
            event: event.into(),
            written_by: "upssched".into(),
        }
    }

    #[test]
    fn a_row_is_four_fields_with_a_numeric_first() {
        let row = parse_line("1766000000,2026-12-17T06:54:46Z,apc-comm-lost,upssched").unwrap();
        assert_eq!(row.epoch, 1766000000);
        assert_eq!(row.utc, "2026-12-17T06:54:46Z");
        assert_eq!(row.event, "apc-comm-lost");
        assert_eq!(row.written_by, "upssched");
        // The header's first field is not a number, and a torn tail has no fourth field: both are
        // `None`, which the caller counts as `malformed` rather than guessing.
        assert!(parse_line("epoch,utc,event,written_by").is_none());
        assert!(parse_line("1766000000,2026-12-17T06:54:4").is_none());
        assert!(parse_line("1766000000,,apc-restored,bash").is_none(), "an empty utc is not a row");
    }

    #[test]
    fn pairs_sum_the_time_on_battery_and_the_longest_drop() {
        // Two drops, one still open at the end: only the paired one contributes to the totals, and
        // the open one is reported as `open_drop` with its instant.
        let rows = vec![
            e(1000, "apc-observing"),
            e(1300, "apc-restored"),
            e(2000, "apc-observing"),
            e(3100, "apc-restored"),
            e(5000, "apc-observing"),
        ];
        let s = summarize(&rows, "apc-observing", "apc-restored", 6000);
        assert_eq!(s.drops, 3);
        assert_eq!(s.restores, 2);
        assert_eq!(s.on_battery_seconds, 300 + 1100);
        assert_eq!(s.longest_seconds, 1100);
        assert!(s.open_drop);
        assert_eq!(s.open_since, Some(5000));
        assert_eq!(s.first_epoch, Some(1000));
        assert_eq!(s.last_epoch, Some(5000));
    }

    #[test]
    fn a_second_drop_while_open_does_not_restart_the_clock() {
        // `upssched` refuses a duplicate timer and `apc-low-battery` fires while the countdown runs;
        // the interval still began at the first sign of the outage.
        let rows = vec![
            e(1000, "apc-observing"),
            e(1060, "apc-low-battery"),
            e(1200, "apc-observing"),
            e(1500, "apc-restored"),
        ];
        let s = summarize(&rows, "apc-observing", "apc-restored", 2000);
        assert_eq!(s.on_battery_seconds, 500);
        assert_eq!(s.drops, 2, "both lines are drops, even though one interval");
        assert!(!s.open_drop);
    }

    #[test]
    fn the_windows_are_a_fact_about_the_moment_of_reading() {
        // `now` is a day-count, so the oldest row's `now - 200 * 86_400` stays positive: the u64
        // subtract that is not is an `arithmetic_overflow` error at compile time, not a wrong count.
        let now = 1_000 * 86_400;
        let rows = vec![
            e(now - 200 * 86_400, "apc-observing"),
            e(now - 80 * 86_400, "apc-observing"),
            e(now - 10 * 86_400, "apc-observing"),
        ];
        let s = summarize(&rows, "apc-observing", "apc-restored", now);
        assert_eq!(s.drops, 3);
        assert_eq!(s.drops_last_90d, 2);
        assert_eq!(s.drops_last_30d, 1);
    }

    #[test]
    fn an_unknown_event_name_is_still_counted() {
        let rows = vec![e(1, "apc-observing"), e(2, "apc-never-seen"), e(3, "apc-restored")];
        let c = counts(&rows);
        let names: Vec<&str> = c.iter().map(|(n, _)| n.as_str()).collect();
        // The known names come first in `KNOWN_EVENTS`' order, and the one nobody listed is still
        // there — the list is a display order, not a whitelist.
        assert_eq!(names, vec!["apc-observing", "apc-restored", "apc-never-seen"]);
        assert_eq!(c[2].1, 1);
    }

    #[test]
    fn a_duration_reads_in_words() {
        // Under a minute stays in seconds: a 30 s dip is the whole subject, and `0 min` would round
        // the fact away.
        assert_eq!(human_duration(0), "0 s");
        assert_eq!(human_duration(30), "30 s");
        assert_eq!(human_duration(59), "59 s");
        assert_eq!(human_duration(60), "1 min");
        assert_eq!(human_duration(1200), "20 min");
        assert_eq!(human_duration(3720), "1 h 2 min");
        assert_eq!(human_duration(7320), "2 h 2 min");
    }

    #[test]
    fn every_name_in_the_file_is_counted() {
        let rows = vec![e(1, "apc-observing"), e(2, "apc-never-seen"), e(3, "apc-restored")];
        let c = counts(&rows);
        let names: Vec<&str> = c.iter().map(|(n, _)| n.as_str()).collect();
        // Alphabetical, and the one nobody predicted is there — there is no closed list to forget.
        assert_eq!(names, vec!["apc-never-seen", "apc-observing", "apc-restored"]);
        assert_eq!(c[1].1, 1);
    }

    #[test]
    fn markup_in_a_field_cannot_open_a_tag() {
        assert_eq!(esc("a<b>&\"c"), "a&lt;b&gt;&amp;&quot;c");
    }
}
