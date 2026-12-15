//! camera-feed — Frigate detections in `#cameras`, with every link in the chain measured.
//!
//! Three verbs:
//!
//!   camera-feed run                  the feed itself: MQTT subscription, reconciliation pass, Slack posts, health page
//!   camera-feed probe --window 20    run the same chain for N seconds and print the verdict, exit 0/1
//!   camera-feed check                the links as JSON, without the HTTP server
//!
//! Why a separate service at all: the feed was a Home Assistant automation whose *image* came from
//! the Frigate integration's proxy view, and that integration stopped loading because
//! `hass-web-proxy-lib==0.0.8` could not be installed (PyPI and the wheels index both unreachable on
//! the 2026-12-12 14:11 restart). Every message after that had no picture, and nothing in the chain
//! reported it: the broker was up, the subscription existed, the bot could post, the channel was
//! empty. The trigger stays MQTT — Frigate already publishes to it and it is the right glue — but the
//! picture now comes from Frigate's own API and the post goes straight to Slack, so the number of
//! components that have to be simultaneously healthy for a picture to appear in the channel is one
//! smaller, and the remaining ones are all observable.
//!
//! `docs/camera-slack-feed.md` owns the reasoning and the measurements; `crates/camera-feed/README.md`
//! is the run book for this binary.

mod chain;
mod dedupe;
mod frigate;
mod health;
mod mqtt;
mod slack;

use chain::{Chain, SharedChain};
use dedupe::Deduper;
use common_service as svc;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

struct Cfg {
    broker: String,
    broker_port: u16,
    events_topic: String,
    availability_topic: String,
    canary_topic: String,
    canary_interval_s: u64,
    frigate: String,
    channel: String,
    channel_id: String,
    channel_id_file: String,
    cooldown_s: u64,
    reconcile_s: u64,
    grace_s: u64,
    max_image_bytes: usize,
    /// Whether to also fetch and attach the whole frame with the bounding box drawn on it. Off only
    /// if somebody wants the channel to carry the crop alone.
    full_frame: bool,
    bind: String,
    port: u16,
    window_s: u64,
}

fn parse(argv: &[String]) -> Cfg {
    Cfg {
        broker: svc::arg(argv, "--broker", Some("mqtt.int.leighhack.org")),
        broker_port: svc::arg(argv, "--broker-port", Some("1883"))
            .parse()
            .unwrap_or(1883),
        events_topic: svc::arg(argv, "--events-topic", Some("frigate/events")),
        availability_topic: svc::arg(argv, "--availability-topic", Some("frigate/available")),
        canary_topic: svc::arg(argv, "--canary-topic", Some("camera-feed/heartbeat")),
        canary_interval_s: svc::arg(argv, "--canary-interval", Some("30"))
            .parse()
            .unwrap_or(30),
        frigate: svc::arg(argv, "--frigate", Some("http://10.3.1.20:5000")),
        channel: svc::arg(argv, "--channel", Some("cameras")),
        channel_id: svc::arg(argv, "--channel-id", Some("")),
        channel_id_file: svc::arg(argv, "--channel-id-file", Some("")),
        cooldown_s: svc::arg(argv, "--cooldown", Some("120"))
            .parse()
            .unwrap_or(120),
        reconcile_s: svc::arg(argv, "--reconcile", Some("60"))
            .parse()
            .unwrap_or(60),
        grace_s: svc::arg(argv, "--grace", Some("300"))
            .parse()
            .unwrap_or(300),
        max_image_bytes: svc::arg(argv, "--max-image-bytes", Some("2000000"))
            .parse()
            .unwrap_or(2_000_000),
        // Read as a set of words rather than `str::parse`, so `1` (what Nix's `toString` used to
        // hand us) and a typo both land on the safe side: the full frame is wanted unless somebody
        // says otherwise in a way this understands.
        full_frame: matches!(
            svc::arg(argv, "--full-frame", Some("true")).as_str(),
            "true" | "1" | "yes" | "on"
        ),
        bind: svc::arg(argv, "--bind", Some("0.0.0.0")),
        port: svc::arg(argv, "--health-port", Some("8101"))
            .parse()
            .unwrap_or(8101),
        window_s: svc::arg(argv, "--window", Some("30")).parse().unwrap_or(30),
    }
}

