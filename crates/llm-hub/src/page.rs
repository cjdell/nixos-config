//! The page.
//!
//! Plain HTML from `common-rs/web`'s reply plumbing, not a wasm bundle. The reason is
//! the content: every number here is already learned at run time, so there is nothing
//! for a client-side app to compute — a bundle would only add a build step between a
//! person and the answer to "how much context does this card take?". The layout still
//! follows `crates/network-status`'s discipline (a card per endpoint, each fact with
//! the field it came from underneath in smaller type) because that is what lets a
//! reader distrust a single number without leaving the page.
//!
//! Ages are rendered from the snapshot's own `generated_unix` rather than the wall
//! clock. A page that said "10 min ago" against a clock of its own would have to be
//! reloaded to stay honest, and a snapshot a poller read an hour later is not
//! describing the same fleet.

use common_llm::Model;
use crate::plan::Row;
use crate::snapshot::Card;
use crate::snapshot::Hub;

/// Escape what the engines said. Model ids and template markers come off a network
/// socket, and this page is served to people.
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

/// "10 min", "1 h 20 min", "just now". Kept here rather than in `main` so the page's
/// only clock is the one in the file it is rendering — and so the journal line
/// `--probe` prints ages a carried answer the same way the page does (two formatters
/// would be two ways to describe one age, which is the drift this whole crate avoids).
pub(crate) fn ago(unix: u64, now: u64) -> String {
    if unix > now {
        return "just now".to_string();
    }
    let secs = now - unix;
    if secs < 60 {
        return "just now".to_string();
    }
    let m = secs / 60;
    if m < 60 {
        return format!("{m} min");
    }
    format!("{} h {} min", m / 60, m % 60)
}

/// 262144 → "262,144". A context window is the one number on the page a person
/// compares, and comparing 262144 against 131072 works; against 2621440 it does not.
fn group(n: u64) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    out
}

/// One fact and the authority it came from, as one row: the value, then the field it
/// was read out of (`v1/models meta.n_ctx`, `/props default_generation_settings.n_ctx`,
/// …). The `src` span is dimmed by CSS rather than hidden — the number is what a person
/// scans for, and the sentence that keeps it honest must not compete with it.
fn row(label: &str, value: &str, source: &str) -> String {
    format!(
        "<p class=row><span class=k>{}</span><span class=v>{}</span><span class=src>{}</span></p>\n",
        esc(label),
        esc(value),
        esc(source),
    )
}

fn yes_no(v: Option<bool>) -> &'static str {
    match v {
        None => "not reported",
        Some(true) => "yes",
        Some(false) => "no",
    }
}

// A three-valued field stays three-valued on the page: `loaded` from an Ollama-style
// list means *unknown*, and printing `no` would claim an engine is not running on the
// evidence that it failed to say. Same rule the state file follows.
fn load_state(v: Option<bool>) -> &'static str {
    match v {
        None => "unknown",
        Some(true) => "loaded",
        Some(false) => "not loaded",
    }
}

fn model_block(m: &Model) -> String {
    let ctx = match m.context_window {
        Some(v) => group(v),
        None => "not reported".to_string(),
    };
    let inp = if m.input.is_empty() {
        "not reported".to_string()
    } else {
        m.input.join(", ")
    };
    let mut out = format!("<h3>{}</h3>\n", esc(&m.id));
    out.push_str(&row("max context", &ctx, &m.ctx_source));
    out.push_str(&row("input", &inp, &m.input_source));
    out.push_str(&row("reasoning", yes_no(m.reasoning), &m.reasoning_source));
    out.push_str(&row("state", load_state(m.loaded), "v1/models status.value"));
    out
}

/// The endpoint's own evidence, *above* its models: which two URLs were asked, what
/// each answered, what the failure said, and when. This is the part of a card that
/// stays true while an engine is down, which is why it is not a footer.
fn card_head(c: &Card, now: u64) -> String {
    let mut out = format!("<h2>{}</h2>\n", esc(&c.name));
    if !c.note.is_empty() {
        out.push_str(&format!("<p class=muted>{}</p>\n", esc(&c.note)));
    }
    out.push_str(&format!(
        "<p class=src>dial <a href=\"{}\">{}</a> · GET {} → HTTP {} · GET {} → HTTP {} · asked {}</p>\n",
        esc(&c.base_url),
        esc(&c.base_url),
        esc(&c.models_url),
        esc(&c.models_http),
        esc(&c.props_url),
        esc(&c.props_http),
        esc(&ago(c.asked_unix, now)),
    ));
    if let Some(ref e) = c.error {
        out.push_str(&format!("<p class=err>this ask: {}</p>\n", esc(e)));
    }
    if let Some(k) = c.kept_since_unix {
        out.push_str(&format!(
            "<p class=err>models below are from {} — this ask returned no model list, and an \
             empty page is not the truth about an engine that is loading.</p>\n",
            esc(&ago(k, now)),
        ));
    }
    out
}

