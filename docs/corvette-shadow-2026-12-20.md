# The corvette shadow on aibox (2026-12-20)

The services3 preview and its 2026-12-24 measurements are in `docs/corvette-shadow-services3-2026-12-24.md`.

`machines/aibox/corvette-shadow.nix` runs upstream `corvette-nvr` beside Frigate. The point is not to replace Frigate; it is to measure, on the same cameras, what a second recorder costs and what it can see. This doc holds the numbers. The module header holds the contract.

## What is running

Eight cameras: the eight Frigate feeds that are on the air. `main_space`, `social_space`, `woodwork`, `workshop`, `workshop_corridor` are Hikvision; `cnc` is OpenIPC on `cam7`; `pi_room` and `cam8` are thingino on `cam5` and `cam8`. Every camera has `roles: [record, detect]`, `decode: true`, `hwaccel: vaapi` and `mobilenet: true`. Detection runs at 5 fps, motion `contour_area: 20`, retention 1 day.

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

Steady state, eight cameras, measured from the unit's cgroup over 120 s:

| | corvette (aibox) | Frigate (services1) |
| --- | --- | --- |
| cameras on air | 8 | 9 |
| CPU, sustained | ~116 % of a core | ~130 % (`podman stats`) |
| RSS | ~0.58 GB | ~5.76 GB |
| decode | VA-API, radeonsi | go2rtc + QSV |
| detector | MobileNet SSD, CPU, tract | Coral TPU |
| recordings | fMP4, ~13 s segments, SQLite index | fMP4, `/mnt/cameras/storage` |

**VA-API does not work on aibox out of the box, and the reason is a loader path, not the GPU.** `hwaccel: vaapi` with nothing else logs `hardware decode unavailable; falling back to software CPU decode codec=H264 stage=Library`. NixOS does not put libva or mesa's `radeonsi_drv_video.so` on the system loader path. Naming both in the unit's `LD_LIBRARY_PATH` fixes it, and the log then reads `opened VA-API H264 decoder on "/dev/dri/renderD128"` for every camera. The same seven-camera config, run twice for 120 s each: 212.6 % CPU and 582 MB with CPU decode, 108.2 % CPU and 480 MB with VA-API. Seven cameras with VA-API and inference off cost 19.2 % of a core, so decode is nearly free and inference is the whole bill. **That is why the unit sets `LD_LIBRARY_PATH` explicitly**: without it the rig measures CPU decode and the comparison with Frigate's QSV decode is meaningless. Note `pkgs.libva` is a multi-output package and bare `pkgs.libva` is the `-dev` output, which has no `lib/` directory at all — `pkgs.libva.out` is the one with the `.so`.

Recording volume, one hour, from `index.sqlite`, against Frigate's own directories for the same hour (18:00–19:00 UTC):

| camera | corvette MB/h | Frigate MB/h | corvette coverage |
| --- | --- | --- | --- |
| workshop_corridor | 1339 | 1300 | 99.8 % |
| social_space | 870 | 819 | 99.9 % |
| main_space | 613 | 618 | 99.9 % |
| workshop | 481 | 493 | 99.7 % |
| cnc | 384 | 458 | 68.0 % |
| woodwork | 342 | 338 | 95.9 % |
| pi_room | 151 | 183 | 87.0 % |
| **total (7 feeds)** | **4181** | **3791** | |

`cam8` joined the shadow mid-hour, so it has no comparable row yet. On the wired Hikvision feeds corvette records the same hour with the same coverage and within a few percent of Frigate's byte count. The two WiFi feeds, `cnc` and `pi_room`, are the ones that fall short — and Frigate's watchdog logged 2612 `pi_room` and 110 `cnc` ffmpeg crashes in the same six hours, so the shortfall is the radio, not the recorder.

Two later full hours, eight cameras, same method: 21:00 corvette 4994 MB against Frigate 5327 MB; 22:00 corvette 5123 MB against Frigate 5377 MB. Coverage on the five wired cameras was 99.1-100.3 % in both hours. `cnc` recorded 66-73 % and `pi_room` 82-85 % in the shadow, and Frigate lost those same feeds to its own watchdog. Recording parity holds on every feed that stays up.

### The decode and inference numbers, read from corvette itself