fn main() {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let verb = argv.first().cloned().unwrap_or_else(|| "run".to_string());
    let rest: Vec<String> = argv[1..].to_vec();
    let cfg = parse(&rest);

    let token = match std::env::var("SLACK_BOT_TOKEN") {
        Ok(t) if !t.is_empty() => t,
        _ => {
            eprintln!(
                "SLACK_BOT_TOKEN is not set; the unit gets it from /run/secrets/slack_agent_env"
            );
            std::process::exit(2);
        }
    };

    let chain: SharedChain = Arc::new(Mutex::new(Chain::new()));
    let bot = slack::Slack::new(&token, &cfg.channel);
    // A discovered id is worth remembering: `conversations.list` cannot see a private channel this
    // bot posts to, so the id comes from the first post (see `crates/camera-feed/src/slack.rs`), and
    // without a file the *first detection after every restart* would be text-only. Configured wins
    // over cached, cached wins over nothing.
    if cfg.channel_id.is_empty() {
        if let Some(id) = slack::read_cached_channel_id(&cfg.channel_id_file) {
            bot.set_channel_id(&id);
            chain
                .lock()
                .unwrap()
                .note_slack_channel(&cfg.channel, &id);
            println!("channel {} id read from {}", cfg.channel, cfg.channel_id_file);
        }
    }

    match bot.auth_test() {
        Ok(user) => {
            chain.lock().unwrap().note_slack_auth(true, &user, "");
            println!("slack auth ok as {user}");
        }
        Err(e) => {
            chain.lock().unwrap().note_slack_auth(false, "", &e);
            println!("slack auth failed: {e}");
        }
    }
    if cfg.channel_id.is_empty() {
        match bot.resolve_channel() {
            Ok(id) => {
                chain.lock().unwrap().note_slack_channel(&cfg.channel, &id);
                println!("channel {} resolved to {}", cfg.channel, id);
            }
            Err(e) => {
                // Do not blank out an id the cache already gave us: the list lookup cannot see a
                // private channel this bot posts to, so "unresolved" here is expected, not a loss.
                if bot.channel_id().is_none() {
                    chain.lock().unwrap().note_slack_channel(&cfg.channel, "");
                }
                println!("channel {} unresolved by the list lookup: {e}", cfg.channel);
            }
        }
    } else {
        // Configured rather than discovered: see `--channel-id` in the README and the header of
        // `crates/camera-feed/src/slack.rs` for when this is the right answer.
        bot.set_channel_id(&cfg.channel_id);
        chain
            .lock()
            .unwrap()
            .note_slack_channel(&cfg.channel, &cfg.channel_id);
        println!("channel {} configured as {}", cfg.channel, cfg.channel_id);
    }

    // The version call is the cheapest "is Frigate's HTTP half up" check there is, and it is the
    // one thing that distinguishes "the broker is down" from "Frigate itself is down".
    match frigate::version(&cfg.frigate) {
        Ok(v) => println!("frigate {v}"),
        Err(e) => println!("frigate API unreachable: {e}"),
    }

    let (tx, rx) = std::sync::mpsc::channel::<frigate::Detection>();
    // One Slack client for the whole process.  `reqwest`'s blocking client is internally a pool, so
    // sharing it across the poster thread is free; what would *not* be free is re-reading the token
    // from the environment and re-resolving the channel for every detection.
    let bot = Arc::new(bot);

    let health_chain = chain.clone();
    let hc = health::HealthCfg {
        bind: cfg.bind.clone(),
        port: cfg.port,
        grace_s: cfg.grace_s,
    };
    if verb != "check" {
        thread::spawn(move || {
            if let Err(e) = health::serve(health_chain, &hc) {
                eprintln!("health server: {e}");
            }
        });
    }

    let reconcile_chain = chain.clone();
    let reconcile_tx = tx.clone();
    let frigate_base = cfg.frigate.clone();
    let reconcile_s = cfg.reconcile_s;
    thread::spawn(move || loop {
        thread::sleep(Duration::from_secs(reconcile_s));
        let now = common_ctime::now_unix() as f64;
        // Ask for a window comfortably longer than the interval, so a detection that happened
        // during a reconnect is still inside the answer.
        let window = (reconcile_s * 3 + 120) as f64;
        match frigate::recent(&frigate_base, now - window, 20) {
            Ok(events) => {
                let newest = events.iter().fold(0.0f64, |acc, e| {
                    if e.start_time > acc {
                        e.start_time
                    } else {
                        acc
                    }
                });
                reconcile_chain
                    .lock()
                    .unwrap()
                    .note_frigate_api(true, "", newest, window as u64);
                let handed = events.len();
                for mut e in events {
                    // The reconciliation pass never posts on its own: it hands the detection to the
                    // same queue the subscription feeds, and the poster's dedupe decides whether it
                    // is new. That is why an event delivered twice — once over MQTT, once here —
                    // appears in the channel exactly once.
                    e.via = "api".into();
                    reconcile_tx.send(e).ok();
                }
                if handed > 0 {
                    println!(
                        "reconciliation: {} detection(s) in the last {:.0} s from the API",
                        handed, window
                    );
                }
            }
            Err(e) => {
                reconcile_chain
                    .lock()
                    .unwrap()
                    .note_frigate_api(false, &e, 0.0, 0);
                println!("reconciliation failed: {e}");
            }
        }
    });

    let post_chain = chain.clone();
    let post_frigate = cfg.frigate.clone();
    let cooldown = cfg.cooldown_s;
    let max_bytes = cfg.max_image_bytes;
    let want_full = cfg.full_frame;
    let post_bot = bot.clone();
    thread::spawn(move || {
        let mut dedup = Deduper::new();
        while let Ok(d) = rx.recv() {
            if dedup.seen_event(&d.id) {
                continue;
            }
            // Recorded here, once per event id, whichever path delivered it. This is what the
            // "detections" link measures: an event the feed saw, even if cooldown chose not to post
            // it. Recording only MQTT deliveries made an API-recovered detection invisible to the
            // gap check, so a quiet subscription read as a dead one forever.
            post_chain
                .lock()
                .unwrap()
                .note_event(&d.id, &d.camera, &d.label, d.start_time, &d.via);
            if dedup.cooled(&d.camera, &d.label, cooldown) {
                println!(
                    "cooldown: {} on {} within {} s, not posting",
                    d.label, d.camera, cooldown
                );
                continue;
            }
            let zones = if d.zones.is_empty() {
                String::new()
            } else {
                format!(" in {}", d.zones.join(", "))
            };
            let text = format!(
                "{} detected on {}{} — {:.0}% at {}",
                d.label,
                d.camera,
                zones,
                d.score * 100.0,
                common_ctime::epoch_date(d.start_time as u64)
            );
            if d.via == "api" {
                // It reached the channel through the reconciliation pass, not the subscription. The
                // count is taken in `note_event` above; this line is only the visible trace.
                println!("recovered {} on {} via the API", d.label, d.camera);
            }

            // Two pictures per detection: the whole frame with the box drawn on it, then the crop
            // around the box. Both ride on one Slack message — `completeUploadExternal` takes a list
            // of ids — so a detection is one entry in the channel rather than two.
            let frames = frigate::frames(&post_frigate, &d.id, want_full, max_bytes);
            let files: Vec<(String, Vec<u8>)> = match &frames {
                Ok(f) => f
                    .files
                    .iter()
                    .map(|fr| (format!("frigate-{}-{}-{}.jpg", d.camera, d.id, fr.kind), fr.bytes.clone()))
                    .collect(),
                Err(e) => {
                    println!("no picture for {}: {e}", d.id);
                    Vec::new()
                }
            };
            for f in &files {
                println!("frame {} for {}: {} bytes", f.0, d.id, f.1.len());
            }

            let result = if files.is_empty() {
                // A detection with no picture is still a detection, and the text says why the
                // picture is missing rather than silently dropping the alert.
                post_bot.post_detection(&format!("{text} (no image)"), &files)
            } else {
                post_bot.post_detection(&text, &files)
            };
            let ok = result.is_ok();
            let err = result.clone().err().unwrap_or_default();
            // How many of the frames actually landed. A text-only post is a post *and* a lost
            // picture, and those are different numbers on the health page.
            let landed = result.clone().unwrap_or_default();
            let attached = !landed.is_empty();
            // Charged to the feed only when the feed asked for the frame. A frame Frigate never
            // had is a fact about the event; a frame it asked for and did not get is a fault here.
            if want_full {
                let full_landed = landed.iter().any(|n| n.ends_with("-full.jpg"));
                let reason = match &frames {
                    Ok(f) => f.full_reason.clone(),
                    Err(e) => e.clone(),
                };
                post_chain
                    .lock()
                    .unwrap()
                    .note_full_frame(full_landed, &reason);
            }
            {
                let mut c = post_chain.lock().unwrap();
                // Re-note the channel every post: a bot without `channels:read` learns the id from
                // the first text post it is allowed to make, and the health page should show what is
                // actually known *now* rather than what the start-up lookup found.
                c.note_slack_channel(&cfg.channel, &post_bot.channel_id().unwrap_or_default());
                c.note_post(ok, &err);
                if ok {
                    c.note_attach(attached);
                }
            }
            if !cfg.channel_id_file.is_empty() {
                // Written only when an id is actually known. A stale id is not a fault we invent:
                // Slack rejects the post, and `/health`'s slack link goes broken.
                if let Some(id) = post_bot.channel_id() {
                    slack::write_cached_channel_id(&cfg.channel_id_file, &id);
                }
            }
            match &result {
                Ok(names) if names.len() == files.len() => println!(
                    "posted {} on {} ({}) with {} picture(s): {}",
                    d.label,
                    d.camera,
                    d.id,
                    names.len(),
                    names.join(", ")
                ),
                Ok(names) => println!(
                    "posted {} on {} ({}) with {} of {} pictures ({} missing)",
                    d.label,
                    d.camera,
                    d.id,
                    names.len(),
                    files.len(),
                    files.len() - names.len()
                ),
                Err(e) => println!("post failed for {}: {}", d.id, e),
            }
        }
    });

    let broker = mqtt::BrokerCfg {
        host: cfg.broker.clone(),
        port: cfg.broker_port,
        client_id: format!("camera-feed-{}", common_ctime::now_unix()),
        events_topic: cfg.events_topic.clone(),
        availability_topic: cfg.availability_topic.clone(),
        canary_topic: cfg.canary_topic.clone(),
        canary_interval_s: cfg.canary_interval_s,
    };

    if verb == "probe" || verb == "check" {
        let loop_chain = chain.clone();
        let handle = thread::spawn(move || mqtt::run(&broker, loop_chain, tx));
        thread::sleep(Duration::from_secs(cfg.window_s));
        let mut c = chain.lock().unwrap();
        c.now = common_ctime::now_unix();
        println!("{}", c.json(cfg.grace_s));
        let (verdict, _) = c.verdict(cfg.grace_s);
        if verdict == "broken" {
            drop(handle);
            std::process::exit(1);
        }
        let _ = handle.join();
        return;
    }

    // `run`: the MQTT loop is the main thread on purpose. If it returns, the connection is gone for
    // a reason rumqttc could not recover from, and systemd's `Restart=always` brings the whole
    // process back rather than leaving a health page that says it is fine.
    if let Err(e) = mqtt::run(&broker, chain.clone(), tx) {
        eprintln!("mqtt loop ended: {e}");
        std::process::exit(1);
    }
}
