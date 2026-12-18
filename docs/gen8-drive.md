# GEN8-NAS: the SAS drive that got past every alert

**Host:** GEN8-NAS (`192.168.49.23`) — **Pool:** `sas-24tb`, RAIDZ1 of four HP
MB8000JFECQ 8 TB SAS drives — **Status:** pool DEGRADED since 2026-12-07, one
vdev UNAVAIL, zero data errors, still serving and still snapshotting/syncing.

TL;DR: a drive has been reporting `SMART Failure: Data channel impending
failure` in the journal since **2026-11-20**, and Prometheus *had* its SMART
numbers every 120 seconds the whole time — **no alert rule could read them**,
because the `smart` alert group only knows ATA attributes and a metric name the
exporter never emits. On top of that, since the box rebooted on 2026-12-18 the
exporter itself has been returning HTTP 500 on every scrape (upstream
`smartctl_exporter` 0.15.0 bug), so the SMART feed is now gone entirely. Both
were fixed in this repo on 2026-12-18.

## The drive

| | |
| --- | --- |
| Vendor/product | HP MB8000JFECQ, rev HPD2, 8 TB, 7200 rpm, SAS (SPL-4) |
| Logical Unit id (the stable identity) | `0x5000c50086865043` |
| Serial | `ZA16G6B30000R726CETN` |
| ZFS vdev it held | `wwn-0x5000c50086865043-part1` → vdev id `470717093740910194` |
| Current pool state | `UNAVAIL — label is missing or invalid` (the drive is still attached and still partitions; ZFS can no longer read its label) |
| Linux device name | **not stable.** `/dev/sdb` today, `/dev/sde` on 2026-12-01, `/dev/sdb` in the Nov journal. Always key on the LU id / WWN, never the letter. |

`zpool status sas-24tb` right now:

```
state: DEGRADED
scan: scrub repaired 0B in 06:07:31 with 0 errors on Mon Dec 14 06:14:21 2026
  raidz1-0    DEGRADED
    wwn-0x5000c5008678c97b  ONLINE   (ZA16CXAZ)
    wwn-0x5000c500867b8f2f  ONLINE   (ZA16DKAK)
    470717093740910194      UNAVAIL  was /dev/disk/by-id/wwn-0x5000c50086865043-part1
    wwn-0x5000c500a6b6af17  ONLINE   (ZA1D36D8)
errors: No known data errors
```

## Timeline (as far as the journal and Prometheus retention reach)

| When | Evidence |
| --- | --- |
| 2026-09-18 20:55 | Journal start. `scrutiny-collector-metrics` logs `smartctl returned an error code (4)` for **all four** SAS drives — exit 4 is normal here, smartmontools' ATA-specific queries don't work on SCSI. Not a signal. |
| 2026-11-20 15:13:47 | **First smartd failure**: `Device: /dev/sdb, SMART Failure: Data channel impending failure data error rate too high`. 4,058 such smartd lines since, ~144/day. |
| 2026-11-20 15:20 | `smartctl -H` exit status moves 4 → **8**. smartmontools bit 3 = "SMART status check returned DISK FAILING". This is the first hard machine-readable failure signal. |
| 2026-12-07 02:41 | `zfs_pool_health{pool="sas-24tb"}` flips 0 → 1 in Prometheus: the pool went DEGRADED, the vdev lost its ZFS label. |
| 2026-12-14 06:14 | Scrub finished: `repaired 0B … with 0 errors`. The RAIDZ1 is carrying the missing member with no data damage. |
| 2026-12-18 17:10 | GEN8 rebooted. The Oct-17 system generation became the running one, and with it `smartctl_exporter` **0.15.0** — the long-running exporter process had still been executing the 0.14.0 binary from generation 21 (its journal lines differ: `readjson.go:150` before, `readjson.go:149` after). Every scrape since returns HTTP 500. |

`sanoid` snapshots and the `syncoid` push to N40L-NAS have continued throughout.

## What the drive actually reports

Same query, same flags the exporter uses, all four members, 2026-12-18:

| | bad drive `…865043` | `…a6b6af17` | `…8678c97b` | `…867b8f2f` |
| --- | --- | --- | --- | --- |
| SMART health | `Data channel impending failure data error rate too high` (`asc=5d, ascq=32` = failure predicted) | OK | OK | OK |
| smartctl exit status | **8** | 0 | 0 | 0 |
| Grown defect list | **1919** | 1 | 0 | 0 |
| Uncorrected read errors | **439** | 0 | 0 | 0 |
| Read errors corrected by ECC (delayed) | 1668 | 0 | 0 | 0 |
| Start–stop cycles | 783 | 75 | 237 | 136 |
| GB read | 1,720,740 GB (≈1.72 PB) | 1,747,381 | 1,753,177 | 2,023,475 |
| Temperature | 44 °C | 45 | 45 | 44 |

The comparison is the point: the siblings of the same model, in the same cage, on
the same HBA, read 1.7–2.0 PB with **zero** uncorrected errors and **zero**
defects. This drive is the outlier on every counter.

**Drive or cable?** Not a link problem: `lsiutil` shows the drive linked at
6.0 Gbps on phy 0, and reads from it succeed and are byte-reproducible (`dd` of
128 KiB and 500 MiB, twice, identical md5). What the drive won't do is
background/SMART self work — `smartctl` prints `scsiPrintBackgroundResults
Failed [device not ready]`. A servo/media fault the drive itself predicts, not a
cabling fault.

## Why monitoring missed it — two independent failures

### 1. The alert rules could not see SCSI/SAS drives (the real blind spot)

