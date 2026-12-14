//! Frigate, read the way Frigate can be read: the trigger over MQTT, the picture over its own API.
//!
//! The picture is the whole point of this module. The broken feed took its image from Home
//! Assistant's Frigate *integration* (`/api/frigate/notifications/<id>/thumbnail.jpg`), a view that
//! only exists while `hass-web-proxy-lib` is importable. Frigate's own
//! `/api/events/<id>/thumbnail.jpg` answered 200 the entire time the HA path was 404ing — measured
//! on the box, 5904 bytes of `image/jpeg` — so the image never depended on HA at all; the
//! automation just reached for the one URL that did.
//!
//! Two readers, deliberately different:
//!
//! * [`recent`] and [`version`] are JSON over plain HTTP, and use `common_http`, which is the
//!   house client for LAN origins and refuses `https://` by design.
//! * [`image`] returns bytes. `common_http`'s `Response` body is a `String` built with
//!   `from_utf8_lossy`, which is the wrong shape for a JPEG: re-encoding a 5.9 KB image through a
//!   lossy UTF-8 conversion produces a file Slack will not render. So the image goes through
//!   `reqwest`, which is already in the crate for Slack's TLS.
//!
//! The `since` parameter of the events API is what makes the reconciliation pass cheap: it returns
//! the detections newer than a timestamp, newest first, so the pass asks for the last few minutes
//! rather than paging through history.

use common_http as http;
use common_json as j;
use reqwest::blocking as rw;

#[derive(Debug, Clone)]
pub struct Detection {
    /// How this detection reached the feed: over the subscription or through the reconciliation
    /// pass.  The distinction is the whole point of the "detections" link, so it travels with the
    /// detection rather than being guessed later.
    pub via: String,
    pub id: String,
    pub camera: String,
    pub label: String,
    pub start_time: f64,
    pub score: f64,
    pub zones: Vec<String>,
}

/// Parse the payload Frigate publishes on `frigate/events`.
///
/// The message is `{"before": {...}, "after": {...}, "type": "new"|"update"|"end"}` — read out of
/// the running Frigate's `object_processing.py`, not from a doc: `update` fires on every frame the
/// object is still tracked, `new` fires once when a detection stops being a false positive, and
/// `end` fires when the object leaves. Only `new` is worth a Slack message; posting `update` would
/// put a message in the channel for every frame of a person standing at the rack.
pub fn from_mqtt(payload: &str) -> Option<Detection> {
    let v = j::parse(payload).ok()?;
    if (v.at(&["type"])?.as_str()?) != "new" {
        return None;
    }
    event_from(v.at(&["after"])?)
}

