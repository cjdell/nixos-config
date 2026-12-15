//! MQTT: the trigger, the canary, and the reconnect that keeps both.
//!
//! `rumqttc`'s synchronous `Client` + `EventLoop` pair is chosen over hand-rolling the protocol
//! for one reason that is measurable rather than tidy: **reconnection**. rumqttc's `iter()` never
//! returns — on a broken socket it yields `Err` and reconnects inside the loop. That is the whole
//! robustness story of the feed in ten lines, and the reason the Home Assistant automation could
//! not have it: HA's MQTT integration reconnects too, but a subscription lost between the reconnect
//! and the detection is gone, because Frigate's detection topics are not retained (measured:
//! `mosquitto_sub -t frigate/events` after a reconnect sees nothing that happened while it was
//! away).
//!
//! The two things this module does that are not obvious:
//!
//! * **`set_clean_session(false)` plus an explicit re-subscribe on every `ConnAck`.** A persistent
//!   session makes the broker keep the subscription across a reconnect, and the re-subscribe makes
//!   it certain. Either one alone is enough to survive; both together are why a dropped link here
//!   does not need a restart to recover.
//! * **The canary is published by the same process and received by the same process.** That is not
//!   a roundabout way to test the broker — it is the only way to prove *delivery* rather than
//!   *connection*. `CONNECT` succeeded for the whole time `#cameras` was empty.

use crate::chain::{Chain, SharedChain};
use crate::frigate::Detection;
use rumqttc::{Client, Event, Incoming, MqttOptions, Outgoing, QoS};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

pub struct BrokerCfg {
    pub host: String,
    pub port: u16,
    pub client_id: String,
    pub events_topic: String,
    pub availability_topic: String,
    pub canary_topic: String,
    pub canary_interval_s: u64,
}

/// Subscribe, publish the heartbeat, and hand every `new` detection to `tx`.
///
/// Returns only when the loop dies, which for rumqttc means the channel was exhausted or the
/// process is shutting down; a broker outage is reported in `chain` and retried inside the loop.
pub fn run(cfg: &BrokerCfg, chain: SharedChain, tx: Sender<Detection>) -> Result<(), String> {
    let mut opts = MqttOptions::new(&cfg.client_id, &cfg.host, cfg.port);
    opts.set_keep_alive(Duration::from_secs(15));
    opts.set_clean_session(false);

    let (client, mut connection) = Client::new(opts, 100);

    // A second handle on the same connection, so the heartbeat thread never blocks the event loop.
    let canary = client.clone();
    let canary_topic = cfg.canary_topic.clone();
    let canary_interval = cfg.canary_interval_s;
    let canary_chain = chain.clone();
    thread::spawn(move || {
        let mut n = 0u64;
        loop {
            let body = heartbeat_json(&canary_chain, n);
            match canary.publish(&canary_topic, QoS::AtLeastOnce, true, body) {
                Ok(()) => canary_chain.lock().unwrap().note_canary_published(),
                Err(e) => {
                    canary_chain.lock().unwrap().broker_error =
                        format!("canary publish failed: {e}")
                }
            }
            n += 1;
            thread::sleep(Duration::from_secs(canary_interval));
        }
    });

    for notification in connection.iter() {
        match notification {
            Ok(Event::Incoming(Incoming::ConnAck(_))) => {
                {
                    let mut c = chain.lock().unwrap();
                    c.note_connect();
                }
                // Re-subscribe on every connect: this is the self-healing half.
                for topic in [
                    cfg.events_topic.clone(),
                    cfg.availability_topic.clone(),
                    cfg.canary_topic.clone(),
                ] {
                    match client.subscribe(&topic, QoS::AtLeastOnce) {
                        Ok(()) => chain.lock().unwrap().note_suback(&topic),
                        Err(e) => {
                            let mut c = chain.lock().unwrap();
                            c.broker_error = format!("subscribe {topic}: {e}");
                        }
                    }
                }
            }
            Ok(Event::Incoming(Incoming::SubAck(_))) => {
                chain.lock().unwrap().subacks += 1;
            }
            Ok(Event::Incoming(Incoming::Publish(publish))) => {
                let payload = String::from_utf8_lossy(&publish.payload).to_string();
                handle_publish(cfg, &publish.topic, &payload, &chain, &tx);
            }
            Ok(Event::Incoming(Incoming::Disconnect)) => {
                chain
                    .lock()
                    .unwrap()
                    .note_disconnect("broker sent DISCONNECT");
            }
            Ok(Event::Outgoing(Outgoing::PingReq)) => {}
            Ok(_) => {}
            Err(e) => {
                let mut c = chain.lock().unwrap();
                c.note_disconnect(&format!("{e}"));
            }
        }
    }
    Ok(())
}

