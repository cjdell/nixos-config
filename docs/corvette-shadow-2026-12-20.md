# The corvette shadow on aibox (2026-12-20)

`machines/aibox/corvette-shadow.nix` runs upstream `corvette-nvr` beside Frigate. The point is not to replace Frigate; it is to measure, on the same cameras, what a second recorder costs and what it can see. This doc holds the numbers. The module header holds the contract.

## What is running

Seven cameras, the seven Frigate feeds that are on the air. `cam8` is off the air, so it is absent rather than failing. `main_space`, `social_space`, `woodwork`, `workshop`, `workshop_corridor` are Hikvision; `cnc` is OpenIPC on `cam7`; `pi_room` is thingino on `cam5`. Every camera has `roles: [record, detect]`, `decode: true`, `hwaccel: vaapi` and `mobilenet: true`. Detection runs at 5 fps, motion `contour_area: 20`, retention 1 day.

The pin is upstream main `2eb5d10`. Nothing here is forked: the flake fetches `luizbon/corvette-nvr` from GitHub and Crane builds it with its own `Cargo.lock`. It shares nothing with `crates/`.

Two things are deliberately not set:

* **`frigate_mqtt` is unset.** Corvette's compat publish writes the `frigate/events` topic. Published into `mqtt.int` it would be indistinguishable from Frigate's own events for Home Assistant and for `crates/camera-feed`. A comparison needs two event streams, not one.
* **No object filters.** Upstream `main` has no `objects` key. `cjdell/corvette-nvr` PR #180 adds it. Until it merges, the per-label floors we measured against Frigate cannot be expressed in this config.

## The two startup failures, and what they teach

**One: the model is not in the config's own directory.** Corvette loads `mobilenet.tflite` from the directory holding the YAML it is given (`config_dir` in `bins/corvette-nvr/src/lib.rs`), opens it with `NOFOLLOW` and refuses it unless the sha256 matches the pinned `138a58d0bf37fa48f86669c0978f8b60fdd465942bbd17faf9ff750f75a1c432`. A `writeText` puts the YAML in a store directory with nothing beside it. The unit then logs `Cannot start recording: cannot load pinned mobilenet.tflite`, restarts five times in ten seconds, hits `start-limit-hit`, and the activation exits 4. `/run/current-system` had already become the new generation, `nixos-confirm` never ran, `system-good` stayed on the previous one, and `auto-rollback.timer` rebooted the box. That is AGENTS.md rule 4's worst shape, reached by a service nobody depends on.

**Two: an absolute storage path is refused.** `child()` in `bins/corvette-nvr/src/recording.rs` passes every storage path through `confine_relative_path` (`crates/corvette-security/src/path_guard.rs`), which rejects absolute paths outright. `directory: /var/lib/corvette-shadow/recordings` gives `cannot open recording storage`. The directory is relative to the config file, so the unit installs the config and the model into its `StateDirectory` and `directory: recordings` means `/var/lib/corvette-shadow/recordings`.

**And the small one:** the first copy leaves the store's read-only mode (0444) on the file. A plain `cp` on the next start cannot reopen it, the control process exits 1, and the unit fails. `install -m 0644` writes a fresh file each start.

Read back the rendered unit before trusting any of this: `systemctl cat corvette-shadow`.

## Measured on aibox, 2026-12-20

Steady state, seven cameras:

| | corvette (aibox) | Frigate (services1) |
| --- | --- | --- |
| cameras on air | 7 | 9 |
| CPU, sustained over 120 s | ~108 % of a core | ~130 % (`podman stats`) |
| RSS | ~0.59 GB | ~5.76 GB |
| decode | VA-API, radeonsi | go2rtc + QSV |
| detector | MobileNet SSD, CPU, tract | Coral TPU |
| recordings | fMP4, ~13 s segments, SQLite index | fMP4, `/mnt/cameras/storage` |

**VA-API does not work on aibox out of the box, and the reason is a loader path, not the GPU.** `hwaccel: vaapi` with nothing else logs `hardware decode unavailable; falling back to software CPU decode codec=H264 stage=Library`. NixOS does not put `libva` or mesa's `radeonsi_drv_video.so` on the system loader path. Naming both in the unit's `LD_LIBRARY_PATH` fixes it, and the log then reads `opened VA-API H264 decoder on "/dev/dri/renderD128"` for all seven cameras. The same seven-camera config, run twice for 120 s each: 212.6 % CPU and 582 MB with CPU decode, 108.2 % CPU and 480 MB with VA-API. **That is why the unit sets `LD_LIBRARY_PATH` explicitly**: without it the rig measures CPU decode and the comparison with Frigate's QSV decode is meaningless. Note `pkgs.libva` is a multi-output package and bare `pkgs.libva` is the `-dev` output, which has no `lib/` directory at all — `pkgs.libva.out` is the one with the `.so`.

Recording volume, from `index.sqlite`:

```
camera            segments  MB      GB/day
workshop_corridor   587    3057      27.3
social_space        634    1634      14.6
main_space          582    1198      10.7
workshop            585    1156      10.3
woodwork            562     836       7.5
cnc                 245     516       4.6
pi_room             511     335       3.0
```

About 78 GB per day for seven cameras. Frigate's own continuous recordings for 2026-12-20 were 133 GB for nine cameras on the NAS. Disk on aibox is 423 GB free, and retention is 1 day, so the shadow is not a disk problem.

A bounded two-camera test at 16:00 UTC, 60 s, `/proc` thread accounting:

