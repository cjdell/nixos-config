//! The chain as state: every link the camera feed depends on, and what this process can *prove*
//! about each one.
//!
//! The failure this crate exists to fix was not a crash. Frigate was publishing, the broker was up,
//! the subscription existed, the bot could post, and `#cameras` was empty — because the picture URL
//! came out of a Home Assistant integration whose dependency had failed to install, and the
//! automation that used it was silently skipped (`Already running`, `mode: single`) or posted
//! without its attachment. "The service is running" and "the message arrived" are different claims,
//! and only the second one is worth monitoring.
//!
//! So each link is tracked separately, with the number that answers the question about it:
//!
//! | link | question | the number that answers it |
//! | --- | --- | --- |
//! | broker | is the MQTT connection alive? | `connects`, `last_connect`, `last_error` |
//! | subscription | does anything we send come back to us? | the retained canary we publish is echoed to our own subscription |
//! | frigate | is the publisher alive? | `frigate/available` (retained `online`) plus the events API |
//! | detection | are events reaching us? | `events_seen`, `last_event_age` |
//! | slack | can we still post, and did we? | `posted`, `post_failed`, `last_post_age` |
//!
//! **The canary is the part that makes the subscription provable.** Detection events are not
//! retained (checked on the box: `mosquitto_sub -t frigate/events` sees nothing after a reconnect),
//! so a dead subscription and a quiet house are indistinguishable from the outside. This process
//! publishes a retained `camera-feed/heartbeat` every 30 s and subscribes to the same topic. If it
//! never sees its own heartbeat, the *delivery path* is broken even though CONNECT succeeded — and
//! silence can then be attributed rather than assumed.
//!
//! **The reconciliation pass is the part that self-heals.** Every `--reconcile` seconds the feed
//! asks Frigate's HTTP API for the detections in the last window and posts any id it did not get
//! over MQTT. That closes the gap the non-retained topics leave: a reconnect in the middle of a
//! detection loses the message, and no restart fixes the lost message. Dedupe is by event id, so
//! the two paths cannot post the same detection twice.
//!
//! Deliberately *not* tracked: the latency of individual posts (a Slack upload is a few hundred ms
//! on the LAN and nothing depends on it), and the state of Home Assistant — HA is no longer in this
//! path at all, which is the point. `docs/camera-slack-feed.md` owns the reasoning; this file is
//! the measurement.

use common_json as j;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};

/// The maximum number of event ids kept for dedupe.  Frigate's ids are per-detection, and a day of
/// detections on this fleet is a few hundred; 4000 is a week of headroom and a bounded memory
/// claim, which is the whole reason the deque exists next to the set.
const SEEN_CAP: usize = 4000;

#[derive(Debug, Clone)]
pub struct Link {
    pub name: String,
    pub state: String, // ok | idle | unknown | broken
    pub detail: String,
}

#[derive(Debug, Default)]
pub struct Chain {
    pub started: u64,
    pub now: u64,

    // broker
    pub broker_connected: bool,
    pub connects: u64,
    pub last_connect: u64,
    pub last_disconnect: u64,
    pub broker_error: String,
    pub subacks: u64,
    // the topics this process is subscribed to, in the order they were acknowledged
    pub subscriptions: Vec<String>,

    // canary
    pub canary_published: u64,
    pub canary_seen: u64,
    pub last_canary_seen: u64,

    // frigate
    pub frigate_available: String,
    pub frigate_ok: bool,
    pub frigate_error: String,
    /// Has the reconciliation pass asked the events API at least once?  Before it has, `frigate_ok`
    /// is `false` for a reason that is not a fault: nothing was queried. Reporting that as
    /// "unreachable: " in the first 60 seconds of a start-up is the kind of false red this file
    /// exists to avoid.
    pub frigate_asked: bool,
    pub frigate_latest_event: f64,
    /// How far back the last reconciliation pass looked.  The gap check only compares events inside
    /// that window: outside it we have no idea what Frigate saw, and "we did not ask" is not a finding.
    pub frigate_window: u64,

    // detections
    pub events_seen: u64,
    pub events_recovered: u64,
    pub last_event_id: String,
    pub last_event_camera: String,
    pub last_event_label: String,
    pub last_event_time: f64,

