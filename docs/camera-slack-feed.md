# The Slack camera feed: what it is, why it broke, and what now proves it works

**Doc owner for:** how a Frigate detection becomes a message in Slack's `#cameras`, and which links of that chain are measured. `machines/services1/services/camera-feed.nix` is the wiring and `crates/camera-feed/` is the program; this is the reasoning and the measurements.

## The headline

On 2026-12-13 the camera feed stopped needing Home Assistant. The trigger is still MQTT — Frigate publishes to it and that is the right glue — but the picture now comes from Frigate's own API and the post goes straight to Slack, and every link in the chain reports its own state on `/health`.

The reason this is worth a document is that the failure was **not** a camera failure and not an MQTT failure. It was a Python package that could not be downloaded, inside an integration that had nothing to do with cameras, and the symptom appeared in a Slack channel where nothing was watching.

## What the feed used to be

One Home Assistant automation, `/srv/homeassistant/automations.yaml`, id `1698506846499`, alias "Send Frigate Events to Doors Slack": MQTT trigger on `frigate/events`, two actions, each posting to `cameras` with a file URL from the Frigate **integration's** proxy view — `https://ha.int.leighhack.org/api/frigate/notifications/<id>/snapshot.jpg` and `.../thumbnail.jpg`.

Two things about that shape, both measured on the box rather than inferred:

- **Two messages per detection**, one "Event - … detected on camera …" and one "Object". That is why the channel historically got pairs.
- **`mode: single`, and the log it produced.** `journalctl -u podman-home-assistant` was full of `Send Frigate Events to Doors Slack: Already running`. That is not a bug — a single-mode automation skips a trigger while a previous run is still going — but it means the automation's throughput was bounded by the Slack upload, and the skip is invisible unless somebody reads the journal.

## What actually broke

`/api/frigate/notifications/<id>/snapshot.jpg` is a view registered by Home Assistant's **Frigate custom integration** (`custom_components/frigate/views.py`). It exists only if that integration loaded. It did not:

```text
ModuleNotFoundError: No module named 'hass_web_proxy_lib'
```

and the boot log says why, at 14:11 on 2026-12-12:

```text
Attempting install of hass-web-proxy-lib==0.0.8
Unable to install package hass-web-proxy-lib==0.0.8
Failed to fetch: https://wheels.home-assistant.io/musllinux-index/hass-web-proxy-lib/
Failed to fetch: https://pypi.org/simple/hass-web-proxy-lib/
```