/// One cell: the value, and underneath it the field or the document it came from. Same
/// discipline as `row()` — a number on this page is only as good as the sentence saying
/// where it was read, and in a table that sentence has to travel with the number.
fn cell(value: &str, source: &str) -> String {
    if source.is_empty() {
        format!("<td>{}</td>", esc(value))
    } else {
        format!("<td>{}<small>{}</small></td>", esc(value), esc(source))
    }
}

/// One decimal. A throughput measured to 32.55 is no more useful than 32.6, and a column
/// whose widths vary with the number of digits is a column nobody can compare.
fn rate(v: f64) -> String {
    format!("{v:.1}")
}

/// One decimal for a duration in seconds too, so "1,576 out in 64.5 s" reads the same way
/// the rate does and the cell's arithmetic is checkable at a glance.
fn round1(v: f64) -> String {
    format!("{v:.1}")
}

/// The throughput cell. The engine's own measurement of the last turn it served is the
/// first line, because it is the only one that is a fact about *this* card today; the row's
/// declared estimate is the second, because it is what a cold pack on a switchable box is
/// expected to do. Both appear when both exist: they answer different questions.
fn speed_cell(r: &Row, now: u64) -> String {
    let declared = r.combo.speed.clone();
    let declared_src = if r.combo.speed_source.is_empty() {
        "declared in common/llm-plans.nix".to_string()
    } else {
        format!("declared estimate: {}", r.combo.speed_source)
    };
    match &r.live_speed {
        Some(sp) => {
            let mut bits: Vec<String> = Vec::new();
            // The rate and the turn it came from are one cell: "24.4 tok/s decode (1,576 out
            // in 64.5 s)" is arithmetic a reader can check, and a bare number is not.
            if let Some(v) = sp.decode_tok_s {
                bits.push(format!("{} tok/s decode", rate(v)));
            }
            if let Some(v) = sp.prefill_tok_s {
                bits.push(format!(
                    "{} tok/s prefill of the {} tokens read",
                    rate(v),
                    group(sp.prompt_read.unwrap_or(0))
                ));
            }
            // The shape of the turn travels with the rate, and it is the *read* tokens, not the
            // prompt length: a Home Assistant turn whose 45,247-token prompt had 844 tokens
            // new is KV reuse, and printing the prompt length beside a rate over the read
            // tokens is a cell that contradicts itself (measured 2026-12-12).
            let value = if bits.is_empty() {
                "the engine answered /metrics with no turns".to_string()
            } else {
                let mut shape: Vec<String> = Vec::new();
                if let Some(out) = sp.output_tokens {
                    match sp.decode_ms {
                        Some(ms) if ms > 0.0 => {
                            shape.push(format!("{} out in {} s", group(out), round1(ms / 1000.0)))
                        }
                        _ => shape.push(format!("{} out", group(out))),
                    }
                }
                if let Some(total) = sp.prompt_tokens {
                    match (sp.prompt_read, sp.reused) {
                        (Some(read), Some(reused)) => shape.push(format!(
                            "{} prompt tokens in, {} read, {} reused",
                            group(total), group(read), group(reused)
                        )),
                        (Some(read), None) => shape.push(format!(
                            "{} prompt tokens in, {} read", group(total), group(read)
                        )),
                        _ => shape.push(format!("{} in", group(total))),
                    }
                }
                if sp.prefill_tok_s.is_none() {
                    if let Some(read) = sp.prompt_read {
                        if read < common_llm::MIN_PREFILL_TOKENS {
                            shape.push(format!(
                                "prefill needs at least {} tokens read, this turn read {}",
                                common_llm::MIN_PREFILL_TOKENS, group(read)
                            ));
                        }
                    }
                }
                if shape.is_empty() {
                    bits.join(" · ")
                } else {
                    format!("{} ({})", bits.join(" · "), shape.join("; "))
                }
            };
            let mut src = if sp.measured_unix == 0 {
                format!("engine's own {}", sp.source)
            } else {
                format!("engine's own {}, turn {} ago", sp.source, ago(sp.measured_unix, now))
            };
            if !declared.is_empty() {
                src.push_str(&format!("; {declared}"));
            }
            cell(&value, &src)
        }
        None if !declared.is_empty() => cell(&declared, &declared_src),
        None => cell("no turn measured yet", ""),
    }
}