    // slack
    pub slack_auth_ok: bool,
    pub slack_user: String,
    pub slack_channel: String,
    pub slack_channel_id: String,
    pub slack_error: String,
    pub posted: u64,
    pub post_failed: u64,
    pub last_post: u64,
    /// Attachments counted apart from posts. The 2026-12-12 failure was *pictures*, not messages:
    /// text kept arriving and nothing noticed the image half of the feed was dead. Counting them
    /// separately is the only way to say "the feed works" without meaning "something appeared in the
    /// channel".
    pub attached: u64,
    pub attach_failed: u64,
    /// A detection now carries two pictures, and "a picture arrived" is not the same claim as "the
    /// frame with the bounding box on it arrived". Counted apart, in the same spirit as the
    /// attachment link: the feed can post a message with a thumbnail and still be failing at the
    /// part the channel is for.
    pub full_attached: u64,
    /// Full frames Frigate did not have (no snapshot for that event) — a fact about the event.
    pub full_missing_frigate: u64,
    /// Detections that reached the channel without the full frame for a reason that is the feed's:
    /// Frigate answered badly, the frame was over the size cap, or Slack refused the upload.
    pub full_missing_other: u64,
}

impl Chain {
    pub fn new() -> Chain {
        let now = common_ctime::now_unix();
        Chain {
            started: now,
            now,
            ..Default::default()
        }
    }

    pub fn note_connect(&mut self) {
        self.broker_connected = true;
        self.connects += 1;
        self.last_connect = common_ctime::now_unix();
        self.broker_error = String::new();
    }

    pub fn note_disconnect(&mut self, err: &str) {
        self.broker_connected = false;
        self.last_disconnect = common_ctime::now_unix();
        self.broker_error = err.to_string();
    }

    pub fn note_suback(&mut self, topic: &str) {
        self.subscriptions.push(topic.to_string());
        self.subacks += 1;
    }

    pub fn note_canary_published(&mut self) {
        self.canary_published += 1;
    }

    pub fn note_canary_seen(&mut self) {
        self.canary_seen += 1;
        self.last_canary_seen = common_ctime::now_unix();
    }

    pub fn note_frigate(&mut self, available: &str) {
        self.frigate_available = available.to_string();
    }

    pub fn note_frigate_api(&mut self, ok: bool, error: &str, latest: f64, window: u64) {
        self.frigate_asked = true;
        self.frigate_ok = ok;
        self.frigate_error = error.to_string();
        if ok {
            self.frigate_latest_event = latest;
            self.frigate_window = window;
        }
    }

    pub fn note_event(&mut self, id: &str, camera: &str, label: &str, time: f64) {
        self.events_seen += 1;
        self.last_event_id = id.to_string();
        self.last_event_camera = camera.to_string();
        self.last_event_label = label.to_string();
        self.last_event_time = time;
    }

    pub fn note_recovered(&mut self, n: u64) {
        self.events_recovered += n;
    }

    pub fn note_slack_auth(&mut self, ok: bool, user: &str, error: &str) {
        self.slack_auth_ok = ok;
        self.slack_user = user.to_string();
        self.slack_error = error.to_string();
    }

    pub fn note_slack_channel(&mut self, channel: &str, id: &str) {
        self.slack_channel = channel.to_string();
        self.slack_channel_id = id.to_string();
    }

    pub fn note_post(&mut self, ok: bool, error: &str) {
        if ok {
            self.posted += 1;
            self.last_post = common_ctime::now_unix();
            self.slack_error = String::new();
        } else {
            self.post_failed += 1;
            self.slack_error = error.to_string();
        }
    }

    /// Did this detection's picture reach the channel?  A text post after a failed upload is still a
    /// post, and still a lost picture.
    pub fn note_attach(&mut self, attached: bool) {
        if attached {
            self.attached += 1;
        } else {
            self.attach_failed += 1;
        }
    }

    /// One posted detection and what happened to its full frame. `full_absent_reason` is non-empty when
    /// there is no full frame in the message: Frigate says so, or the fetch failed. The split matters
    /// because one is a fact about an event and the other is a fault in the feed.
    pub fn note_full_frame(&mut self, full_attached: bool, full_absent_reason: &str) {
        if full_attached {
            self.full_attached += 1;
        } else if full_absent_reason.contains("404") || full_absent_reason.contains("no snapshot") {
            self.full_missing_frigate += 1;
        } else {
            self.full_missing_other += 1;
        }
    }

