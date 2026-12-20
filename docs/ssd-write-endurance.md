# Write endurance, log volume, and the router's boot partition

Router SSDs in this network get no attention until one fails. The router is the machine that cannot be down, so its drive is the one worth measuring. This file is the measurement and the changes that came out of it, not a general theory of SSDs.

Measured on `gw` on 2026-12-20. Re-verify with the commands at the bottom.

## The measurement, and what it is not

`/proc/diskstats` counts the sectors the block layer hands to the device. For `sda2` on `gw` on 2026-12-20 that was 13,012,064 sectors — 6.66 GB — across 23 h 26 min of uptime: about 6.8 GB a day. Short windows on the same box read between 0.8 GB/day and 6.8 GB/day, so the cumulative figure is the one to trust and a 30 s sample is not a rate.

That number is **host writes to the device**. It is not NAND wear. Wear is what the drive's own indicator reports: on this Micron `Media_Wearout_Indicator` read 99 of 100 after 1,561 power-on hours, while the block layer had written 6.7 GB in a single day. One point of that indicator costs roughly 420 GB of host writes at that rate. Do not do arithmetic with `Total_LBAs_Written`: on this drive it reads 5488, in a unit smartctl does not state, and it does not reconcile with the block layer. Trust the indicator, not the counter.

The drive is not the problem. The boot partition was.

## What writes, in order

`gw` has no swap, ext4 with `relatime`, and a weekly `fstrim`. The writes come from logs.

Ranked by journal lines in 24 h on `gw`, 2026-12-20, before the change:

| Service | Journal lines in 24 h |
| --- | ---: |
| `gatus` | 65,275 |
| `headscale-start` | 18,794 |
| `nginx` | 13,439 |
| `dnsmasq-dhcp` | 11,051 |
| `systemd` | 8,566 |
| `tailscaled` | 5,657 |
| everything else | 27,640 |

Total: 131,712 lines, and the journal holds 3.9 GB of them — systemd's own cap, reached in under two days. Stopping `gatus` for ten minutes took the drive's write rate from 41 MB to 32 MB in that window, so journal volume is a real share of the writes, not a rounding error.

nginx's access log is a separate stream: 756 KB in a 20 min window, about 54 MB a day, rotated weekly.

## What changed

| Change | Where | Effect |
| --- | --- | --- |
| `gatus` runs at `GATUS_LOG_LEVEL=warn` | `machines/gw/gatus.nix` | the per-check verdict line stops being written. The board page and the Slack alert are unaffected: the alert is sent by the process, not by its logger |
| nginx error log goes to a file | `machines/gw/http.nix` | errors stop going through journald, and land in `/var/log/nginx/error.log`, which logrotate already manages |
| `headscale` logs at `info`, not `debug` | `machines/gw/headscale.nix` | the debug lines stop. INFO still logs requests |
| boot entries capped at 20 | `common/base.nix` | bounds `/boot/loader/entries` and the kernel/initrd files the boot builder copies |
| `gw` runs the exporters every other box runs | `machines/gw/default.nix`, `machines/gw/firewall.nix`, `machines/services1/services/observability.nix` | the router's node, systemd and SMART metrics reach Prometheus, read by services1 only |
| three dead gatus rows deleted | `common/monitoring-endpoints.nix` | `3d-1.int`, `3d-2.int` and `3d-3.int` are in no DNS table, so the board checked names that resolve to nothing. The print servers are measured by `moonraker-exporter` instead, and the board cannot show them as green |

After the switch, the journal rate on `gw` was 1,392 lines in an hour — about 33,000 a day, down from 131,712. Drive writes over the same settled window were 5.57 GB/day against 6.8 GB/day before. Lines fell by about 75 %, bytes by about 18 %: journald writes fixed-size blocks and ext4 journals its own metadata, so cutting the entry count helps, but it does not scale one-for-one. journald retention stays at systemd's default, because the fleet quotes journal history and the cap is already reached.

