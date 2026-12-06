# Storage migration — single-partition layout (2026-12-06)

> **Resume point.** Read *Current state*, then continue at the first unchecked
> box. Every destructive step is gated behind a verified copy. Nothing on
> either disk has been repartitioned yet.

## Target layout

| drive | target |
| --- | --- |
| **Crucial P3** `nvme1n1` (slow, 931.5G) | one ext4 partition → `/home` |
| **WD_BLACK SN770** `nvme0n1` (fast, 931.5G) | p1 BIOS-boot + p2 ESP + one ext4 partition → `/` (OS **and** all models) |
| model packs | directly under `/models/` (no `~/Models` symlink) |
| `/models-nvme` | plain directory on the fast root (no longer a mount) |

Measured 2026-12-06: WD_BLACK ≈ 2.9 GB/s, Crucial P3 ≈ 640 MB/s. All inference
weights must read from the WD_BLACK.

## Current state

- **Phase A complete and verified: `/home` is now `nvme1n1p2` (490G, 363G used, 125G free).**
- Generation 447 current; `/` still p3, `/models-nvme` still p1.
- **Phase B complete: root is the single fast partition (`cd3678c0…`), `/` = 916G,
  140G used, 732G free. Old p3 deleted and p4 grown rightward.**
- Kernel device names swapped again on the gen-448 boot: **WD_BLACK = `nvme1n1`**,
  **Crucial P3 = `nvme0n1`**. Everything is by UUID.
- **Phase C complete:** `/models-nvme` (420G) copied to the fast root and verified;
  the `~/Models` packs were flattened directly into `/models/` (147G incl.
  Inkling) and `~/Strata` moved to `/models/Strata`. The temporary
  `~/Models`/`~/sd-models` symlinks were then **removed**, and every zen3
  config/script was repointed at `/models/...` (no backwards-compat links).
  Generation 451 is active; `/etc/fstab` has no `/models-nvme`.
- **Phase D complete.** `/home` is one 931.5G partition on the P3
  (`9d691584…`, 916G usable, 254G used, 622G free). Old p2 (`da680f9a`) deleted.
- **Final layout is live:**
  - Fast WD_BLACK (`nvme0n1` now): p1 BIOS + p2 ESP + p4 931G ext4 `cd3678c0…`
    → `/` (OS + `/models` ~178G: sd-models 26G + GGUF/Strata packs 147G + 5.2G,
    plus `/models-nvme` 420G); 670G used, 203G free.
  - Slow P3 (`nvme1n1` now): p1 931.5G ext4 `9d691584…` → `/home`; 254G used,
    622G free.
  - No compatibility symlinks: every config/script points at `/models/...` directly.
- **Phase E: verify services + cleanup.**
- `podman-recallium` still needs its image re-pulled (deleted in cleanup).
- `podman-recallium` is failing only because its image was deleted in the cleanup;
  re-pull `docker.io/recalliumai/recallium:latest` after the migration.
- Host `zen3-nixos` (`192.168.49.50`), repo `/home/cjdell/nixos-config`.
- Fast disk `nvme0n1`:
  - p1 BIOS-boot 1M (2048–4095); p2 ESP 548M `F281-1075` (4096–1126399)
  - p4 old `/home` 681G `a4284946-7e9b-4bcf-a94a-fa3e5a19e283` (1126400–1429237759), **327G used**
  - p3 `/` 250G `4424123b-847e-4379-b505-520c85e522dd` (1429237760–1953525134), **145G used, 64G free**
- Slow disk `nvme1n1`:
  - p1 `/models-nvme` 430.6G `5153337f-47f3-4351-87f5-8191d800c186` (2048–903061055), 420G used
  - p2 **interim home** 500.9G `da680f9a-cfcd-4709-acbb-3770f0ebf368` (903061504–1953525134), syncing from `/home`
- Sizes now: `/models` 63G, `/models-nvme` 420G, `~/Models` 110G, `/home` without Models ≈217G.
- **NAS staging was abandoned**: both exports wrote at ~10 MB/s and the GEN8
  mount wedged (a `rsync` is stuck in D state; a reboot will clear it). No
  network copy is used.

## Why no network is needed

The existing p2 backup (`da680f9a`) is a near-complete home copy on the slow
disk. Bring it current locally, make it the interim `/home`, then rebuild the
fast disk around the freed p4, then move the models to the fast root, then
rebuild the slow disk. Every copy is disk-local.

## Space plan

| where | content | size |
| --- | --- | --- |
| fast root (new) | OS ~82G + `/models` ~178G (sd 26 + packs 147 + Strata 5.2) + `/models-nvme` 420G | ≈680G (≈250G free) |
| slow `/home` | user data (no models) | ≈217G |

---

## Checklist

### Phase 0 — cleanup (done)

- [x] 0.1 Write this checklist
- [x] 0.2 Abandon NAS staging (NFS ~10 MB/s, mount wedged)
- [x] 0.3 Delete coder model `~/Models/Qwen3.8-Flash-Next-GSQ-RCO-Coder-GGUF` (55G)
- [x] 0.4 Delete `Projects/tapo/trash` (19G), `buildroot…/output` (12G), Rust `target/` dirs
- [x] 0.5 Delete `~/.ccache`, `~/.npm`, `~/tmp/nix-shell.*`, rootless podman images
- [x] 0.6 Delete rootful podman images (recallium/diamcp containers stopped; images re-pull)
- [x] 0.7 Prune `llama-logs` older than 30 days (18G → 22M)
- [x] 0.8 Delete legacy `/models` items: SQ-10 (9.8G), mtp-heads (6.5G), duplicate LFM3/mmproj (2G)
- [x] 0.9 Delete generation 444 + `nix-collect-garbage`