The SMART data **was** in Prometheus. Over the retention window (Dec 4 → Dec 18)
`smartctl_device_smart_status{device="sde",instance="gen8-nas.grafton.lan"}` was
`0` at every 120-second scrape, and
`smartctl_scsi_grown_defect_list{device="sde"}` was pinned at `1919` — and
nothing fired, because the `smart` rule group in `hosts/N100-NAS/monitoring.nix`
was:

- `smartctl_device_smart_healthy == 0` — **that metric does not exist** in
  `smartctl_exporter`; the metric is `smartctl_device_smart_status`. So
  `SMARTDeviceUnhealthy` has never fired anywhere on the fleet.
- `Reallocated_Sector_Ct` / `Current_Pending_Sector` / `Offline_Uncorrectable` /
  `.*Error.*` attribute rules — these are **ATA** attribute names. SCSI/SAS
  drives expose no attribute table at all, so these series never exist on
  GEN8-NAS or N40L-NAS.
- `ZFSScrubErrors` referenced `zfs_pool_scrub_errors_total`, which the nixpkgs
  ZFS exporter does not expose either — a rule that can never fire.

Meanwhile `ExporterDown` never helped: the exporter answered 200 with real
metrics, so `up` was 1 the whole time.

### 2. Since 2026-12-18 the SAS exporter is dead: upstream `smartctl_exporter` 0.15.0

`curl http://192.168.49.23:9633/metrics` returns:

```
An error has occurred while serving metrics:

16 error(s) occurred:
* collected metric smartctl_verify_errors_corrected_by_rereads_rewrites label:{name:"device" value:"sdb"} gauge:{value:0} with unregistered descriptor Desc{fqName: "smartctl_verify_errors_corrected_by_rereads_rewrites", ...}
… (4 SCSI devices × 4 verify gauges)
```

The exporter added SCSI `verify` gauges in 0.15.0 (PR #306) but never
registered their descriptors in `Describe()`. Go's Prometheus registry rejects
unregistered metrics, and the error aborts the **entire** scrape — so any host
with a SCSI/SAS disk loses *all* SMART metrics, not just the verify ones. This
is upstream issues **#406 / #305 / #417** (fix proposed in PR **#397**); as of
2026-12-18 the fix is **not** in the released 0.15.0 nor in master, so bumping
nixpkgs will not fix it.

Why it bit GEN8 only on 2026-12-18: generations 19–21 ran exporter **0.14.0**
(no verify gauges, so no error). The Oct-17 generation (22) has 0.15.0 but only
became the *running* system when the box rebooted on 2026-12-18. N40L-NAS hit
the same wall earlier — AlertManager has had `ExporterDown` for
`n40l-nas … smartctl` since 2026-12-11, and there is no `smartctl_*` series from
it anywhere in the 15-day retention.

Also worth noting: `smartd` (which *did* catch the drive) is not configured
anywhere in this repo — the nixpkgs `services.scrutiny` module enables
`services.smartd` as a side effect. So on GEN8 the journal and Scrutiny saw the
failure; Grafana never had a chance.

## What was changed in the repo (2026-12-18)

1. **`common/patches/smartctl_exporter-describe.patch`** — four lines that
   register the verify descriptors in `Describe()`, applied fleet-wide by the
   new `smartctl-exporter-overlay` in `flake.nix` (the nixpkgs module has no
   `package` option for this exporter — `ExecStart` hardcodes
   `pkgs.prometheus-smartctl-exporter` — so the overlay is the hook). The
   `grep` guard makes the patch self-disabling once upstream ships the fix.
   Verified before deploying: the patched binary serves 407 metric lines with
   no errors, including
   `smartctl_device_smart_status{device="sdb"} 0`,
   `smartctl_device_smartctl_exit_status{device="sdb"} 8`,
   `smartctl_read_total_uncorrected_errors{device="sdb"} 439`.
2. **`hosts/N100-NAS/monitoring.nix`** — the `smart` group rewritten for both
   families: `smartctl_device_smart_status == 0`, exit status ≥ 8 (4 is the
   normal SCSI baseline), SAS counters (`read_total_uncorrected_errors`,
   `scsi_grown_defect_list`, plus 24 h `increase()` rules for "actively
   deteriorating"), temperature filtered on `temperature_type="current"`, ATA
   rules kept for the ATA boxes, and two `absent(...)` guards that alert when an
   exporter is up but serving **no** SMART metrics — the exact failure mode that
   hid this drive. The impossible `ZFSScrubErrors` rule is gone (with a comment
   saying why).
3. `hosts/GEN8-NAS/monitoring.nix` carries a pointer to this doc.

Deploying the fix needs a rebuild of **GEN8-NAS** and **N40L-NAS** (patched
exporter) and **N100-NAS** (alert rules). Remember `sudo nixos-confirm` on
N100-NAS (autoRollback).

## Checking the drive today

```sh
# identity + health, keyed on the LU id (device letters move between boots)
sudo smartctl -H /dev/disk/by-id/wwn-0x5000c50086865043
sudo smartctl -i /dev/disk/by-id/wwn-0x5000c50086865043   # error counter log

# what smartd saw, and when
journalctl -u smartd | grep -i "SMART Failure"

# is the SMART feed alive at all?
curl -s http://192.168.49.23:9633/metrics | grep -E 'smartctl_(device_smart_status|scsi_grown)'
```

Replacement plan: the drive is a 2017 HP MB8000JFECQ with 1919 grown defects,
439 uncorrected reads and 783 start-stop cycles; RAIDZ1 has three healthy
members, so the pool is readable and the scrub is clean, but there is no
redundancy headroom left on that stripe. `zpool replace` once a spare is in
hand (the vdev's label is gone, so re-attaching the same drive is not a
recovery path).
