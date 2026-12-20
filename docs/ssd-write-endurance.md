# How much a box writes, what its drive reports, and what the flake does about it

This file owns the measurement and the decisions that come out of it. Read it before changing a log level, a journald setting, a boot-loader option, or an exporter. The numbers are `gw`'s, taken on 2026-12-20, and the fleet table is read off each box's own `smartctl_exporter` on the same day.

## How the write rate is measured, and what it says

`/proc/diskstats` counts writes at the block layer. The tenth field on the `sda2` line is the cumulative sectors written, and it resets at every boot, so one boot gives one clean window:

```bash
uptime                      # how long the counters have been running
grep ' sda2' /proc/diskstats   # $10 = sectors written since boot
```

`gw` ran 19 h 50 min with 10,621,256 sectors written to `sda2`: 5.44 GB, or **6.6 GB a day**. Short windows agree with the long one (30 s: 1.9 MB, 60 s: 4.7 MB), so the rate is steady rather than a burst.

The drive does not read that as wear. `smartctl -a /dev/sda` on the router reports `Media_Wearout_Indicator 99` (1 % used) after 1551 power-on hours, 0 reallocated sectors, 0 uncorrectable errors, 255 spare blocks untouched, and a temperature of 32 °C. One point of that indicator costs about 426 GB of host writes. At 6.6 GB a day the indicator runs out in roughly 18 years. **The router's SSD is not being thrashed.**

Do not use `Total_LBAs_Written` for that arithmetic. On this Micron it reads 8,598,386,026 LBAs — 4.4 TB — against 426 GB of host writes counted at the block layer over the same 1551 hours. Vendor counters of this kind count internal rewriting as well, and the disagreement is a factor of twelve. The wear indicator and the block-layer count are the two numbers worth acting on, and they answer different questions: one is the drive's remaining life, the other is what the network actually sends it.

## Where the writes come from

Journal lines are the volume, and `gw`'s journal carries 131,712 lines in 24 hours:

| unit | lines in 24 h |
| --- | --- |
| `gatus` | 65,275 |
| `headscale-start` | 18,794 |
| `nginx` | 13,439 |
| `dnsmasq-dhcp` | 11,051 |
| `systemd` | 8,566 |
| `tailscaled` | 5,657 |

Gatus writes one INFO line for every endpoint it checks, and it checks 46 endpoints once a minute. Half of the router's journal is that one line.

The journal on disk is 3.9 GiB across 68 files, against systemd's own cap of about 4 GiB. nginx's access log is a file already: 26 MB since the last rotation, 325 MB for the previous week, so roughly 46 MB a day. Its error log went to stderr, which on NixOS means journald, and every probe of an upstream that does not answer produced one journal line there.

The amplification from a log line to a sector is not one to one. Stopping `gatus` for ten minutes took the drive's writes from 41 MB to 32 MB — 22 % of the total, from a service whose text is a few megabytes a day. journald writes through mmap and ext4 rewrites whole blocks, so a line costs far more than its bytes. The mechanism is not measured here; the effect is, and it is large enough that cutting lines is the lever.

## What changed on 2026-12-20, and why

| change | where | effect |
| --- | --- | --- |
| gatus runs at `GATUS_LOG_LEVEL=warn` | `machines/gw/gatus.nix` | removes the 65,275 verdict lines a day. The alert, the board and every gatus warning or error stay |
| nginx writes its error log to `/var/log/nginx/error.log` | `machines/gw/http.nix` | 13,439 journal lines a day become a sequential file in a directory logrotate already owns |
| headscale logs at `info`, not `debug` | `machines/gw/headscale.nix` | 155 lines a day, and no request line is lost |
| the boot menu keeps 20 generations | `common/base.nix` | bounds `/boot/loader/entries` and the kernel/initrd files the loader garbage-collects |
| `gw` runs the exporters every other box runs | `machines/gw/default.nix`, `machines/gw/firewall.nix`, `machines/services1/services/observability.nix` | the router's own drive is on the dashboard instead of only at a console |