    /// One `Link` per dependency, in the order the message would travel.  The verdict of each is
    /// derived only from what this process has observed, never from a unit's `active` state:
    /// systemd says the broker container is running, and that is exactly the statement that was
    /// true while nothing reached the channel.
    pub fn links(&self, grace_s: u64) -> Vec<Link> {
        let now = self.now;
        let mut out = Vec::new();

        out.push(Link {
            name: "mqtt broker".into(),
            state: if self.broker_connected {
                "ok".into()
            } else {
                "broken".into()
            },
            detail: format!(
                "connected {} time(s); last connect {} s ago; last error: {}",
                self.connects,
                if self.last_connect == 0 {
                    "never".to_string()
                } else {
                    now.saturating_sub(self.last_connect).to_string()
                },
                if self.broker_error.is_empty() {
                    "none"
                } else {
                    &self.broker_error
                }
            ),
        });

        // The canary is the only proof that a *subscription* delivers. A CONNECT alone proves the
        // socket, not the path.
        let since_connect = if self.last_connect == 0 {
            u64::MAX
        } else {
            now.saturating_sub(self.last_connect)
        };
        out.push(Link {
            name: "subscription".into(),
            state: if self.canary_seen > 0 {
                "ok".into()
            } else if self.canary_published == 0 {
                "unknown".into()
            } else if since_connect > grace_s {
                "broken".into()
            } else {
                "unknown".into()
            },
            detail: format!(
                "published {} retained heartbeat(s), received {} back; last echo {} s ago",
                self.canary_published,
                self.canary_seen,
                if self.last_canary_seen == 0 {
                    "never".to_string()
                } else {
                    now.saturating_sub(self.last_canary_seen).to_string()
                }
            ),
        });

        out.push(Link {
            name: "frigate publisher".into(),
            state: match self.frigate_available.as_str() {
                "online" => "ok".to_string(),
                "" => "unknown".to_string(),
                _ => "broken".to_string(),
            },
            detail: format!(
                "retained `frigate/available` = {}; events API {}",
                if self.frigate_available.is_empty() {
                    "not received"
                } else {
                    &self.frigate_available
                },
                if self.frigate_ok {
                    "reachable".to_string()
                } else if !self.frigate_asked {
                    "not queried yet (the reconciliation pass runs every N seconds)".to_string()
                } else {
                    format!("unreachable: {}", self.frigate_error)
                }
            ),
        });

        // Silence here is only a problem when Frigate says there was something to see *inside the
        // window we just asked it about*. That is why the link is compared against the API rather
        // than against a wall clock: a space with no motion for three days is not an outage, and an
        // event Frigate recorded ninety seconds ago that never reached the subscription is. The 30 s
        // tolerance is the difference between the API's `start_time` and the moment the `new`
        // message arrives, which is never zero.
        let newest_api = self.frigate_latest_event;
        let newest_seen = self.last_event_time;
        let gap = newest_api - newest_seen;
        let api_recent = (self.now as f64) - newest_api;
        let inside_window = self.frigate_window > 0 && api_recent <= self.frigate_window as f64;
        let missed = inside_window && gap > 30.0;
        out.push(Link {
            name: "detections".into(),
            state: if missed {
                "broken".into()
            } else if self.events_seen == 0 && newest_api <= 0.0 {
                "idle".into()
            } else {
                "ok".into()
            },
            detail: format!(
                "{} event(s) seen over MQTT, {} recovered by the reconciliation pass; last {} s ago ({} {}); newest in Frigate's API {}{}",
                self.events_seen,
                self.events_recovered,
                if self.last_event_time <= 0.0 {
                    "never".to_string()
                } else {
                    (now as f64 - self.last_event_time).floor().to_string()
                },
                self.last_event_label,
                self.last_event_camera,
                if newest_api <= 0.0 {
                    "nothing".to_string()
                } else {
                    format!("{:.0} s ago", api_recent.floor())
                },
                if missed {
                    format!(", {} s newer than the last event received — the subscription is not delivering", gap.floor())
                } else {
                    String::new()
                }
            ),
        });

        out.push(Link {
            name: "slack".into(),
            // "Can we reach Slack and did a message land?" — deliberately separate from the
            // attachment link below, because on 2026-12-12 the answer to this was *yes* while the
            // pictures were gone.
            state: if !self.slack_auth_ok || self.post_failed > 0 {
                "broken".into()
            } else if self.posted > 0 {
                "ok".into()
            } else {
                "unknown".into()
            },
            detail: format!(
                "auth {}; {}; posted {} message(s), {} failure(s); last post {} s ago; last error: {}",
                if self.slack_auth_ok {
                    "ok"
                } else {
                    "failed"
                },
                if self.slack_channel_id.is_empty() {
                    format!("channel {} has no id yet (the list lookup did not see it)", self.slack_channel)
                } else {
                    format!("channel {} = {}", self.slack_channel, self.slack_channel_id)
                },
                self.posted,
                self.post_failed,
                if self.last_post == 0 {
                    "never".to_string()
                } else {
                    now.saturating_sub(self.last_post).to_string()
                },
                if self.slack_error.is_empty() {
                    "none"
                } else {
                    &self.slack_error
                }
            ),
        });

        // The picture, measured separately from the message. On 2026-12-12 every message landed and
        // no picture did, and no monitor in the fleet could tell the difference.
        out.push(Link {
            name: "attachment".into(),
            state: if self.attach_failed > 0 {
                "broken".into()
            } else if self.attached > 0 {
                "ok".into()
            } else if self.posted > 0 {
                // Text got through and nothing had a picture: that is the failure mode, named.
                "broken".into()
            } else {
                "unknown".into()
            },
            detail: format!(
                "{} detection(s) posted with a picture, {} without; {}",
                self.attached,
                self.attach_failed,
                if self.slack_channel_id.is_empty() {
                    "uploads need a channel id; start-up's list lookup did not find one for this channel"
                        .to_string()
                } else {
                    "getUploadURLExternal → bytes → completeUploadExternal".to_string()
                }
            ),
        });

        // The full frame is a link of its own, not a detail of the attachment link: the feed can
        // post a message that has *a* picture in it and still be failing at the picture the channel
        // is for. Frigate having no snapshot for an event is a fact about that event and is counted
        // separately from a frame the feed asked for and did not get.
        out.push(Link {
            name: "full frame".into(),
            state: if self.full_attached == 0
                && self.full_missing_other == 0
                && self.full_missing_frigate == 0
            {
                "unknown".into()
            } else if self.full_missing_other > 0 {
                "broken".into()
            } else {
                "ok".into()
            },
            detail: format!(
                "{} detection(s) posted with the annotated full frame, {} with the close-up only; Frigate had no snapshot for {}; {} full-frame fetch(es) failed",
                self.full_attached,
                self.attached.saturating_sub(self.full_attached),
                self.full_missing_frigate,
                self.full_missing_other
            ),
        });

        out
    }