fn handle_publish(
    cfg: &BrokerCfg,
    topic: &str,
    payload: &str,
    chain: &SharedChain,
    tx: &Sender<Detection>,
) {
    if topic == cfg.availability_topic {
        chain.lock().unwrap().note_frigate(payload.trim());
        return;
    }
    if topic == cfg.canary_topic {
        chain.lock().unwrap().note_canary_seen();
        return;
    }
    if topic != cfg.events_topic {
        return;
    }
    if let Some(mut d) = crate::frigate::from_mqtt(payload) {
        // The detection is handed to the queue; the poster thread is where it is recorded, because
        // that is where dedupe decides whether it is a detection the feed has actually seen. Noting
        // it here counted an event that the reconciliation pass had already posted as "received over
        // MQTT", which is the wrong answer to the question the detections link asks.
        d.via = "mqtt".into();
        let _ = tx.send(d);
    }
}

/// The heartbeat body.  Retained, so whoever subscribes later still gets it, and carrying the
/// counters means the topic is useful to a `mosquitto_sub` on the box with no code at all:
/// `sudo podman exec mqtt mosquitto_sub -t 'camera-feed/heartbeat' -C 1` is a readable answer to
/// "is the feed alive" at any moment.
fn heartbeat_json(chain: &Arc<Mutex<Chain>>, n: u64) -> String {
    let c = chain.lock().unwrap();
    common_json::emit(
        &common_json::object(vec![
            ("seq".into(), common_json::number_from_int(n)),
            (
                "unix".into(),
                common_json::number_from_int(common_ctime::now_unix()),
            ),
            (
                "events_seen".into(),
                common_json::number_from_int(c.events_seen),
            ),
            ("posted".into(), common_json::number_from_int(c.posted)),
            (
                "broker_connected".into(),
                common_json::boolean(c.broker_connected),
            ),
        ]),
        0,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn topics_are_routed_by_exact_name_and_nothing_else() {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let (tx, rx) = std::sync::mpsc::channel::<Detection>();
        let cfg = BrokerCfg {
            host: "127.0.0.1".into(),
            port: 1883,
            client_id: "test".into(),
            events_topic: "frigate/events".into(),
            availability_topic: "frigate/available".into(),
            canary_topic: "camera-feed/heartbeat".into(),
            canary_interval_s: 30,
        };

        handle_publish(&cfg, "frigate/available", "online", &chain, &tx);
        assert_eq!(chain.lock().unwrap().frigate_available, "online");

        handle_publish(&cfg, "camera-feed/heartbeat", "{}", &chain, &tx);
        assert_eq!(chain.lock().unwrap().canary_seen, 1);

        handle_publish(
            &cfg,
            "frigate/rack_corridor/status/detect",
            "ON",
            &chain,
            &tx,
        );
        assert_eq!(
            chain.lock().unwrap().events_seen,
            0,
            "a state topic is not a detection"
        );

        handle_publish(
            &cfg,
            "frigate/events",
            r#"{"type":"new","after":{"id":"1-a","camera":"rack_corridor","label":"person","start_time":10.0}} "#,
            &chain,
            &tx,
        );
        // Not counted here on purpose. The subscription delivers; the poster thread is where an
        // event is deduped and recorded, so "received" means "this feed has this detection", not
        // "a message arrived on the topic". Counting at delivery made a detection the
        // reconciliation pass had already posted look like one the subscription got.
        assert_eq!(chain.lock().unwrap().events_seen, 0);
        let d = rx.recv().unwrap();
        assert_eq!(d.camera, "rack_corridor");
        assert_eq!(d.via, "mqtt");
    }

    #[test]
    fn the_heartbeat_is_readable_without_a_client() {
        let chain = Arc::new(Mutex::new(Chain::new()));
        let body = heartbeat_json(&chain, 3);
        assert!(body.contains("\"seq\":3"));
        assert!(body.contains("broker_connected"));
    }
}