/// Parse one entry of the events API's JSON array.  Same fields, different shape: the API returns
/// the `after` object directly, keyed `id`/`camera`/`label`/`start_time`, with `score` nested under
/// `data` for some labels and at the top level for others — both are read, first present wins.
fn event_from(after: &j::Json) -> Option<Detection> {
    let id = after.get("id")?.as_str()?.to_string();
    if id.is_empty() {
        return None;
    }
    let score = after
        .at(&["data", "score"])
        .and_then(|x| x.as_f64())
        .or_else(|| after.get("top_score").and_then(|x| x.as_f64()))
        .or_else(|| after.get("score").and_then(|x| x.as_f64()))
        .unwrap_or(0.0);
    let zones = after
        .get("entered_zones")
        .and_then(|z| z.as_array())
        .map(|zs| {
            zs.iter()
                .filter_map(|z| z.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    Some(Detection {
        via: String::new(),
        id,
        camera: after
            .get("camera")
            .and_then(|c| c.as_str())
            .unwrap_or("unknown")
            .to_string(),
        label: after
            .get("label")
            .and_then(|l| l.as_str())
            .unwrap_or("unknown")
            .to_string(),
        start_time: after
            .get("start_time")
            .and_then(|s| s.as_f64())
            .unwrap_or(0.0),
        score,
        zones,
    })
}

/// The detections of type `object` newer than `since`, newest first.
///
/// **`since` is not honoured by this Frigate.** Measured on the live box: `limit=3` with `since=0`,
/// `since=<a year ago>` and `since=<100 seconds ago>` returned the identical three events — the
/// newest stored detections, some of them days old. The parameter is accepted and ignored. So the
/// window is enforced here, in the client, on `start_time`. Without that, the reconciliation pass
/// re-posts yesterday's detections every time the process restarts, which it did on the first run
/// of this feed (three messages, the oldest from 22 hours earlier).
///
/// The API returns events newest first, so the walk stops at the first event outside the window.
pub fn recent(base: &str, since: f64, limit: usize) -> Result<Vec<Detection>, String> {
    let url = format!(
        "{}/api/events?format=json&types=object&limit={}&since={}",
        base.trim_end_matches('/'),
        limit,
        since.floor()
    );
    let resp = http::get(&url, &[])?;
    if !resp.ok() {
        return Err(format!("events API {url}: {}", resp.describe()));
    }
    let parsed = j::parse(&resp.body).map_err(|e| format!("events API returned non-JSON: {e}"))?;
    let items = parsed
        .as_array()
        .ok_or("events API returned a non-array body")?;
    let out = items
        .iter()
        .filter_map(event_from)
        .filter(|d| in_window(d, since))
        .collect();
    Ok(out)
}

/// The window, as a predicate, so the rule above is testable without a Frigate.
fn in_window(d: &Detection, since: f64) -> bool {
    d.start_time >= since
}

/// One picture of one detection. `kind` is Frigate's own word for it and is the word the health
/// page and the Slack filename use, so a fault can be named rather than guessed at: `full` is the
/// whole frame with the bounding box drawn on it, `close` is the crop around the box.
pub struct Frame {
    pub kind: String,
    pub bytes: Vec<u8>,
}

/// What the feed got for one detection, and why it did not get the whole frame if it has no whole
/// frame. The reason is carried rather than dropped: "Frigate has no snapshot for this event" and
/// "the frame was over the size cap" are different findings, and only the second one is the feed's
/// problem.
pub struct Frames {
    pub files: Vec<Frame>,
    pub full_reason: String,
}

/// The two pictures a detection should reach Slack with: the full frame with the rect, then the
/// close-up.
///
/// Frigate draws the box itself — `snapshots.bounding_box` is `true` in
/// `/srv/frigate/config/config.yaml` and the API's `bbox` parameter is honoured per request.
/// Measured on the live box for event `1797235266.945416-c6ajdy` (a `person` on `woodwork`):
///
/// ```text
/// snapshot.jpg?bbox=0        238075 bytes
/// snapshot.jpg?bbox=1        240472 bytes   → the two differ, so the rect really is drawn
/// snapshot.jpg?bbox=1&crop=1  12429 bytes   300x300 around the box
/// thumbnail.jpg               4557 bytes   175x175, no box
/// ```
///
/// The `bbox=1` is written out rather than left to the config: a frame that is only annotated
/// because somebody's YAML says so is a frame that stops being annotated when the YAML changes.
///
/// Full frame first, then the close-up. If Frigate has no snapshot for the event there is no full
/// frame to have — that is a fact about the event, and it is reported as one, not charged to the
/// feed. The close-up falls back to the stored thumbnail.
pub fn frames(
    base: &str,
    id: &str,
    want_full: bool,
    max_bytes: usize,
) -> Result<Frames, String> {
    let base = base.trim_end_matches('/');
    let mut out = Vec::new();
    let mut reason = String::new();

    if want_full {
        // A frame at the camera's native resolution is a couple of hundred kilobytes, which Slack
        // handles easily. Only if it is over the configured cap does the feed ask Frigate for a
        // smaller render, and only then does it give up on the full frame.
        let full = match fetch(&snapshot_url(base, id, false, None), max_bytes) {
            Ok(b) => Ok(b),
            Err(e) => match fetch(&snapshot_url(base, id, false, Some(1280)), max_bytes) {
                Ok(b) => Ok(b),
                Err(e2) => Err(format!("{e} / {e2}")),
            },
        };
        match full {
            Ok(b) => out.push(Frame { kind: "full".into(), bytes: b }),
            Err(e) => {
                reason = e;
                println!("no full frame for {id}: {reason}");
            }
        }
    }

    let close = match fetch(&snapshot_url(base, id, true, None), max_bytes) {
        Ok(b) => Ok(b),
        Err(e) => match fetch(&format!("{base}/api/events/{id}/thumbnail.jpg"), max_bytes) {
            Ok(b) => Ok(b),
            Err(e2) => Err(format!("{e} / {e2}")),
        },
    };
    match close {
        Ok(b) => out.push(Frame { kind: "close".into(), bytes: b }),
        Err(e) => {
            if out.is_empty() {
                return Err(format!("no picture for event {id}: {e}"));
            }
            println!("no close-up for {id}: {e}");
        }
    }
    Ok(Frames { files: out, full_reason: reason })
}


/// One of Frigate's snapshot URLs. `bbox=1` is written out on every request rather than inherited
/// from `snapshots.bounding_box` in the running config, so the frame the channel gets does not
/// depend on a YAML file nobody is watching. `crop=1` is Frigate's own region around the box, and
/// `height` is only used when the native frame is over the feed's size cap.
fn snapshot_url(base: &str, id: &str, crop: bool, height: Option<u32>) -> String {
    let mut q = String::from("bbox=1");
    if crop {
        q.push_str("&crop=1");
    }
    if let Some(h) = height {
        q.push_str(&format!("&height={h}"));
    }
    format!("{base}/api/events/{id}/snapshot.jpg?{q}")
}

/// One GET, body as bytes. Bytes, not a `String`: `common_http`'s body is `from_utf8_lossy`, which
/// is the wrong shape for a JPEG — re-encoding a 5.9 KB image through a lossy UTF-8 conversion
/// produces a file Slack will not render.
fn fetch(url: &str, max_bytes: usize) -> Result<Vec<u8>, String> {
    let r = rw::Client::new()
        .get(url)
        .send()
        .map_err(|e| format!("{url}: {e}"))?;
    if r.status() == reqwest::StatusCode::NOT_FOUND {
        return Err(format!("{url}: 404"));
    }
    if !r.status().is_success() {
        return Err(format!("{url}: HTTP {}", r.status()));
    }
    let bytes = r
        .bytes()
        .map_err(|e| format!("{url}: reading body: {e}"))?
        .to_vec();
    if bytes.is_empty() {
        return Err(format!("{url}: empty body"));
    }
    if bytes.len() > max_bytes {
        return Err(format!(
            "{url}: {} bytes, over the {max_bytes} limit",
            bytes.len()
        ));
    }
    Ok(bytes)
}

/// Frigate's version, over its own API.  This is the health page's second, independent way to ask
/// whether Frigate is up: the MQTT `frigate/available` topic says whether Frigate's *publisher* is
/// connected, and this says whether Frigate's *server* answers at all — which is the question the
/// frame fetches will ask a second later.
pub fn version(base: &str) -> Result<String, String> {
    let url = format!("{}/api/version", base.trim_end_matches('/'));
    let resp = http::get(&url, &[])?;
    if !resp.ok() {
        return Err(format!("version API {url}: {}", resp.describe()));
    }
    Ok(resp.body.trim().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    const NEW: &str = r#"{"before":{"id":"1.2-abc","false_positive":true},"after":{"id":"1.2-abc","camera":"workshop","label":"person","start_time":1797160206.2,"entered_zones":["rack","door"],"has_snapshot":true,"data":{"score":0.83}},"type":"new"}"#;
    const UPDATE: &str = r#"{"before":{"id":"1.2-abc"},"after":{"id":"1.2-abc","camera":"workshop","label":"person","start_time":1797160206.2},"type":"update"}"#;
    const END: &str = r#"{"before":{"id":"1.2-abc"},"after":{"id":"1.2-abc","camera":"workshop","label":"person","start_time":1797160206.2},"type":"end"}"#;

    #[test]
    fn only_new_is_a_message() {
        let d = from_mqtt(NEW).expect("a `new` event parses");
        assert_eq!(d.camera, "workshop");
        assert_eq!(d.label, "person");
        assert_eq!(d.zones, vec!["rack".to_string(), "door".to_string()]);
        assert!((d.score - 0.83).abs() < 1e-9);
        assert!(
            from_mqtt(UPDATE).is_none(),
            "an update is the same object, again"
        );
        assert!(from_mqtt(END).is_none(), "an end is not a detection");
    }

    #[test]
    fn the_window_is_enforced_in_the_client() {
        // The `since` parameter of Frigate's events API is accepted and ignored — measured on the
        // live box, three identical pages for `since=0` and `since=now-100`. The client is the
        // only thing that bounds the window, and this is that bound.
        let old = Detection {
            via: "api".into(),
            id: "old".into(),
            camera: "workshop".into(),
            label: "person".into(),
            start_time: 1000.0,
            score: 0.5,
            zones: vec![],
        };
        let fresh = Detection {
            via: "api".into(),
            id: "new".into(),
            camera: "workshop".into(),
            label: "person".into(),
            start_time: 2000.0,
            score: 0.5,
            zones: vec![],
        };
        let events = [old, fresh];
        let kept = events.iter().filter(|d| in_window(d, 1500.0)).cloned().collect::<Vec<_>>();
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].id, "new");
    }

    #[test]
    fn every_snapshot_the_feed_asked_for_is_asked_with_the_box() {
        assert!(snapshot_url("http://h:5000", "1-a", false, None).ends_with("snapshot.jpg?bbox=1"));
        assert!(snapshot_url("http://h:5000", "1-a", true, None).ends_with("snapshot.jpg?bbox=1&crop=1"));
        assert!(snapshot_url("http://h:5000", "1-a", false, Some(1280))
            .ends_with("snapshot.jpg?bbox=1&height=1280"));
    }

    #[test]
    fn a_payload_without_an_id_is_not_a_detection() {
        assert!(from_mqtt(r#"{"type":"new","after":{},"before":{}}"#).is_none());
        assert!(from_mqtt("not json").is_none());
    }

    #[test]
    fn the_api_array_is_parsed_the_same_way_as_mqtt_after() {
        let d = event_from(
            &j::parse(
                r#"{"id":"9-x","camera":"rack_corridor","label":"dog","start_time":100.5,"top_score":0.42,"entered_zones":["rack"]}"#,
            )
            .unwrap(),
        )
        .unwrap();
        assert_eq!(d.label, "dog");
        assert!((d.score - 0.42).abs() < 1e-9);
    }
}