/// What it costs to put this pack on the card. Declared, and declared in the plan table
/// for the reason `common/llm-plans.nix`'s header gives: the cost of a switch is known
/// before anyone runs it, and no engine reports it afterwards.
fn switch_cell(r: &Row) -> String {
    if !r.combo.switchable {
        return cell("not switchable", "this box has one pack");
    }
    if r.combo.load_ms == 0 {
        return cell("switchable", "no measured cold load");
    }
    cell(
        &format!("{} s to cold-load", r.combo.load_ms / 1000),
        "measured cold load, common/llm-plans.nix",
    )
}

/// The menu as a table: one row per id this router will serve, with the window, the size
/// and the throughput side by side, so choosing between two cards is a comparison rather
/// than a visit to three boxes.
fn menu_table(rows: &[Row], now: u64) -> String {
    let mut out = String::new();
    out.push_str("<section class=menu>\n<h2>The menu</h2>\n");
    if rows.is_empty() {
        out.push_str("<p class=err>No menu rows: this hub is serving the page without a plan ");
        out.push_str("file, so there is nothing routable to list. The cards below are what the ");
        out.push_str("endpoints answered, and none of them is a model this router will serve.</p>\n");
        out.push_str("</section>\n");
        return out;
    }
    out.push_str("<p class=src>Ask one of these ids at <code>/v1/chat/completions</code>. The window and the ");
    out.push_str("measured rate are asked of the engine on the same pass as the cards below; the parameter ");
    out.push_str("count and the switch cost are declared in <code>common/llm-plans.nix</code>, and every cell ");
    out.push_str("names which of the two it is.</p>\n");
    out.push_str("<table><thead><tr><th>dial this</th><th>on</th><th>state</th><th>context</th><th>size</th><th>speed</th><th>switch</th></tr></thead><tbody>\n");
    for r in rows {
        let (ctx, ctx_src) = match r.context_window {
            Some(v) => (group(v), r.context_source.clone()),
            None => ("not reported".to_string(), String::new()),
        };
        let size = if r.combo.params.is_empty() {
            "not declared".to_string()
        } else {
            r.combo.params.clone()
        };
        out.push_str("<tr>");
        out.push_str(&format!("<td class=id>{}</td>", esc(&r.combo.key)));
        out.push_str(&format!("<td>{}</td>", esc(&r.combo.title)));
        out.push_str(&cell(&r.state, ""));
        out.push_str(&cell(&ctx, &ctx_src));
        out.push_str(&cell(&size, "declared: common/llm-plans.nix"));
        out.push_str(&speed_cell(r, now));
        out.push_str(&switch_cell(r));
        out.push_str("</tr>\n");
    }
    out.push_str("</tbody></table>\n</section>\n");
    out
}