| config | fps | MobileNet | CPU |
| --- | --- | --- | --- |
| CPU decode only | 1 | off | 0 % |
| CPU decode only | 5 | off | 39 % |
| CPU decode + inference | 5 | on | 123 % |
| VA-API decode + inference | 5 | on | 91 % |

MobileNet inference on the CPU is the part that costs: inference alone adds ~84 % of a core for two cameras. `/sys/class/drm/card0/device/gpu_busy_percent` read 0 during the VA-API run, so the GPU is not saturated; the decode is real but cheap.

### The decode and inference numbers, read from corvette itself

`serve` binds a loopback HTTPS API only when the config has an `https` section. Put a self-signed chain and key under the config directory, run `init-admin`, log in and read `/api/stats`. One 160 s run over all seven cameras, from aibox:

```
camera            decoded frames   decode_dropped   fallback   inference runs   detections
main_space              512                0          no                7            6
workshop                513                0          no                5            5
workshop_corridor      1245                3          no                8            4
social_space             25                0          no                0            0
woodwork                 10                0          no                0            0
```

Totals: 61 inference runs in 160 s, 41 detections, **~320 ms per inference**. `decode_dropped` was 0 on every camera except `workshop_corridor` (3), so decode keeps up; inference is the limit, and it only runs on motion samples. `eco_keyframe_idle` is on by default, so a quiet camera decodes only keyframes: `camera_fps` reported 10 Hz for main_space and 25 Hz for workshop_corridor because those had motion.

A Coral TPU runs the same class of model in tens of milliseconds. **The CPU MobileNet in corvette is roughly an order of magnitude slower per frame than Frigate's Coral**, and that is the real gap to close before corvette can carry nine cameras on one box.

Segment integrity: every segment probed with `ffprobe` is a valid H264 file at the camera's native resolution (main_space: 3840x2160, 12.08 s). Coverage of the first 72 minutes was broken by the two activation failures below — the recorder was not running, so nothing was recorded.

### The same hour, both recorders

Hour 17:00–18:00 on 2026-12-20, seven cameras, from Frigate's own directories on the NAS and corvette's index:

| camera | corvette MB/h | Frigate MB/h | corvette seconds covered | Frigate segments |
| --- | --- | --- | --- | --- |
| workshop_corridor | 1106 | 1300 | 3213 | 360 |
| social_space | 716 | 845 | 3228 | 359 |
| main_space | 508 | 623 | 3212 | 361 |
| workshop | 404 | 501 | 3214 | 360 |
| cnc | 280 | 483 | 2023 | 197 |
| woodwork | 291 | 372 | 3202 | 360 |
| pi_room | 133 | 156 | 2773 | 175 |
| **total** | **3438** | **4280** | | |

Frigate's segments are 10 s, corvette's are ~13 s. Both cover the hour on the wired cameras. Frigate writes ~25 % more bytes per hour for the same streams. `cnc` and `pi_room` are the two unstable feeds for **both** systems: Frigate's watchdog logged 2612 `pi_room` and 110 `cnc` ffmpeg crashes in the same six hours, corvette logged 93 and 85 stalls.

## What the shadow cannot yet do

`object_timeline` and `custom_events` are both 0, and every `recording_segments` row has `motion_count = 0`. Nothing in the live path writes those columns: `analysis.rs` sets `tracker: None`, and no caller of `append_timeline` exists outside `corvette-api` and the tests. Motion gating and MobileNet inference run (the CPU numbers above prove it), and their counts land in `DecodeStats`, but they never reach the index. Until PR #180 lands and the tracker is wired, the shadow proves ingest, decode, motion gating and recording. It does not prove object detection, and a Frigate replacement claim cannot be made from it.

## Reading it back

```
systemctl status corvette-shadow
sudo sqlite3 /var/lib/corvette-shadow/recordings/index.sqlite \
  'select camera_id, count(*), sum(segment_size_bytes) from recording_segments group by camera_id;'
systemctl show corvette-shadow -p CPUTime -p MemoryCurrent
journalctl -u corvette-shadow --since "-1 h" | grep -cE 'status=Stalled|worker failed'
```

The unit is a comparison rig, not a service anyone dials. It publishes nothing, serves no HTTP, and has no public port.

Decode and inference numbers need a second instance in a scratch directory with an `https` block (`port: 8971`, `certificate: tls/chain.pem`, `private_key: tls/key.pem`, both regular files under the config directory) and an `init-admin` password. Then `curl -sk -c cookie -X POST https://127.0.0.1:8971/api/login` and `curl -sk -b cookie https://127.0.0.1:8971/api/stats` return `decode_dropped`, `decode_fallback`, `inference_runs` and `inference_us` per camera. The deployed shadow has no `https` section, so it exposes no API.

## What still has to be measured before any replacement claim

1. **Detection throughput.** Frigate's Coral answers in tens of milliseconds; corvette's CPU MobileNet took ~320 ms per run here. Nine cameras at 5 fps on one CPU is the number that decides whether corvette can replace Frigate, and it is not yet measured on the box with the GPU that matters.
2. **Detection events.** Nothing writes `object_timeline`. Until the tracker is wired, corvette cannot produce the events Home Assistant and `crates/camera-feed` consume.
3. **`services1` itself.** The swap, if it happens, happens on the box that holds the NAS mount, the UniFi controller, the MQTT broker and the PBX. The shadow on aibox says nothing about what corvette does beside those.