### Phase A — make p2 the current interim `/home`

- [x] A.1 Finish `sync-home-backup.service` (rsync `/home/` → `/mnt/homeslow/`, `--delete`) — exit 0
- [x] A.2 Quick sanity (user chose to skip the full checksum): metadata dry-run silent;
      git HEAD `6f5115b` both sides; Models 110G + opencode DB present; 13-file
      delta from files written after the sync started
- [x] A.3 Update `hosts/zen3-nixos/hardware-configuration.nix`: `/home` → `da680f9a-…`
- [x] A.4 Final delta `rsync -aHAX --numeric-ids --delete /home/ /mnt/homeslow/` (1m16s, verify silent)
- [x] A.5 `nixos-rebuild boot --flake .#zen3-nixos` → **generation 447** (`rnlb1q95…`)
- [x] A.6 Reboot; verify `findmnt /home` = `nvme1n1p2`; repo `277afbf`, 100 projects,
      Models 110G intact. (Reboot was clean and also cleared the stuck NFS rsync/mount.)

### Phase B — fast disk → one root partition on p4

- [x] B.1 Confirm p4 unmounted
- [x] B.2 `mkfs.ext4 -L nixos-root /dev/nvme0n1p4` → UUID `cd3678c0-bb0f-4aa9-9b72-a53986cafaf5`
- [x] B.3 `hardware-configuration.nix`: `/` → `cd3678c0…`; `/home` stays `da680f9a…`
- [x] B.4 `nixos-rebuild boot` → **generation 448** (`g9jn6wg…`)
- [x] B.5 Mount p4 at `/mnt/newroot`; rsync `/` → it (141.4G, 5m44s, 411 MB/s)
- [x] B.6 Verify: gen448 fstab `/`=p4 `/home`=p2; `init=` path exists on p4;
      mount-point dirs recreated
- [x] B.7 `systemctl reboot` → booted generation 448 (root copy on p4)
- [x] B.8 Verify `findmnt /` = the `cd3678c0…` partition (WD_BLACK)
- [x] B.9 Delete p3 and grow p4 **rightward** (growpart is not installed; use sfdisk):
      `sudo sgdisk --delete=3 /dev/nvme0n1`
      `echo ',+' | sudo sfdisk --force --no-reread -N 4 /dev/nvme0n1`
      `sudo partx -u /dev/nvme0n1`
      `sudo resize2fs /dev/nvme0n1p4`
      verify `findmnt /` = p4 and `/` ≈ 931G

### Phase C — move the models onto the fast root

- [x] C.1 Stopped AI units; `umount /models-nvme`; P3 p1 mounted at
      `/mnt/old-models-nvme`
- [x] C.2 Copied `/models-nvme` → fast root (450.6G, exit 0, metadata verify silent)
- [x] C.3 Removed the `/models-nvme` `fileSystems` entry from `ai/deepseek.nix`
- [x] C.4 Copied `~/Models` → `/models` (117G, 4m09s, 470 MB/s); Inkling and
      `~/Strata` moved under `/models`
- [x] C.5 (superseded) temporary symlinks removed; all zen3 configs/scripts
      repointed at `/models`, `/models/sd-models`, `/models/Strata`
- [x] C.6 `nixos-rebuild switch` → generation 449; `/models-nvme` is a plain dir

### Phase D — slow disk → one `/home`

- [x] D.1 Deleted p1 (`/models-nvme` copied to the fast root)
- [x] D.2 Created the new front partition `1:2048:903061055` (named `home`)
- [x] D.3 `mkfs.ext4 -L home` → UUID `9d691584-472a-4954-b97d-8e4a4e173df1`;
      mounted `/mnt/newhome`
- [x] D.4 Copied `/home` → `/mnt/newhome` (254G, exit 0, metadata verify silent)
- [x] D.5 `hardware-configuration.nix`: `/home` → `9d691584…`; `nixos-rebuild boot`
      → **generation 450** (`cdl9s1js…`); fstab confirms `/`=cd3678c0, `/home`=9d691584
- [x] D.6 Verified `/home` = new p1 (gen 450 boot); deleted old p2;
      `echo ',+' | sfdisk --force --no-reread -N 1 /dev/nvme1n1`, `partx -u`,
      `resize2fs`; verify `/home` ≈ 931G

### Phase E — verify and retire

- [x] E.1 `systemctl is-system-running` = **running**; lfm3 active and answering
      `/v1/models`; strata-swap active; sd-server inactive by design; Recallium
      image re-pulled and unit active; the three NFS mounts re-established
- [x] E.2 Verify `~/Models`, `/models`, `/models-nvme` are on `/`
- [ ] E.3 Commit config changes + this checklist; push
- [x] E.4 Deleted the abandoned NAS staging dir
- [x] E.5 Flattened the real paths: `/models/...` directly, `~/Strata` →
      `/models/Strata`, compatibility symlinks removed, zen3 configs/scripts
      repointed; **generation 451**

---

## Resume commands

```sh
# phase / progress
grep -n '^- \[ \]' docs/storage-migration-2026-12-06.md | head -1

# interim-home sync
systemctl status sync-home-backup.service --no-pager
sudo tail -c 400 /var/log/storage-migration/home-sync.log | tr '\r' '\n' | tail -3

# geometry / UUIDs
lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINT
sudo sgdisk -p /dev/nvme0n1; sudo sgdisk -p /dev/nvme1n1
```

## Rollback

- **A**: reboot gen 446; `/home` was only pointed at p2, p4 untouched.
- **B**: gen 445/446 still boot from p3; p4's new root is additive.
- **C/D**: old p1/p2 stay until the new layout is verified; the fast root is
  the only rewrite.