    /// The whole chain in one word, and the reason for it.  Anything broken says `broken`; an idle
    /// house is `idle`, not `ok`, because "no detections" is not evidence the path works.
    pub fn verdict(&self, grace_s: u64) -> (String, String) {
        let links = self.links(grace_s);
        let broken: Vec<String> = links
            .iter()
            .filter(|l| l.state == "broken")
            .map(|l| format!("{}: {}", l.name, l.detail))
            .collect();
        if !broken.is_empty() {
            return ("broken".into(), broken.join("; "));
        }
        if links.iter().any(|l| l.state == "unknown") {
            let unknown: Vec<String> = links
                .iter()
                .filter(|l| l.state == "unknown")
                .map(|l| format!("{}: {}", l.name, l.detail))
                .collect();
            // A quiet house with a link nobody has had the chance to exercise is idle, not
            // unproven-by-failure: the reason names what has not been tested yet, so a reader does
            // not mistake "nothing happened" for "nothing works".
            if self.events_seen == 0 && self.frigate_latest_event <= 0.0 {
                return (
                    "idle".into(),
                    format!("no detections in the window; still unproven: {}", unknown.join("; ")),
                );
            }
            return ("unknown".into(), unknown.join("; "));
        }
        if self.events_seen == 0 && self.frigate_latest_event <= 0.0 {
            return ("idle".into(), "no detections in the window".into());
        }
        ("ok".into(), "every link answered".into())
    }