/// The whole page, from one snapshot.
pub fn render(hub: &Hub, rows: &[Row]) -> String {
    let now = hub.generated_unix;
    let mut out = String::new();
    out.push_str("<!doctype html>\n<html lang=en><head><meta charset=utf-8>");
    out.push_str("<title>Space LLMs</title><style>");
    out.push_str("body{font:15px/1.45 system-ui;max-width:58rem;margin:1rem auto;padding:0 1rem}");
    out.push_str("h1,h2,h3{font-weight:600;margin:1rem 0 .2rem}h3{font-size:15px}");
    out.push_str("section{border:1px solid #bbb;border-radius:6px;padding:.2rem .8rem .6rem;margin:.8rem 0}");
    out.push_str("p.row{margin:.15rem 0}span.k{display:inline-block;width:8.5rem;opacity:.65}");
    out.push_str("span.v{font-weight:600;font-variant-numeric:tabular-nums}");
    out.push_str("p.src{opacity:.6;font-size:13px}p.err{color:#b33;font-size:14px}");
    out.push_str("table{border-collapse:collapse;width:100%;font-size:14px}th,td{border:1px solid #ccc;padding:.3rem .5rem;vertical-align:top}th{background:#f4f4f4;text-align:left}td.id{font-family:monospace}td small{display:block;opacity:.6;font-size:12px}");
    out.push_str("a{color:#0645ad}</style></head><body>\n");
    out.push_str("<h1>Space LLMs</h1>\n");
    out.push_str("<p class=src>Every measured number here is read from the engine that serves it, at ");
    out.push_str("the time that card was asked, and the line under each one names the field it came out of. ");
    out.push_str("Two columns on this page are not measured: a model's parameter count and the cost of ");
    out.push_str("switching a card to it are facts no engine reports, so they are declared in ");
    out.push_str("<code>common/llm-plans.nix</code> and the cell names the document that measured them.</p>\n");
    out.push_str(&menu_table(rows, now));
    if hub.cards.is_empty() {
        // The one state that is not about any engine: this hub has never written a
        // state file, so every sentence below would be an invention. Say the fact and
        // the fix, rather than rendering an empty inventory that reads as an empty
        // fleet.
        out.push_str("<p class=err>Nothing here yet: <code>llm-hub --probe</code> has not ");
        out.push_str("written a state file on this box, so there is no answer to show — check ");
        out.push_str("<code>systemctl status llm-hub-probe.service</code>.</p>\n");
    }
    for c in hub.cards.iter() {
        out.push_str("<section>\n");
        out.push_str(&card_head(c, now));
        if c.models.is_empty() {
            out.push_str("<p class=muted>No model reported, and no earlier answer to carry over.</p>\n");
        }
        for m in c.models.iter() {
            out.push_str(&model_block(m));
        }
        out.push_str("</section>\n");
    }
    out.push_str("<p class=src><a href=/state>/state</a> is the same facts as JSON, with the ");
    out.push_str("same source fields — machine-readable by design, because a page a person ");
    out.push_str("reads and a file a check reads must not be able to disagree.</p>\n");
    out.push_str("</body></html>\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::snapshot::Card;
    use crate::snapshot::Hub;
    use common_llm::Model;

    fn card() -> Card {
        Card {
            id: "strata".to_string(),
            name: "services2 — RTX 3060".to_string(),
            note: "CUDA 13, qwen3.8 iq1_m".to_string(),
            base_url: "https://strata-services2.int.leighhack.org/v1".to_string(),
            models_url: "https://strata-services2.int.leighhack.org/v1/models".to_string(),
            props_url: "https://strata-services2.int.leighhack.org/props".to_string(),
            models_http: "502".to_string(),
            props_http: "200".to_string(),
            metrics_url: "https://x.int/metrics".to_string(),
            metrics_http: "200".to_string(),
            speed: None,
            error: Some("upstream refused".to_string()),
            asked_unix: 1000000600,
            kept_since_unix: Some(1000000000),
            models: vec![Model {
                id: "qwen3.8-flash-next-coder-iq1m".to_string(),
                context_window: Some(262144),
                ctx_source: "v1/models meta.n_ctx".to_string(),
                input: vec!["text".to_string(), "image".to_string()],
                input_source: "v1/models architecture.input_modalities".to_string(),
                reasoning: Some(true),
                reasoning_source: "/props chat_template <think>".to_string(),
                loaded: Some(true),
            }],
            context_memory: Vec::new(),
            reasoning_memory: Vec::new(),
        }
    }

    fn hub(c: Card) -> Hub {
        Hub { generated_unix: 1000000600, cards: vec![c] }
    }

    #[test]
    fn a_number_and_the_field_it_came_from_are_asserted_together() {
        // The two strings a reader needs together. A page that keeps the number and
        // drops the source is the hand-written config with extra steps; one that keeps
        // the source and drops the number answers nothing.
        let body = render(&hub(card()), &[]);
        assert!(body.contains("262,144"), "{body}");
        assert!(body.contains("v1/models meta.n_ctx"), "{body}");
        assert!(body.contains("architecture.input_modalities"), "{body}");
        assert!(body.contains("chat_template"), "{body}");
    }

    #[test]
    fn a_carried_answer_says_so_and_a_dead_endpoint_stays_visible() {
        // The case someone actually looks at, during an engine restart: both ages, and
        // the endpoint's evidence above the numbers rather than under them.
        let body = render(&hub(card()), &[]);
        assert!(body.contains("HTTP 502"), "{body}");
        assert!(body.contains("upstream refused"), "{body}");
        assert!(body.contains("models below are from 10 min"), "{body}");
    }

    #[test]
    fn an_unreported_field_says_not_reported_rather_than_a_blank() {
        // A blank beside "max context" reads as zero, and zero is a claim nobody made.
        let mut c = card();
        c.models[0].context_window = None;
        c.models[0].ctx_source = "not reported".to_string();
        c.models[0].loaded = None;
        let body = render(&hub(c), &[]);
        assert!(body.contains("not reported"), "{body}");
        assert!(body.contains("unknown"), "{body}");
    }

    #[test]
    fn an_empty_hub_says_the_probe_has_never_run() {
        // Distinguishable from "the fleet runs no models", which is what a bare page
        // would otherwise claim.
        let body = render(&Hub { generated_unix: 1000000600, cards: Vec::new() }, &[]);
        assert!(body.contains("has not written a state file"), "{body}");
    }

    #[test]
    fn html_from_an_engine_is_escaped() {
        let mut c = card();
        c.name = "services2 <script>alert(1)</script>".to_string();
        let body = render(&hub(c), &[]);
        assert!(!body.contains("<script>alert(1)"), "{body}");
        assert!(body.contains("&lt;script&gt;alert(1)"), "{body}");
    }

    #[test]
    fn two_cards_never_merge_on_their_model_id() {
        // Measured 2026-11-28: `strata` and `strata3` report the same model id at
        // different context windows, and that difference is the page's whole point.
        let mut a = card();
        a.id = "strata".to_string();
        a.name = "services2 — RTX 3060".to_string();
        a.models_http = "200".to_string();
        a.error = None;
        a.kept_since_unix = None;
        let mut b = card();
        b.id = "strata3".to_string();
        b.name = "services3 — GTX 1080 Ti".to_string();
        b.base_url = "https://strata-services3.int.leighhack.org/v1".to_string();
        b.models[0].context_window = Some(131072);
        b.models_http = "200".to_string();
        b.error = None;
        b.kept_since_unix = None;
        let body = render(&Hub { generated_unix: 1000000600, cards: vec![a, b] }, &[]);
        assert!(body.contains("262,144"), "{body}");
        assert!(body.contains("131,072"), "{body}");
    }

    fn menu_row(live: Option<common_llm::Speed>) -> Row {
        Row {
            combo: crate::plan::Combo {
                key: "services2/qwen3.8-flash-next-q2_0".to_string(),
                box_id: "services2".to_string(),
                card: String::new(),
                addr: "10.3.1.21".to_string(),
                pack: "qwen3.8-flash-next-q2_0".to_string(),
                model_id: String::new(),
                title: "Qwen3.8-Flash-Next (Q2_0, 180B) on the RTX 3060".to_string(),
                note: String::new(),
                via: "strata-services2.int.leighhack.org".to_string(),
                switchable: true,
                load_ms: 240000,
                params: "180B params, 61.9 GiB of pack at 2-bit".to_string(),
                speed: "21-30 tok/s decode, warm".to_string(),
                speed_source: "machines/services2/STRATA.md, measured 2026-12-10".to_string(),
            },
            state: "loaded".to_string(),
            context_window: Some(262144),
            context_source: "v1/models meta.n_ctx".to_string(),
            context_asked_unix: None,
            input: Vec::new(),
            reasoning: None,
            reasoning_source: String::new(),
            asked_unix: Some(1000000600),
            node_state: None,
            live_speed: live,
            live_speed_asked_unix: Some(1000000600),
        }
    }

    #[test]
    fn the_menu_carries_the_id_the_window_the_size_and_both_speeds() {
        let live = common_llm::Speed {
            decode_tok_s: Some(32.5),
            prefill_tok_s: Some(305.0),
            prompt_tokens: Some(169182),
            prompt_read: Some(169182),
            reused: Some(0),
            prompt_ms: Some(554.9),
            decode_ms: Some(4123.0),
            output_tokens: Some(134),
            duration_s: Some(11.2),
            source: "GET /metrics requests[-1]: decode_tok_s, and prompt_read/prompt_ms for prefill".to_string(),
            measured_unix: 1000000300,
        };
        let body = render(&Hub { generated_unix: 1000000600, cards: Vec::new() }, &[menu_row(Some(live))]);
        // The id a client has to type, the window, the size, and *both* throughput claims:
        // the engine's own measurement of the turn it served, and the row's declared
        // expectation. A table without the source line is a second list nobody can distrust.
        assert!(body.contains("services2/qwen3.8-flash-next-q2_0"), "{body}");
        assert!(body.contains("262,144"), "{body}");
        assert!(body.contains("180B params, 61.9 GiB of pack at 2-bit"), "{body}");
        assert!(body.contains("32.5 tok/s decode"), "{body}");
        assert!(body.contains("305.0 tok/s prefill"), "{body}");
        assert!(body.contains("engine's own GET /metrics"), "{body}");
        assert!(body.contains("21-30 tok/s decode, warm"), "{body}");
        assert!(body.contains("240 s to cold-load"), "{body}");
    }

    #[test]
    fn a_menu_with_no_rows_says_nothing_is_routable_rather_than_printing_an_empty_table() {
        // A hub serving the page without --plans has no menu at all. An empty table reads
        // as "this fleet has no models", which is the false statement this whole crate is
        // built to avoid.
        let body = render(&Hub { generated_unix: 1000000600, cards: Vec::new() }, &[]);
        assert!(body.contains("The menu"), "{body}");
        assert!(body.contains("without a plan file"), "{body}");
    }

    #[test]
    fn a_card_that_has_served_nothing_shows_the_estimate_and_not_a_zero() {
        let body = render(&Hub { generated_unix: 1000000600, cards: Vec::new() }, &[menu_row(None)]);
        assert!(body.contains("21-30 tok/s decode, warm"), "{body}");
        assert!(body.contains("declared estimate: machines/services2/STRATA.md"), "{body}");
        assert!(!body.contains("0.0 tok/s"), "never invent a rate the engine did not report");
    }

    #[test]
    fn a_measured_rate_carries_the_shape_of_the_turn_it_came_from() {
        let live = common_llm::Speed {
            decode_tok_s: Some(19.3),
            prefill_tok_s: None,
            prompt_tokens: Some(65),
            prompt_read: Some(65),
            reused: Some(0),
            prompt_ms: Some(3888.0),
            decode_ms: Some(2073.0),
            output_tokens: Some(40),
            duration_s: Some(5.9),
            source: "GET /metrics requests[-1]: decode_tok_s, and prompt_read/prompt_ms for prefill".to_string(),
            measured_unix: 1000000300,
        };
        let body = render(&Hub { generated_unix: 1000000600, cards: Vec::new() }, &[menu_row(Some(live))]);
        // The turn's shape is printed with the rate, and the missing prefill is *said* to be
        // missing rather than silently dropped: 65 tokens read is the engine's fixed cost,
        // not a rate, and a cell that quietly omits it looks like a card nobody measured.
        assert!(body.contains("19.3 tok/s decode"), "{body}");
        assert!(body.contains("40 out in 2.1 s"), "{body}");
        assert!(body.contains("65 prompt tokens in, 65 read"), "{body}");
        assert!(body.contains("prefill needs at least 200 tokens read"), "{body}");
    }

    #[test]
    fn a_reused_prompt_is_printed_as_reuse_beside_the_rate_it_came_from() {
        let live = common_llm::Speed {
            decode_tok_s: Some(24.4),
            prefill_tok_s: Some(86.1),
            prompt_tokens: Some(45247),
            prompt_read: Some(844),
            reused: Some(44403),
            prompt_ms: Some(9805.0),
            decode_ms: Some(64503.7),
            output_tokens: Some(1576),
            duration_s: Some(66.3),
            source: "GET /metrics requests[-1]: decode_tok_s, and prompt_read/prompt_ms for prefill".to_string(),
            measured_unix: 1000000300,
        };
        let body = render(&Hub { generated_unix: 1000000600, cards: Vec::new() }, &[menu_row(Some(live))]);
        assert!(body.contains("24.4 tok/s decode"), "{body}");
        assert!(body.contains("86.1 tok/s prefill of the 844 tokens read"), "{body}");
        assert!(body.contains("45,247 prompt tokens in, 844 read, 44,403 reused"), "{body}");
        assert!(body.contains("1,576 out in 64.5 s"), "{body}");
    }
}