The ESP was the concrete risk. On 2026-12-20 `gw`'s `/boot` held 185 entries in `/boot/loader/entries` and 11 kernel/initrd files in `/boot/EFI/nixos`: 354 MB of a 1022 MB partition. Entries are 523 bytes each; a kernel/initrd pair is about 59 MB. The entry count is noise. The file count is what fills the partition, and `systemd-boot-builder.py` garbage-collects those files only for the generations the menu keeps, so an unlimited menu is an unbounded ESP. `configurationLimit = 20` is the upstream option for exactly this, and 20 generations is far past what `system.autoRollback` and `common/confirm-generation.sh` need: both work from the running generation and `system-good`, and activating a generation writes its entry again.

The three gatus rows for `3d-1`, `3d-2` and `3d-3` went at the same time. Those names are in no DNS table and answer nothing, so the rows were red from the day they were written. The print servers are `3d-blue` (10.3.14.62) and `3d-lime` (10.3.14.61), and they are off more often than they are on, so a reachability row for them would be red by design. Their state is measured where it can be: `moonraker-exporter` polls their APIs, and the print-server dashboard and alerts read those series.

## What did not change, and why

**journald retention stays as it is.** `SystemMaxUse` bounds the bytes stored, not the bytes written: the write rate follows the number of entries journald receives, not the size of the archive it keeps. Cutting the cap to 1 GiB would shorten the history the fleet quotes — `docs/` cites journal readings weeks and months old — for no measured reduction in writes. Anyone who wants to revisit it must measure writes with the cap in place, not assume it.

**`gw` keeps no swap and trims weekly.** Both are already true and both reduce work for the drive; neither needs a change.

## The fleet, from each box's own exporter

Read on 2026-12-20 from `:9633` on each machine. `percentage_used` is the drive's own figure for its write life.

| box | drive | `percentage_used` | bytes written | power-on | temperature |
| --- | --- | --- | --- | --- | --- |
| `gw` | Micron MTFDDAK256TDL 256 GB (SATA) | no `percentage_used`; wear indicator 99/100 | 5.44 GB counted at the block layer in 19.8 h | 1551 h | 32 °C |
| `services1` | SK hynix BC511 256 GB | 5 | 40.6 TB | 115 days | 37 °C |
| `services2` | Kingston SA2000M 250 GB | 5 | 10.3 TB | 319 days | 40 °C |
| `services3` | SK hynix PC601 512 GB | 56 | 184 TB | 4.9 years | 44 °C |
| `aibox` | Samsung SSD 990 PRO 1 TB | 1 | 15.4 TB | 114 days | 71 °C |

`services3` is the box to plan around, not the box to worry about today: 56 % of the drive's reported write life is gone, but spare capacity is 100 %, media errors are 0, and the drive is 44 °C. The action is a replacement in the hardware plan. `aibox`'s 71 °C is inside that drive's operating limit (82 °C) and is the GPU box running hot, not the drive failing.

`gw` had no exporter before 2026-12-20, so its row is the only one assembled from a console `smartctl` run. After the deploy it comes from the same socket as every other box.

## Re-verify

```bash
# write rate: sectors written since boot, divided by uptime
grep ' sda2' /proc/diskstats | awk '{print $10*512/1000000 " MB since boot"}'
uptime

# journal volume: the per-unit counts, before and after a change
journalctl -S -24h --no-pager | grep -oE ' gw [a-z0-9_.-]+\[' | sort | uniq -c | sort -rn | head

# gatus is quiet, and still alerts
systemctl show gatus.service -p Environment --value      # GATUS_LOG_LEVEL=warn
curl -s -o /dev/null -w '%{http_code}\n' https://gatus.int.leighhack.org   # 200

# nginx errors are in the file, not the journal
sudo tail -5 /var/log/nginx/error.log
journalctl -u nginx -S -2h --no-pager | wc -l            # expect near zero

# the boot menu is bounded
ls /boot/loader/entries | wc -l                          # at most 20
du -sh /boot/EFI/nixos; df -h /boot | tail -1

# the router's drive is on the dashboard
curl -s http://10.3.1.1:9633/metrics | grep -v '^#' | grep smartctl | head
```

A gatus row can still be proved to fail: stop the service the row dials, watch Slack for the alert, start it, and watch for the resolved message. The journal is no longer where that trail lives.