`serve` binds a loopback HTTPS API only when the config has an `https` section. Put a self-signed chain and key under the config directory, run `init-admin`, log in and read `/api/stats`. One 240 s run on aibox, 2026-12-20 19:10 UTC:

```
camera            motion samples   inference runs   inference busy   detections
main_space              1158               61              277           49
workshop                1158               13              220           17
workshop_corridor       1181               17              220            6
pi_room                   49                0                2            0
```

(The raw JSON of that call is in `/home/leigh-admin/Projects/corvette-work/corvette-stats-sample.json`.)

Totals: 94 inference runs in 240 s, 66 detections. `decode_dropped` was 0 or 1 on every camera, so **decode keeps up**. Inference does not: `main_space` produced 1158 motion samples in 240 s and only 61 of them reached the model, with 277 counted as `inference_busy`.

`inference_us` is the duration of the last successful run, not a sum, so read it directly: main_space's last MobileNet run took 2,236,666 µs. An offline probe of the pinned model on aibox (`/home/leigh-admin/Projects/corvette-work/inference-latency.txt`) measures load 0.209 s, first call 2.210 s, and five warm calls at 2.192-2.200 s. A 100x100 crop and a full 1280x720 crop cost the same: the graph always runs at 300x300. So one inference occupies the shared model for about two seconds.

That is the design, not a bug. `pipeline.rs` loads **one** MobileNet for the whole box, and `Worker::submit` in `bins/corvette-nvr/src/analysis/live.rs` takes it with `try_lock_owned()`: if the model is already running, the crop is dropped and `inference_busy` is incremented. One model, one inference at a time, for every camera. Across the 240 s window, 755 crops were dropped this way and 94 ran.

**That is the real gap between corvette and Frigate here, and it is not decode.** Decode on the iGPU is nearly free. Detection throughput is the wall, and the numbers are in the next section.

Segment integrity: every segment probed with `ffprobe` is a valid H264 file at the camera's native resolution (main_space: 3840x2160, 12.08 s). Segments overlap by 1 s at the boundary, which is why the coverage sums above come out just under 100 % rather than over it. The first 72 minutes were broken by the two activation failures above: the recorder was not running, so nothing was recorded.

Eight cameras write about 4.2 GB per hour, so about 100 GB per day against a 389 GB free disk with 1-day retention. A retention pass runs every 60 s in `pipeline.rs`; a segment's tier is decided by `motion_count`, `has_detection` and `has_alert`, and all three are 0 in the live path, so every segment is treated as plain continuous. That is the retention engine working correctly on data nobody writes. Over 34,908 segments written by the live path, `motion_count > 0` is 0 rows, `object_count > 0` is 0 rows, `has_detection` is 0 and `has_alert` is 0. `segment_file.rs:25` builds every row with the four flags at zero, and no `UPDATE` on `recording_segments` exists in `crates/corvette-storage/`. Reported upstream as [#191](https://github.com/luizbon/corvette-nvr/issues/191).

The reaper itself works. At 18:00 UTC on 2026-12-21 the index held 47,996 segments in 118 GB, the oldest segment started 24.0 h earlier, and 10 rows straddled the 24 h line because they started before it and ended after it. Disk free was 245 GB. Coverage at that hour, measured against Frigate for 17:00 UTC, was 4549 MB for corvette against 4848 MB for Frigate, with corvette ahead on six of the eight feeds.

## The throughput wall, in one line

Corvetty's live detector sustains **0.4 detections per second for the whole box**. Frigate's Coral does 5 fps on nine cameras. Decode is not the problem: with inference off, the seven wired feeds cost 19 % of a core and 480 MB. Detection is the problem.

### Where the accelerator actually is

The Coral is on `services1`, not on `aibox`. `lspci` on services1 shows `02:00.0 System peripheral: Global Unichip Corp. Coral Edge TPU`, `/dev/apex_0` is present, and `lsmod` shows `gasket 143360 6 apex`; `machines/services1/configuration.nix` installs `pkgs.linuxKernel.packages.linux_6_18.gasket` because the running kernel's own package set has no gasket driver. `aibox` has no Coral at all, so the shadow has never had an accelerator to use.

Measured on services1 (`docs/frigate-false-positives-2026-11-12.md` §3–§4): the Coral runs the 300² ssdlite in **8.87 ms**, about 113 inferences/s, and Frigate uses about 37 % of that. The same model through tract on aibox takes **2181 ms**. That 250-fold difference is the replacement gap, and a CPU pool closes only part of it.