The same boot killed `additional_ca` the same way: `Requirements for additional_ca not found: ['aiofiles==24.1.0']` (site-packages in the image has aiofiles 25.1.0 and HA's requirement check is an exact pin).

Meanwhile Frigate was, and stayed, fine:

```text
curl -m 8 -o /dev/null -w '%{http_code} %{content_type} %{size_download}\n' \
  http://127.0.0.1:5000/api/events/1797103317.623678-zwk7fa/thumbnail.jpg
200 image/jpeg 5136
```

while the Home Assistant path for the same event returned `404: Not Found`. **The image was available the entire time; the route to it was gone.**

The general rule this is an instance of: a service whose function depends on a package installed at boot from a public index has a startup dependency nobody declared. HA's own limits make it worse rather than better — `MAX_INSTALL_FAILURES = 3`, `PIP_TIMEOUT = 60`, and a failed install is logged and never retried — so a box that boots without reaching PyPI boots without its integrations until the next restart.

## The dependency fix, and why it is in the flake

`machines/services1/services/home-assistant.nix` now fetches the two pinned wheels at build time, unzips them into one store path, mounts it read-only at `/ha-deps` and sets `PYTHONPATH=/ha-deps`. Home Assistant's requirement check is `importlib.metadata.version(name)`, and `sys.path` is searched in order, so a dist-info directory ahead of site-packages satisfies the requirement without pip being called.

Measured in the container after the deploy:

```text
$ sudo podman exec home-assistant python -c "import importlib.metadata as m; print(m.version('hass-web-proxy-lib'), m.version('aiofiles'))"
0.0.8 24.1.0
```

and `curl http://127.0.0.1:8123/api/frigate/notifications/<id>/thumbnail.jpg` returns `200 image/jpeg 5904` again.

The pins are the versions the manifests name: `custom_components/frigate/manifest.json` requires `hass-web-proxy-lib==0.0.8` (and `titlecase==2.4.1`, already in the image), `custom_components/additional_ca/manifest.json` requires `aiofiles==24.1.0`. `hass-web-proxy-lib`'s metadata says `requires_python: <4.0,>=3.14.2` and the image's Python is 3.14.10 — checked before the line was written, because a wheel the interpreter cannot import is not a fix.

This does not put the camera feed back on Home Assistant. It makes HA's own Frigate entities and views work again, which matters for the automations that legitimately use HA (Open/Close notifications, the fabrication floodlights at sunset, the 3D-printer notifications), and it removes a boot-time network dependency from a box that is supposed to come back up after an outage.

## The new chain, link by link

`crates/camera-feed` runs on services1. Each link has a number that answers the question about it, and `/health` prints all of them:

| link | question | the number that answers it |
| --- | --- | --- |
| broker | is the MQTT connection alive? | `connects`, `last_connect`, `broker_error` |
| subscription | does anything published actually get delivered? | the retained `camera-feed/heartbeat` this process publishes is echoed back to its own subscription |
| frigate publisher | is Frigate's MQTT side alive? | the retained `frigate/available`, which Frigate sets to `online` when its client connects and `offline`/`stopped` when it does not |
| detections | are events reaching us? | `events_seen` over MQTT, compared against Frigate's events API inside the window the reconciliation pass just asked for |
| slack | can we post, and did we? | `auth.test`, the discovered channel id, `posted`, `post_failed`, `last_post` |
| attachment | did a **picture** arrive? | `attached` and `attach_failed`, counted apart from posts |
| full frame | did the **whole frame with the box on it** arrive, not just the crop? | `full_attached`, `full_missing_frigate` (the event had no snapshot), `full_missing_other` |

The last row is the one the old setup could not answer. `posted > 0` was true on 2026-12-12 while every picture in the channel was gone; a link that measures messages and a link that measures images are not the same link, and only the second one is what the channel is for.

**Why the canary is not decorative.** Detection messages on `frigate/events` are **not retained** — confirmed on the box: `mosquitto_sub -t frigate/events` after a reconnect sees nothing that happened while it was away. So a dead subscription and an empty room are the same observation from the outside. Publishing a retained heartbeat to a topic this process also subscribes to gives it a delivery proof that does not require anybody to walk past a camera. `CONNECT` succeeding is not delivery: for the whole outage in question the broker answered and the channel stayed empty.

**Why the reconciliation pass is not just "ask Frigate for recent events".** Two measurements decided its shape. Frigate's `since` parameter is **accepted and ignored**: `limit=3` with `since=0`, `since=<a year ago>` and `since=<100 s ago>` returned the identical three events — the newest stored detections, one of them 22 hours old. So the window is enforced in the client on `start_time`, not in the query string. Before that filter existed, the first run of this feed posted three messages about detections from the previous day. And because detection events are not retained, a reconnect in the middle of a detection loses it and no restart recovers it; the pass asks Frigate's API for the window it just defined and hands the results to the same queue the subscription feeds, with dedupe by event id, so the two paths cannot post the same detection twice.

**Two pictures, one message.** A detection is posted with the whole frame and the close-up. Frigate draws the bounding box itself; the feed asks for it explicitly rather than relying on the running config, which is why every snapshot URL carries `bbox=1`. Measured on event `1797235266.945416-c6ajdy` (a `person` on `woodwork`):

```text
snapshot.jpg?bbox=0        238075 bytes
snapshot.jpg?bbox=1        240472 bytes   → different bytes, so the rect really is on the frame
snapshot.jpg?bbox=1&crop=1  12429 bytes   300x300 around the box
thumbnail.jpg               4557 bytes   175x175, Frigate's stored crop, no box
```

`files.completeUploadExternal` takes a **list** of ids, so both frames ride on one message instead of the channel getting two entries. The frame is the point: a 300x300 crop of a coat rack cannot be argued with, and a false positive is only refutable when you can see what the detector thought the rest of the room was (`docs/frigate-false-positives-2026-11-12.md` owns the tuning). The reason this is a separate link and not a detail of the attachment link: `attached` can be true — a picture is in the message — while the frame the channel is for never arrived. `full_missing_frigate` counts events Frigate has no snapshot for (a fact about the event); `full_missing_other` counts frames the feed asked for and did not get (a fault in the feed), and only the second one makes the link `broken`.

**Silence is `idle`, not `ok`.** `/health` returns 200 for `ok` and `idle` and **503** when any link is broken — which is what makes it a gatus row rather than a page. A detection that exists in Frigate's API inside the window but never arrived is `broken`; a detection two days old is not, because the process never asked about it.

**The recovery was measured, not assumed.** Stopping `podman-mqtt.service` for 20 seconds made `/health` answer **503** with `mqtt broker` and `frigate publisher` both broken; starting it again brought the answer back to 200 with the *same process* — `camera-feed` never restarted, `connects` went from 1 to 2, and the subscription re-established itself. The retained heartbeat is what proves the second part: 30 published, 31 received, the extra one being the heartbeat the broker held for it across the gap.

## Slack upload: the sequence, and the three traps

`files.upload` is dead — it answers `{"ok":false,"error":"method_deprecated"}` — and `files.upload_v2` does not exist (404, measured from this box). The working sequence, proven against this workspace on 2026-12-13:

```text
POST https://slack.com/api/files.getUploadURLExternal   filename, length
  -> {"ok":true,"upload_url":"https://files.slack.com/upload/v1/…","file_id":"F…"}
POST <upload_url>  Content-Type: application/octet-stream, body = the bytes
  -> "OK - 5904"
POST https://slack.com/api/files.completeUploadExternal {"files":[{"id":"F…"}],"channel_id":"C…","initial_comment":"…"}
  -> {"ok":true,"files":[…]}
```

Three things that look like bugs in this code and are not:

- **`PUT` to the upload URL redirects.** A `PUT` returned `HTTP 302` with `Location: https://slack.com`; `POST` returns `OK - <n>`. A hand-written uploader that follows the redirect uploads nothing and reports success.
- **`files[0].filename` is refused.** The name belongs in step 1; step 3's object is only `{"id": …}`. Adding `filename` there returns `invalid_arguments`.
- **`"channel": "cameras"` in step 3 is a silent no-op.** Measured: the call returns `{"ok":true}`, posts nothing (`messages` is empty), and `files.info` on the uploaded file afterwards reports `shared_in: null` / `channels: []`. Slack took 5904 bytes and posted nothing, with every field green. That is the closest thing in this sequence to the 2026-12-12 failure mode — a success that produced no message — so the feed sends only `channel_id` and refuses to upload before it has one.

And the channel. `chat.postMessage` accepts a channel **name**; step 3 of the upload sequence does not. `#cameras` is private, the bot is in it (`conversations.info?channel=C09KCS3EGGN` answers `is_member: true`), but `conversations.list` returns 47 channels without it and `conversations.info?channel=cameras` answers `channel_not_found`. So the id has to be **discovered**, not looked up: every successful `chat.postMessage` response carries the `channel` it landed in, the first text post of a run teaches the process the id, and the detections after it carry pictures. The first detection of a run is text-only. `--channel-id` exists for a bot whose scopes make even that impossible; it is not set here, because discovery works.

End-to-end proof, with a synthetic event published to the broker while the feed was in probe mode (a real Frigate event id, so the image came from Frigate and not from a test file): `1 event(s) seen over MQTT`, `image for 1797160206.201687-64soib: 5904 bytes from thumbnail`, `posted person on workshop … with a picture`, `attachment: 1 detection(s) posted with a picture, 0 without`, `verdict ok`. The probe was pointed at `test-area-2` rather than `#cameras` so a test does not look like an alert, and the message was deleted afterwards.

## Ordering

`camera-feed.service` is `after` and `wants` `podman-mqtt.service` and `podman-frigate.service`, not `requires`: `common/containers.nix` gives every container the never-give-up policy, so a broker that is momentarily down is retried by its own unit, and a hard dependency here would take camera-feed's restart policy out of its own hands. The process does not need the broker at the instant systemd starts it — rumqttc reconnects inside its own loop — but starting it before the broker exists produces a startup full of connection errors that look like the fault being fixed.

The broker's image is pinned (`docker.io/eclipse-mosquitto:2.1.4-alpine`) rather than `:latest`, because `:latest` is a moving target on a box whose nightly `update-containers.timer` re-pulls and restarts running containers. The running broker reported `mosquitto version 2.1.4` and `latest`'s amd64 manifest digest matched that of `2.1.4-alpine`, so the pin names the thing already running. There is no 8883 listener on this broker (measured 2026-11-02), which is why `rumqttc` is built with `default-features = false`: its default `use-rustls` pulls `tokio-rustls` and `aws-lc-sys` — a C build with cmake — for a TLS client that has nothing to connect to.

## Reading it without the binary

These are `127.0.0.1` recipes, so they are typed **on services1** — `hostname` first (rule 27), and `common/hosts.nix` maps every box's own name to `127.0.0.2`, so asking another box for `127.0.0.1:8101` answers nothing.

```bash
just camera-feed-links        # the six links, one line each
just camera-feed-status       # the same as JSON
just camera-feed-heartbeat    # the retained canary, straight off the broker
curl -s http://127.0.0.1:8101/            # the table a person can read
curl -s http://127.0.0.1:8101/metrics     # Prometheus, scraped by job `camera-feed`
```

`common/monitoring-endpoints.nix` checks `/health` every 60 s, so a 503 pages in Slack the way every other outage here does.

The same numbers reach Grafana and Prometheus. `machines/services1/services/observability.nix` scrapes job `camera-feed` on 8101 every 60 s; `machines/services1/services/monitoring-dashboards.nix` has a "Cameras · the Frigate to Slack feed" board at `grafana.int.leighhack.org/d/cameras` with the chain gauge, the broken-link count, detections seen, pictures attached, posts-without-a-picture, and a broker-reconnect line. The rules file carries two alerts: `CameraFeedChainBroken` on `camera_feed_broken_links > 0` for 5 minutes, and `CameraFeedPicturesNotArriving` on `camera_feed_posts_total > 5 and camera_feed_attachments_total == 0` for 30 minutes — the 2026-12-12 shape, stated as an expression.

**Why the alert is on `camera_feed_broken_links` and not `camera_feed_chain_ok`.** `chain_ok` is 1 only when the verdict is `ok`, so it is 0 on a quiet day when nothing has been detected — an empty building is `idle`, not a fault. Alerting on it would page every night. `broken_links` counts links whose verdict is actually `broken`, which is the only state that means something is wrong. Both are exported; the rule uses the second.

## Open

- The feed posts one message per detection. Whether a detection should also be visible on the Frigate page or the status dashboard is not decided; `docs/follow-ups.md` owns undecided items.
- The Home Assistant automation is deleted, not parked: `/srv/homeassistant/automations.yaml` is runtime state the flake does not touch, and removing it is a manual edit on the box. It is gone as of 2026-12-13 — the file parses, 18 automations remain, and the id `1698506846499` is not in it. `git log` on that file is the record if it is ever wanted back.
