# camera-feed

Frigate detections in Slack's `#cameras`, with the whole chain measured inside the process.

Run on services1. `docs/camera-slack-feed.md` owns why this exists — the 2026-12-12 outage where Home Assistant's Frigate integration could not install `hass-web-proxy-lib` and the channel silently went quiet; this file is what the binary does and how to look at it.

## Verbs

```bash
camera-feed run                      # the feed: subscribe, reconcile, post, serve /health
camera-feed probe --window 20        # run the chain for 20 s, print the verdict, exit 1 if broken
camera-feed check --window 10        # the same, without the HTTP server
```

`run` is what systemd starts. `probe` is the one a person runs during an incident: it answers "is the feed working" without needing a detection to happen, because the subscription is tested by echoing a retained heartbeat to itself.

One detection is one Slack message with two attachments: `frigate-<camera>-<id>-full.jpg` (the whole frame, with Frigate's bounding box drawn on it) and `frigate-<camera>-<id>-close.jpg` (the crop around the box). Both are fetched from Frigate, not from Home Assistant.

## Flags and their defaults

| flag | default | what it decides |
| --- | --- | --- |
| `--broker` | `mqtt.int.leighhack.org` | the broker the crate dials; the flake passes services1's address from `common/hosts.nix` |
| `--frigate` | `http://10.3.1.20:5000` | where the thumbnail and the reconciliation pass come from |
| `--channel` | `cameras` | Slack channel, by name; the id is resolved at start-up |
| `--channel-id` | empty | an id, if the bot's scopes make resolution impossible (see below) |
| `--channel-id-file` | empty | where a discovered id is cached so a restart does not lose it |
| `--full-frame` | `true` | attach the whole frame with Frigate's box drawn on it alongside the close-up |
| `--cooldown` | `120` | seconds per camera+label before another message is worth sending |
| `--canary-interval` | `30` | heartbeat publish interval, retained |
| `--broker-port` | `1883` | plain MQTT; there is no 8883 listener on this broker |
| `--events-topic` / `--availability-topic` / `--canary-topic` | `frigate/events` / `frigate/available` / `camera-feed/heartbeat` | the three topics the chain reads and writes |
| `--reconcile` | `60` | how often to ask Frigate's API for the detections in the last window |
| `--grace` | `300` | how long silence may last before `/health` calls the subscription broken |
| `--bind` / `--health-port` | `0.0.0.0` / `8101` | the health page |

The token comes from the environment (`SLACK_BOT_TOKEN`, injected by systemd's `EnvironmentFile` from `/run/secrets/slack_agent_env`). It is never printed.

**The channel id has to be discovered, not looked up.** `conversations.list` returns this workspace's 47 channels and `#cameras` is not among them; `conversations.info?channel=cameras` answers `channel_not_found`, while `conversations.info?channel=C09KCS3EGGN` answers with the channel and `is_member: true`. `chat.postMessage` accepts the **name** and its response carries the **id**, so the feed learns the id from its first post and — with `--channel-id-file` — writes it to disk so the next restart starts with it. Without an id, `post_image` refuses to upload rather than perform the silent no-op Slack's `channel` field allows, and the detection is posted as text with the reason in the text.

## What `/health` means

```bash
curl -s http://127.0.0.1:8101/health | python3 -m json.tool
curl -s http://127.0.0.1:8101/            # the same thing as a table, for a human
curl -s http://127.0.0.1:8101/metrics     # Prometheus text
```

`/health` is 503 when any link is broken, 200 otherwise. The states are `ok`, `idle` (no detections, and Frigate's API agrees there were none), `unknown` (a link has not yet been observed) and `broken`. **`idle` is not `ok`** — a feed that has never seen a detection has not proved anything, which is precisely the claim the old setup could not make.

There are seven links, not five. `slack` answers "can this bot reach Slack and did a message land"; `attachment` answers "did the **picture** land", counted from `attached` and `attach_failed`. They are separate because on 2026-12-12 the first was true and the second was false, and a monitor that only asked the first one reported a working feed. And a detection now carries two pictures — the full frame and the crop — so `attachment` ("a picture arrived") is not the same claim as `full frame` ("the frame the channel is for arrived"); both can be true of a message that has a thumbnail in it.

**`broken` is present tense.** A link is broken when its *streak* of consecutive failed attempts is non-zero, not when its lifetime failure counter is. On 2026-12-14 one upload to `files.slack.com` failed at 18:44 and `full_missing_other > 0` held `/health` at 503 for the rest of the process's life, gatus paging every minute on a feed that had posted 76 flawless frames since. The totals are still printed in the detail — they are facts — but they cannot set the state. `docs/camera-slack-feed.md` owns the whole story.

Uploads are retried: three attempts, 2 s and 4 s apart, and only when the request never got an answer (transport error, 5xx, 429). A Slack that says `invalid_arguments` is refused on the first try.

`detections` counts an event **once per id, from whichever path delivered it**. The reconciliation pass is a safety net, not a rival: an event that arrived over the API and was posted is an event the feed got. Recording only MQTT deliveries made every API recovery look like a missing one, and once the subscription went quiet the gap check read Frigate's newest event against "nothing, ever" and held the link broken while the channel filled with pictures.

## Reading it without the binary

The heartbeat is retained, so a `mosquitto_sub` on the box is a readable answer at any moment:

```bash
sudo podman exec mqtt mosquitto_sub -t 'camera-feed/heartbeat' -C 1
```

## Tests

```bash
cargo test -p camera-feed      # 33 tests: payload parsing, verdict rules, dedupe, cooldown, the window, the health socket, the channel-id cache, which failures are worth retrying, and that a recovered detection is not a gap
```

The verdict rules are the part worth testing, because they are the part a reader can disagree with: `frigate_has_a_recent_event_we_never_received` is the failure this crate was written for, `an_event_outside_the_window_is_not_evidence_of_a_gap` is the false positive that rule would produce if it were written naively, and `a_transient_full_frame_failure_recovers_on_the_next_detection` is the latch that paged for six hours on 2026-12-14.