    pub fn json(&self, grace_s: u64) -> String {
        let (verdict, reason) = self.verdict(grace_s);
        let links = self.links(grace_s);
        j::emit(
            &j::object(vec![
                ("service".into(), j::string("camera-feed")),
                ("version".into(), j::number_from_int(1)),
                ("now".into(), j::number_from_int(self.now)),
                (
                    "uptime_s".into(),
                    j::number_from_int(self.now.saturating_sub(self.started)),
                ),
                ("verdict".into(), j::string(&verdict)),
                ("reason".into(), j::string(&reason)),
                (
                    "links".into(),
                    j::array(
                        links
                            .iter()
                            .map(|l| {
                                j::object(vec![
                                    ("name".into(), j::string(&l.name)),
                                    ("state".into(), j::string(&l.state)),
                                    ("detail".into(), j::string(&l.detail)),
                                ])
                            })
                            .collect::<Vec<j::Json>>(),
                    ),
                ),
                (
                    "counters".into(),
                    j::object(vec![
                        ("connects".into(), j::number_from_int(self.connects)),
                        (
                            "canary_published".into(),
                            j::number_from_int(self.canary_published),
                        ),
                        ("canary_seen".into(), j::number_from_int(self.canary_seen)),
                        ("events_seen".into(), j::number_from_int(self.events_seen)),
                        (
                            "events_recovered".into(),
                            j::number_from_int(self.events_recovered),
                        ),
                        ("posted".into(), j::number_from_int(self.posted)),
                        ("post_failed".into(), j::number_from_int(self.post_failed)),
                        ("attached".into(), j::number_from_int(self.attached)),
                        ("attach_failed".into(), j::number_from_int(self.attach_failed)),
                    ]),
                ),
                (
                    "last_event".into(),
                    j::object(vec![
                        ("id".into(), j::string(&self.last_event_id)),
                        ("camera".into(), j::string(&self.last_event_camera)),
                        ("label".into(), j::string(&self.last_event_label)),
                        ("time".into(), j::number_from_f64(self.last_event_time)),
                    ]),
                ),
            ]),
            2,
        )
    }

    /// Prometheus text.  Every gauge here is a count this process observed, not a status string:
    /// `camera_feed_chain_ok` is 1 only when the verdict is `ok`, so a scrape can alert on the
    /// *transition* rather than on a unit's state.
    pub fn metrics(&self, grace_s: u64) -> String {
        let (verdict, _) = self.verdict(grace_s);
        let ok = if verdict == "ok" { 1 } else { 0 };
        let broken = self
            .links(grace_s)
            .iter()
            .filter(|l| l.state == "broken")
            .count();
        format!(
            "# HELP camera_feed_chain_ok 1 when every link in the feed answered, 0 otherwise\n\
             # TYPE camera_feed_chain_ok gauge\n\
             camera_feed_chain_ok {}\n\
             # HELP camera_feed_broken_links How many links are *broken* right now\n\
             # TYPE camera_feed_broken_links gauge\n\
             camera_feed_broken_links {}\n\
             # HELP camera_feed_events_total Detections this process received, over MQTT and by reconciliation\n\
             # TYPE camera_feed_events_total counter\n\
             camera_feed_events_total {}\n\
             # HELP camera_feed_events_recovered_total Detections posted by the reconciliation pass rather than the subscription\n\
             # TYPE camera_feed_events_recovered_total counter\n\
             camera_feed_events_recovered_total {}\n\
             # HELP camera_feed_posts_total Slack posts completed\n\
             # TYPE camera_feed_posts_total counter\n\
             camera_feed_posts_total {}\n\
             # HELP camera_feed_attachments_total Detections that reached the channel with a picture\n\
             # TYPE camera_feed_attachments_total counter\n\
             camera_feed_attachments_total {}\n\
             # HELP camera_feed_attachment_failures_total Detections that reached the channel without one\n\
             # TYPE camera_feed_attachment_failures_total counter\n\
             camera_feed_attachment_failures_total {}\n\
             # HELP camera_feed_post_failures_total Slack posts that failed\n\
             # TYPE camera_feed_post_failures_total counter\n\
             camera_feed_post_failures_total {}\n\
             # HELP camera_feed_mqtt_connects_total MQTT CONNECTs since start\n\
             # TYPE camera_feed_mqtt_connects_total counter\n\
             camera_feed_mqtt_connects_total {}\n\
             # HELP camera_feed_full_frames_total Detections that reached the channel with the annotated full frame\n\
             # TYPE camera_feed_full_frames_total counter\n\
             camera_feed_full_frames_total {}\n\
             # HELP camera_feed_full_frame_failures_total Detections that reached the channel without the annotated full frame\n\
             # TYPE camera_feed_full_frame_failures_total counter\n\
             camera_feed_full_frame_failures_total {}\n\
             # HELP camera_feed_up_seconds Uptime of this process\n\
             # TYPE camera_feed_up_seconds gauge\n\
             camera_feed_up_seconds {}\n",
            ok,
            broken,
            self.events_seen + self.events_recovered,
            self.events_recovered,
            self.posted,
            self.attached,
            self.attach_failed,
            self.post_failed,
            self.connects,
            self.full_attached,
            self.full_missing_other,
            self.now.saturating_sub(self.started),
        )
    }
}