The log level does not control the alert path. Proof from the same day: a copy of the live config with `webhook-url` pointed at a local listener and `failure-threshold: 1` posted 6 alert bodies while running at `GATUS_LOG_LEVEL=warn`. The verdict lines went, the messages did not.

## The boot partition

`gw`'s ESP is 1,022 MB. Before the change it held 185 files in `/boot/loader/entries`, 11 kernel and initrd files in `/boot/EFI/nixos` (118 MB), and 354 MB of the partition (35 %).

Each generation adds an entry, and the boot builder copies a kernel and an initrd for every generation it keeps. With no limit the ESP fills, and a router that cannot boot is not a router. `boot.loader.systemd-boot.configurationLimit = 20` is set in `common/base.nix`, and the same activation applied it: 20 entries, 113 MB of boot files, 114 MB used (12 %).

`common/confirm-generation.sh` finds the boot entry by scanning the entries for the current generation's store path, so the limit does not break the rollback pointer. The auto-rollback unit writes its own boot entry on a rollback, inside the limit.

## Fleet SMART state, from the SMART exporter

Every machine that imports `common/exporters.nix` publishes SMART; `gw` did not import it, so the router's drive was invisible to Prometheus. It is now scraped by services1 on ports 9100, 9558 and 9633.

| Box | Drive | Own wear figure | Written | Temperature |
| --- | --- | --- | --- | --- |
| `gw` | Micron MTFDDAK256TDL, 256 GB SATA | wear indicator 99 of 100 | no percentage series; 6.8 GB/day at the block layer | 32 °C |
| `services1` | SK hynix BC511, 256 GB | 5 % used | 40.6 TB | 37 °C |
| `services2` | Kingston SA2000M8250G, 250 GB | 5 % used | 10.3 TB | 40 °C |
| `services3` | SK hynix PC601, 512 GB | 56 % used | 184 TB | 44 °C |
| `aibox` | Samsung SSD 990 PRO, 1 TB | 1 % used | 15.4 TB | 71 °C |
| `services4` | not measured | SSH unreachable on 2026-12-20: `No route to host` | — | — |

`services3` is the box to plan a replacement for: 56 % of its rated write life spent, 100 % spare blocks still available, 0 media errors. Nothing is failing. The number is a schedule, not an alarm.

`machines/services1/services/observability.nix` carries two alert rules for these series: `DriveWearHigh` at `smartctl_device_percentage_used > 80`, and `DriveWearIndicatorLow` when a `Media_Wearout_Indicator` falls below 20 of 100. The second rule exists because `gw`'s Micron publishes no percentage series, so no single rule covers the fleet.

## What deliberately did not change

- journald retention: `SystemMaxUse` limits stored bytes, not bytes written. Reducing it removes history that every incident read in `docs/follow-ups.md` depends on, and does not make journald write less.
- nginx access logging: it is the record the front door is built on, and it rotates weekly with `rotate 4` and compression.
- The Nix GC stays at 30 days with `keep-outputs = true`. The store is read-mostly, and the weekly `nix-store --gc` is not a write source worth trimming.
- `common/store-hygiene.nix` still checks for store paths modified after registration. That is a correctness guard, and it writes nothing.

## Re-verify

```bash
# writes the device has actually seen, since boot
grep ' sda2' /proc/diskstats                     # field 10 = sectors written

# journal volume, and who produces it
journalctl --disk-usage
journalctl -S -24h --no-pager | wc -l
journalctl -S -24h --no-pager | grep -oE ' gw [a-z0-9_.-]+\[' | sort | uniq -c | sort -rn

# the boot partition
ls /boot/loader/entries | wc -l                  # 20, not 185
du -sh /boot/EFI/nixos
df -h /boot

# the router's own SMART series, and services1 reading it
curl -s http://127.0.0.1:9633/metrics | grep -E 'smartctl_device_(temperature|power_on_seconds)|Media_Wearout'
ssh leigh-admin@services1 'curl -s -m 8 http://10.3.1.1:9633/metrics | head -3'
```
