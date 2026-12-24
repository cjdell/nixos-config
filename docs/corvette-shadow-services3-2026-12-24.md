# The corvette shadow on services3 (2026-12-24)

`machines/services3/corvette-shadow.nix` is a temporary preview. It runs while `aibox` is down.

The module pins merged upstream commit `40b149e5d7326342e08ee8876a07c88290e08bb1` from PR #180. It records the same eight cameras as the old aibox rig. It uses CPU decode and the pinned MobileNet model. It leaves `frigate_mqtt` unset. Corvette and Frigate events stay separate.

This is a build, recording and benchmark preview. It is not a replacement claim. PR #180 config-only. Live per-label tracking remains issue #183. Detection throughput still needs work.

## Deployment receipt

The services3 generation is `/nix/store/fzwj47qjs7f7q40afv2rv2l3h2kwd2aw-nixos-system-services3-27.05.20261216.dab4bb3`. The switch and confirmation ran in one shell invocation. All four generation pointers agree. `corvette-shadow.service` is active.

The rendered unit starts `corvette-nvr serve /var/lib/corvette-shadow/corvette-shadow.yaml`. The config and `mobilenet.tflite` are installed in `/var/lib/corvette-shadow`. The recording index has rows for all eight cameras. No `frigate_mqtt` key is present.

## Measured preview

The 120-second cgroup sample at 00:50:30 UTC measured 3.828 CPU cores. The cgroup memory counter rose from 1.034 GB to 1.217 GB. At 00:53:23 UTC, that counter was 1.352 GB. At 01:18 UTC, `ps` reported 0.58 GB process RSS while the cgroup counter was 4.34 GB. The counter is not a process-RSS measurement. The service remained active. The index held 274 segments and 795,790,319 bytes at 00:53:23 UTC.

| camera | segments in the sample |
| --- | ---: |
| cam8 | 37 |
| cnc | 15 |
| main_space | 31 |
| pi_room | 30 |
| social_space | 34 |
| woodwork | 30 |
| workshop | 31 |
| workshop_corridor | 31 |

`podman stats frigate --no-stream` on services1 measured 129.14% CPU and 5.586 GB RSS. These numbers come from different hosts and decode paths. They do not prove parity or replacement.

`pi_room` reported `Stalled` at 00:47:57 and 00:51:35 UTC. It returned to `Online` four seconds later each time. The H.264 format-parameter warnings were non-fatal. Further radio and recording checks are still needed.

## Read back

`systemctl status corvette-shadow.service` shows the live unit. `journalctl -u corvette-shadow.service` shows stream status. The SQLite index is at `/var/lib/corvette-shadow/recordings/index.sqlite`.

The next product gate is issue #183: effective per-label filters must reach live analysis. Detection events and throughput must pass before any Frigate replacement decision.