pub type SharedChain = Arc<Mutex<Chain>>;

/// The dedupe and cooldown state, kept out of `Chain` because it is not a fact a health page needs
/// to show — it is the mechanism that stops one detection becoming two messages.
pub struct Deduper {
    seen: HashSet<String>,
    order: VecDeque<String>,
    last: HashMap<String, u64>,
}

impl Deduper {
    pub fn new() -> Deduper {
        Deduper {
            seen: HashSet::new(),
            order: VecDeque::new(),
            last: HashMap::new(),
        }
    }

    /// Has this event id already been handled?  Ids are never reused, so this is exact; the cap
    /// only drops entries older than a week of detections.
    pub fn seen_event(&mut self, id: &str) -> bool {
        if self.seen.contains(id) {
            return true;
        }
        self.seen.insert(id.to_string());
        self.order.push_back(id.to_string());
        while self.order.len() > SEEN_CAP {
            if let Some(old) = self.order.pop_front() {
                self.seen.remove(&old);
            }
        }
        false
    }

    /// `true` when this camera+label combination is inside its cooldown window.  A detection that
    /// is new *and* cooled down is not posted: this is the debounce the Home Assistant automation
    /// never had, and the reason the channel did not become a scroll of the same person walking
    /// past the rack six times.
    pub fn cooled(&mut self, camera: &str, label: &str, window_s: u64) -> bool {
        let key = format!("{camera}/{label}");
        let now = common_ctime::now_unix();
        if let Some(t) = self.last.get(&key) {
            if now.saturating_sub(*t) < window_s {
                return true;
            }
        }
        self.last.insert(key, now);
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fresh() -> Chain {
        let mut c = Chain::new();
        c.note_connect();
        c.note_suback("frigate/events");
        c.note_canary_published();
        c.note_canary_seen();
        c.note_frigate("online");
        c.note_frigate_api(true, "", 0.0, 300);
        c.note_slack_auth(true, "vulcan", "");
        c.note_slack_channel("cameras", "C09KCS3EGGN");
        c.now = common_ctime::now_unix();
        c
    }

    #[test]
    fn a_chain_that_answered_everywhere_is_ok() {
        let mut c = fresh();
        c.canary_seen = 2;
        c.note_event("1-a", "workshop", "person", (c.now - 20) as f64);
        c.frigate_latest_event = (c.now - 20) as f64;
        c.posted = 1;
        c.last_post = c.now;
        c.attached = 1;
        c.note_full_frame(true, "");
        let (v, _) = c.verdict(60);
        assert_eq!(v, "ok");
    }

    #[test]
    fn silence_is_idle_not_ok() {
        let c = fresh();
        let (v, reason) = c.verdict(60);
        assert_eq!(
            v, "idle",
            "no detections and nothing in the API is not proof"
        );
        assert!(reason.contains("no detections"));
    }

    #[test]
    fn a_dead_subscription_is_broken_even_when_connected() {
        let mut c = fresh();
        c.last_connect = c.now - 300;
        c.canary_published = 5;
        c.canary_seen = 0;
        let (v, reason) = c.verdict(60);
        assert_eq!(v, "broken");
        assert!(reason.contains("subscription"));
    }

    #[test]
    fn frigate_has_a_recent_event_we_never_received() {
        let mut c = fresh();
        c.canary_seen = 3;
        // The last thing the subscription delivered was an hour ago.
        c.note_event("a", "workshop", "person", (c.now - 3600) as f64);
        c.posted = 1;
        c.last_post = c.now;
        // Frigate's API says something happened ninety seconds ago, inside the 300 s window the
        // reconciliation pass just asked about.
        c.note_frigate_api(true, "", (c.now - 90) as f64, 300);
        let (v, reason) = c.verdict(60);
        assert_eq!(v, "broken", "a detection in the window that never arrived is the failure this crate was written for");
        assert!(reason.contains("detections"));
    }

    #[test]
    fn an_event_outside_the_window_is_not_evidence_of_a_gap() {
        let mut c = fresh();
        c.canary_seen = 3;
        c.note_event("a", "workshop", "person", (c.now - 10) as f64);
        c.posted = 1;
        c.attached = 1;
        c.note_full_frame(true, "");
        c.last_post = c.now;
        // Frigate's newest recorded detection is two days old: the pass never looked that far back,
        // so this is not a finding, it is history.
        c.note_frigate_api(true, "", (c.now - 172_800) as f64, 300);
        let (v, _) = c.verdict(60);
        assert_eq!(
            v, "ok",
            "an event outside the window is not a missing event"
        );
    }

    #[test]
    fn a_detection_posted_without_its_full_frame_is_broken() {
        // The attachment link can be `ok` — a message with a picture in it — while the frame the
        // channel is actually for never arrived. That is why the full frame is its own link.
        let mut c = fresh();
        c.canary_seen = 3;
        c.note_event("1-a", "workshop", "person", (c.now - 20) as f64);
        c.frigate_latest_event = (c.now - 20) as f64;
        c.posted = 1;
        c.attached = 1;
        c.last_post = c.now;
        c.note_full_frame(false, "http://127.0.0.1:5000/api/events/1-a/snapshot.jpg?bbox=1: HTTP 500");
        let (v, reason) = c.verdict(60);
        assert_eq!(v, "broken", "a close-up is not the full frame");
        assert!(reason.contains("full frame"));
    }

    #[test]
    fn an_event_frigate_has_no_snapshot_for_is_not_the_feed_s_fault() {
        let mut c = fresh();
        c.canary_seen = 3;
        c.note_event("1-a", "workshop", "person", (c.now - 20) as f64);
        c.frigate_latest_event = (c.now - 20) as f64;
        c.posted = 1;
        c.attached = 1;
        c.last_post = c.now;
        c.note_full_frame(true, "");
        c.note_full_frame(false, "http://127.0.0.1:5000/api/events/1-b/snapshot.jpg?bbox=1: 404");
        let (v, _) = c.verdict(60);
        assert_eq!(v, "ok", "an event with no snapshot is a fact about the event, not a broken link");
        let link = c
            .links(60)
            .into_iter()
            .find(|l| l.name == "full frame")
            .expect("the full frame link exists");
        assert!(link.detail.contains("Frigate had no snapshot for 1"));
    }

    #[test]
    fn a_posted_message_without_a_picture_is_broken() {
        let mut c = fresh();
        c.canary_seen = 2;
        c.note_event("1-a", "workshop", "person", (c.now - 20) as f64);
        c.frigate_latest_event = (c.now - 20) as f64;
        c.posted = 3;
        c.last_post = c.now;
        // Three messages landed and none of them had a picture — 2026-12-12 exactly.
        let (v, reason) = c.verdict(60);
        assert_eq!(v, "broken", "text arriving is not the feed working");
        assert!(reason.contains("attachment"));
        assert!(reason.contains("without"));
    }

    #[test]
    fn a_feed_that_has_not_posted_yet_is_idle_and_says_what_it_has_not_proven() {
        // Nothing has been tried yet. The verdict is `idle` — there is nothing to send — and the
        // reason says which links have not been exercised, so a reader cannot mistake "nothing
        // happened" for "nothing works".
        let c = fresh();
        let (v, reason) = c.verdict(60);
        assert_eq!(v, "idle");
        assert!(reason.contains("unproven"), "{reason}");
    }

    #[test]
    fn dedupe_is_exact_and_bounded() {
        let mut d = Deduper::new();
        assert!(!d.seen_event("x"));
        assert!(d.seen_event("x"));
        for i in 0..SEEN_CAP + 10 {
            d.seen_event(&format!("e{i}"));
        }
        assert!(d.seen.len() <= SEEN_CAP, "the set is bounded by the cap");
    }

    #[test]
    fn cooldown_blocks_the_second_of_the_same_detection() {
        let mut d = Deduper::new();
        assert!(!d.cooled("workshop", "person", 120));
        assert!(d.cooled("workshop", "person", 120));
        assert!(
            !d.cooled("rack_corridor", "person", 120),
            "a different camera is a different alert"
        );
    }
}