There is a pure-Rust Edge TPU runtime, [theohmwoa/coral-rs](https://github.com/theohmwoa/coral-rs) (Apache-2.0, hardware-verified bit-identical to `libedgetpu`), but it is **USB only**: its own table lists M.2/PCIe as out of scope. The instruction stream, CSR registers and DMA model it builds are the chip and would carry over; the DFU flash and bulk-endpoint transport would not, because a PCIe Coral is reached through the `gasket` kernel driver's ioctls on `/dev/apex_0`, not through USB. Anyone who wants Coral in corvette should ask upstream first: REQ-DET-006 puts vendor NPU plugins behind REQ-DET-005's sandboxed out-of-process IPC detector, and that boundary is the shape upstream designed for this.

The ceiling scales with model instances, not cameras, because `pipeline.rs` loads a single MobileNet and `Worker::submit` serialises it with `try_lock_owned()`. An offline probe that loads N copies of the pinned model and runs them in parallel on aibox measured 0.47 inferences/s (1 instance), 0.93 (2), 1.87 (4), 3.33 (8), 4.37 (12) on the 12-core Ryzen 5 6600H, at about 31 MB per instance and 30 s of CPU per 30 s of wall time per instance. Twelve cores buy about 4 detections per second for the box. Nine cameras at 5 fps need 45. A pool is safe: `Arc<TypedRunnableModel>` is `Sync`, twelve instances on one shared graph gave 4.37 inferences/s, and twelve concurrent runs on distinct perturbed inputs produced output bit-identical to each input's own serial run. Upstream tracks this as [#193](https://github.com/luizbon/corvette-nvr/issues/193).

So the replacement decision is not "does corvette run on this box" — it does, cheaply. It is "can corvette detect fast enough", and with the shipped CPU MobileNet it cannot. Closing that gap needs a detector backend upstream already lists as requirements: ONNX Runtime with a GPU/NPU path (#52), vendor NPU plugins (#56), or the adaptive crop/micro-batch cropper (#51). A pool of CPU model instances is the cheapest first step and is worth a PR.

`corvette-nvr mobilenet-operators crates/corvette-inference/fixtures/coral`, added upstream in #188, attributes a warm call node by node. On aibox, five warm calls: graph 2217 ms, unaccounted 0.6 ms. `OptMatMul` alone is 1812 ms, 81.7 % of the graph. Six of the 47 matmul calls have output `m=512, n=19` and take 661.7 ms together, 29.8 % of the graph. Every one of them dispatches to `avx2_mmm_i32_8x8`; the box has no AVX512 or VNNI, so tract has no wider int32 kernel to pick. `Add`, `Min`, `Sub`, `Mul`, `Max`, `Im2col`, `QSumB` and `QScale` together account for the remaining 242 ms. That is the shape upstream's [#189](https://github.com/luizbon/corvette-nvr/issues/189) is aimed at.

Upstream's answer to that issue, [PR #190](https://github.com/luizbon/corvette-nvr/pull/190), batches the six pointwise layers' spatial rows into one `n` axis. Measured on aibox with the same command, three runs each, mean of five warm calls:

| layout | warm wall | OptMatMul | the six layers |
| --- | --- | --- | --- |
| direct | 2207.8 ms | 1810.0 ms | `m=512 n=19`, 660.2 ms |
| coalesced | 2062.3 ms | 1683.9 ms | `m=512 n=361`, 534.9 ms |

Model load 211 ms vs 216 ms, kernel still `avx2_mmm_i32_8x8`, unaccounted 0.63 ms vs 0.61 ms, two detections in every call of both layouts. The six layers lose 19 % and the whole wall loses 6.6 %. Run spread was 12 ms on the direct side and 9 ms on the coalesced side, so the gap is not noise. It is a real win, and it is not enough: 6.6 % of 2.2 s is still 2.05 s per detection.

Upstream's acceptance test for this is **three matched uninstrumented pairs**, and #190 reported only one. On aibox the other two are there, and they all point the same way. Warm wall medians, five warm calls per run:

| pair | direct | coalesced | change |
| --- | ---: | ---: | ---: |
| 1 | 2266.12 ms | 2147.03 ms | −5.26 % |
| 2 | 2275.97 ms | 2126.11 ms | −6.58 % |
| 3 | 2354.42 ms | 2176.90 ms | −7.54 % |

Pooled over the 15 warm calls per layout, 2274.62 → 2147.03, −5.61 %. The two layouts do not overlap at all: every direct value lies in 2256.12–2384.04 ms and every coalesced value in 2109.76–2220.95 ms. Two detections in each of the 30 calls. I posted the whole table on #189.

## What the shadow cannot yet do

`object_timeline` and `custom_events` are both 0, and every `recording_segments` row has `motion_count = 0`. Nothing in the live path writes those columns: `analysis.rs` sets `tracker: None`, and no caller of `append_timeline` exists outside `corvette-api` and the tests. Motion gating and MobileNet inference run (the CPU numbers above prove it), and their counts land in `DecodeStats`, but they never reach the index. Until PR #180 lands and the tracker is wired, the shadow proves ingest, decode, motion gating and recording. It does not prove object detection, and a Frigate replacement claim cannot be made from it.

## Reading it back

```
systemctl status corvette-shadow
sudo python3 -c "import sqlite3; d=sqlite3.connect('/var/lib/corvette-shadow/recordings/index.sqlite'); print(d.execute('select camera_id,count(*),sum(segment_size_bytes) from recording_segments group by camera_id').fetchall())"
journalctl -u corvette-shadow --since "-1 h" | grep -cE 'status=Stalled|worker failed'
```

One hour of bytes on each side, so the comparison is reproducible without a script. Corvetty, on aibox:

```sh
sudo python3 -c "
import datetime, sqlite3
d = sqlite3.connect('/var/lib/corvette-shadow/recordings/index.sqlite')
day, hour = '2026-12-20', 21
lo = int(datetime.datetime.strptime(day + ' %H', '%Y-%m-%d %H').timestamp())
hi = lo + 3600
for cam, n, b in d.execute('select camera_id, count(*), sum(segment_size_bytes) from recording_segments where start_time_s >= ? and start_time_s < ? group by camera_id', (lo, hi)):
    print(cam, n, b // 1048576, 'MB')
"
```

Frigate, on services1:

```sh
ssh 10.3.1.20 "sudo du -b /mnt/cameras/storage/recordings/2026-12-20/21 | tail -1"
```

There is no `sqlite3` on aibox; `python3` is, and its standard library has `sqlite3`.

`/home/leigh-admin/Projects/corvette-work/compare-hour.py <date> <hour>` does the whole hour on both sides: it sums corvette's `recording_segments` rows for the window from the aibox index, unions the segment spans to get coverage, and counts Frigate's segment files over ssh. Frigate names its files `MM.SS.mp4`, so the script reads the start time from the name and treats each as 10 s. Two hours, eight feeds each:

| hour (UTC) | corvette MB | corvette cover | Frigate MB | Frigate cover |
| --- | --- | --- | --- | --- |
| 2026-12-21 04 | 5240 | 75.4 % – 100.6 % | 5419 | 66.8 % – 99.8 % |
| 2026-12-21 05 | 5348 | 78.6 % – 100.4 % | 5512 | 51.6 % – 99.2 % |
| 2026-12-21 07 | 5261 | 74.5 % – 100.4 % | 5416 | 35.4 % – 99.8 % |

`compare-day.py <date>` sums a whole UTC day on both sides. For 2026-12-21 up to 09:00, corvette wrote 54.20 GB across 18,232 segments and Frigate 56.56 GB across 21,110; the ratio per camera is 0.84 to 1.05, and the only cameras above 1.0 are `social_space` (1.05) and `pi_room` / `workshop_corridor` (1.00). Corvetty's segments are about 13 s with a 1 s overlap, Frigate's are 10 s, so corvette writes fewer files for the same wall-clock hour.

A whole day, 2026-12-21 up to 14:40 UTC, 14.7 h of it, all eight feeds side by side:

| camera | corvette segs | corvette GB | corvette cover | Frigate segs | Frigate GB | Frigate cover |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| cam8 | 5130 | 13.09 | 98.9 % | 5264 | 14.84 | 99.7 % |
| cnc | 2733 | 8.90 | 77.2 % | 3835 | 9.73 | 72.7 % |
| main_space | 4391 | 8.99 | 99.9 % | 5262 | 9.41 | 99.7 % |
| pi_room | 2653 | 1.85 | 62.4 % | 3422 | 3.28 | 64.8 % |
| social_space | 4866 | 14.99 | 97.1 % | 5259 | 14.93 | 99.7 % |
| woodwork | 3895 | 6.27 | 91.5 % | 4804 | 6.55 | 91.0 % |
| workshop | 4396 | 7.01 | 99.9 % | 5262 | 7.43 | 99.7 % |
| workshop_corridor | 4360 | 25.20 | 98.3 % | 5263 | 25.69 | 99.7 % |
| **total** | **23 431** | **86.30** | | **24 304** | **91.86** | |

Corvetty writes 6 % less and holds coverage within a percentage point of Frigate on every feed except `social_space` (97.1 % against 99.7 %) and `cam8` (98.9 % against 99.7 %). On the two WiFi feeds it is within 3 points of Frigate, and both recorders lose the same 25–38 % of the day to the radio.

Corvetty writes about 3 % less and covers more of the hour on every feed except `pi_room` and `cnc`, where both recorders lose the stream. The feeds corvette covers better are the ones Frigate drops, and the reason is visible in the Frigate log. Over the 3 h window ending 2026-12-21 09:00 UTC, `docker logs frigate --since 3h` printed `Ffmpeg process crashed unexpectedly for pi_room` 2,324 times and `... for woodwork` 785 times. The corvette shadow logged 108 `Stalled` and 22 `Offline` transitions for `pi_room` in the same window, and 23 and 17 for `woodwork`. Both recorders see the same unstable feeds; corvette's ingest restarts far less often and keeps more of the hour. Hour 06 gives 83.4 % coverage for `pi_room` on corvette against 51.2 % on Frigate, and 78.8 % against 66.3 % for `woodwork`; hour 07 gives 86.2 % against 35.4 % and 78.8 % against 62.6 %.

Over 24 h the same asymmetry holds on the restart count alone: Frigate's watchdog crashed ffmpeg for `pi_room` 21,740 times, `woodwork` 4,131 times and `cnc` 220 times. Corvetty's supervisor restarted the camera worker 182, 143 and 50 times. Corvetty treats a gap as `Stalled` first and only then `Offline`, so a short pause does not kill the session; Frigate's ffmpeg exits and the watchdog starts a new process.

The unit is a comparison rig, not a service anyone dials. It publishes nothing, serves no HTTP, and has no public port.

Decode and inference numbers need a second instance in a scratch directory with an `https` block (`port: 8971`, `certificate: tls/chain.pem`, `private_key: tls/key.pem`, both regular files under the config directory) and an `init-admin` password. Then `curl -sk -c cookie -X POST https://127.0.0.1:8971/api/login` and `curl -sk -b cookie https://127.0.0.1:8971/api/stats` return `decode_dropped`, `decode_fallback`, `inference_runs` and `inference_us` per camera. The deployed shadow has no `https` section, so it exposes no API.

## What still has to be measured before any replacement claim

1. **Detection throughput.** Measured on aibox: one pinned MobileNet instance runs 2224 ms, so one camera gets 0.45 detections/s. Twelve instances on the twelve cores reach 4.37 inferences/s for the whole box, and the speedup stops rising past eight. Frigate's ssd-mobilenet-v2 on the Coral answers 8.87 ms per inference, a ceiling of 113/s, and its own stats report 37 % of that. So corvette's CPU path is roughly **27× slower than the accelerator Frigate is actually using**, and about 4× the throughput Frigate's own detection rate needs. That gap is the number that decides whether corvette can replace Frigate, and it is an inference problem, not a decode problem: with inference off the whole eight-camera shadow costs 116 % of a core. Closing it needs a real accelerator backend (upstream #52 and #56) or a pool of model instances (upstream #193), not more cameras.
2. **Detection events.** Nothing writes `object_timeline`, and every live segment row has `motion_count = 0`, `object_count = 0`, `has_detection = false` and `has_alert = false`. Tiered retention therefore has nothing to tier on, and the reaper keeps every segment for `continuous_days`. Upstream tracks this as #191. Until the tracker is wired, corvette cannot produce the events Home Assistant and `crates/camera-feed` consume.
3. **`services1` itself.** The swap, if it happens, happens on the box that holds the NAS mount, the UniFi controller, the MQTT broker and the PBX. The shadow on aibox says nothing about what corvette does beside those.
