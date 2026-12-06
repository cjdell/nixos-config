# /home migration — post-mortem and safe restage (2026-12-06)

**Status: system recovered, no data lost.** `/home` is back on the original
681G ext4 filesystem on the WD_BLACK (re-exposed as `nvme0n1p4`, fs UUID
`a4284946-7e9b-4bcf-a94a-fa3e5a19e283`). `/` is still the original 250G p3.
The near-complete copy from 06:31 remains on the second SSD (`home-slow`,
`da680f9a-cfcd-4709-acbb-3770f0ebf368`) as a fallback. The next boot uses
generation 446, whose `fstab` mounts the restored home and which no longer
imports `resize-once.nix`.

This document covers:

1. what was attempted,
2. the exact failure timeline,
3. why the data survived,
4. the root causes,
5. the safeguards a second attempt must have,
6. a restaged migration plan, and
7. the rescue procedure for a deleted-partition filesystem.

See also `docs/resize-once.md` (the successful 2026-08-14 run) and
`docs/recovery-2026-12-06-session.md` (readable transcript of the recovery
session).

---

## 1. What was attempted

The 2026-12-06 run combined **two irreversible operations in one initrd
one-shot**:

- **Home move:** copy `/home` from p5 (670G usable, 681G partition) on the
  WD_BLACK to a new 500.9G partition 2 on the Crucial P3 (label `home-slow`),
  then stop mounting p5.
- **Root move:** delete p5's GPT entry and move the root filesystem (p3) from
  sector `1429237760` to `1126400`, then grow `/` from 250G to ~930G.

`hardware-configuration.nix` removed the `/home` mount *before* the new home
was proven, and `resize-once.nix` was armed to do the delete + move at the
next boot.

## 2. Failure timeline (2026-12-06)

| Time | Event |
| --- | --- |
| 02:04–04:07 | Live `rsync` from `/home` to `/mnt/home-new`; the first 461.5G target filled at 04:41. |
| 04:41 | p1 (`models-nvme`) shrunk to 430.6G; p2 recreated at 500.9G, `mkfs`, second `rsync` started. |
| 06:31 | `rsync` `PASS1-DONE`; target **100% full** (492G). Source was live (Plasma, mariadb, opencode, strata holding model files open). |
| 06:39 | `rsync -n` dry-run: **~21 files / 357,857,060 bytes still needed**. There was no space left to write them. |
| 06:45 | `nixos-rebuild switch` failed (`Failed to stop home.mount`, `NOPERMISSION`). `/home` had already been removed from the config. |
| 06:53 | Commit `9e8258f` (`lfm3` off for the resize window). Machine shut down ~12:43. |
| 13:23 | Boot: the initrd `resize-once` service ran, **deleted p5's GPT entry**, then aborted before moving `/`. The run-2 log was never written. |
| 13:43 | Recovery session started. p5's filesystem was found intact in the unallocated gap, mounted read-only through a loop device, and re-exposed as p4. |
| 13:49 | `/home` mounted from p4; restored repo HEAD `9e8258f` found (clean, newer than the temporary checkout). |
| 13:53 | Generation 446 built with `/home` restored and the resize import commented out. |
| 13:59 | This session exported/imported into the restored home's OpenCode DB; transcript written to `docs/recovery-2026-12-06-session.md`. |

The root partition never moved: `sfdisk` still showed p3 at
`start=1429237760 size=524287375`. That is why the system still booted — and
why the old home data was still sitting, untouched, in the 681G gap before it.

## 3. Why the data survived

`sgdisk --delete=5` removes only the GPT entry. It does not zero the
partition's data. The ext4 filesystem was **clean** (`Filesystem state: clean`)
and still had its superblock at sector `1126400`.

The recovery was:

```sh
# expose the deleted p5 filesystem read-only, without touching the GPT
sudo losetup -f --show -r \
  --offset $((1126400*512)) \
  --sizelimit $((1428111360*512)) /dev/nvme0n1
# -> /dev/loop0, blkid: UUID a4284946-... TYPE=ext4
sudo mount -o ro,noload /dev/loop0 /mnt/oldhome

# after verifying it, recreate the partition entry over the same bytes
sudo umount /mnt/oldhome && sudo losetup -d /dev/loop0
sudo sgdisk --new=4:1126400:1429237759 --typecode=4:8300 \
            --change-name=4:home /dev/nvme0n1
sudo partx -a /dev/nvme0n1        # or reboot
sudo mount /dev/nvme0n1p4 /mnt/newhome
```

**Nothing was formatted or copied during the recovery.** The p4 partition
covers exactly the old p5 bytes, and the fs UUID was preserved, so
`/dev/disk/by-uuid/a4284946-...` works again.

## 4. Root causes

1. **The target was too small for a live, allocated-size copy.**
   The source was 475G allocated (`du`), 454G used (`df`), but the target was
   only 500.9G. `rsync` expanded sparse files and hardlinks to ~490G, and
   ext4 reserved 5% (24G), so the target hit 0 bytes free before the final
   pass. The final dry-run still needed 358MB.
2. **The source partition was deleted before the copy was verified.**
   `resize-once.nix` Phase 0 deletes the partition named by `HOME_UUID` after
   only geometry checks. It never checked:
   - that the target was mounted,
   - that the target had enough free space,
   - that a copy-complete manifest existed, or
   - that the copy's final pass had finished.
3. **Two irreversible operations were combined.** Deleting `/home` and
   relocating `/` are independent. An abort after the delete leaves the source
   gone and the root unmoved — exactly what happened.
4. **The run-2 log was silently discarded.** `save_log()` used
   `debugfs -w -R "write $LOG $LOG_PATH"`; `debugfs write` fails if the target
   file already exists, and the script appended `|| true`. The old 2026-08-14
   log remained, so the boot looked like it had never run.
5. **`/home` was removed from the config too early.** After the abort the
   machine booted with `/home` on `/` (a 1.7G partial repo checkout), which
   looked like the home itself had been destroyed.
6. **`blockdev --rereadpt` is not a safe post-delete step.** It can fail with
   `EBUSY` while the disk is in use; the script aborts *after* the destructive
   delete. In initrd, udev/other openers may still hold the disk.
7. **No GPT backup and no rescue procedure.** The only reason this was
   recoverable is that the filesystem bytes were untouched.

## 5. Safeguards a second attempt must have

Treat these as non-negotiable.

### Copying

- **Stop all writers.** Log out the desktop, stop the display manager,
  databases, AI services, and any process holding files in `/home`
  (`lsof +D /home`, `fuser -vm /home`). Ideally copy from a rescue/live
  environment with the source **remounted read-only**.
- **Size the target from allocated bytes, plus 20%.**
  ```sh
  sudo du -sx --block-size=1 /home
  ```
  For a 475G source, do not use a 500.9G target. Use ≥570G, or reduce the
  source (exclude caches, `Trash`, `.local/share/baloo`, `~/.cache`,
  build trees) and document what was excluded.
- **Preserve sparseness and hardlinks:**
  `rsync -aHAX --sparse --numeric-ids --delete-delay`.
- **Run it twice.** The second pass must be a no-op; check
  `rsync -n --checksum` and `rsync --stats`.
- **Write a manifest on the target** (`/home/.migration-complete`) with the
  source/target UUIDs, `date`, file count, byte total, and the final
  `rsync --stats`. Verify it by mounting the target **read-only** from the
  initrd before any destructive step.

### Switching

- **Do not delete the source partition.** Keep p5 (or its recreated p4) in the
  GPT until the new home has booted, logged in, and run normally. Restore the
  old mount if anything fails.
- **Add the new home as `/home-new` first**, not `/home`. Boot it, verify as
  the user, then switch the fstab entry. Keep the old home mounted at
  `/home-old` for a week.
- **Never remove the old `/home` mount from `hardware-configuration.nix` in
  the same change that adds the new one.** Keep a fallback generation with the
  old mount.
- **Back up the GPT** before any `sgdisk` write:
  ```sh
  sudo sgdisk --backup=/boot/gpt-$(date +%F-%H%M).bin /dev/nvme0n1
  # restore: sgdisk --load-backup=... /dev/nvme0n1
  ```

### Initrd script

- **Delete the source only in a separate, later run** — never in the same run
  as the root move. The script should stop at "copy verified" and require an
  explicit second flag for "source may be deleted".
- **Write the log somewhere reliable:** the ESP
  (`/boot/resize-once.log`) or the kernel console. If using `debugfs`, `rm`
  the target first, and do not hide failures with `|| true`; abort on a
  logging failure.
- **Check before destroying:** target mounted? manifest valid? target free
  space ≥ 10%? source UUID/target UUID as expected? geometry unchanged since
  preflight?
- **Make `rereadpt` non-fatal or unnecessary.** Use `partx -u`/`udevadm
  settle`, verify the kernel sees the new table, and abort *before* any
  delete if the table cannot be reloaded. A reboot is a valid way to apply a
  partition-table change.
- **Have a `--pretend` mode** that prints every command and the current/expected
  geometry, and a `CONFIRM` file containing the exact target UUID.

### Operations

- **One change per boot.** Copy and verify; reboot. Switch fstab; reboot.
  Optionally grow/move root later; reboot. Never stack them.
- **Keep a rescue USB** with a NixOS ISO, `sgdisk`, `e2fsprogs`, and this
  document. Know the loop-mount recovery commands in section 7.
- **Test the failure paths on a scratch disk** before touching the real one:
  target full, target unmounted, `rereadpt` failure, missing manifest.

## 6. Restaged plan

### Option A — recommended: keep `/home` where it is; move `/models`

The original 930G-root goal is unnecessary once `/models` (81G) is off the
root filesystem. This plan has no partition move and no initrd script.

Current state:

- `/` (p3): 250G, ~169G used, 40G free.
- `/home` (p4): 681G, 454G used, 182G free.
- `/models`: 81G on `/`.
- second SSD: p1 `models-nvme` 430G (full); p2 `home-slow` 500.9G (468G
  backup copy).

Steps:

1. **Keep the p2 backup** until the restored home has been used successfully
   for a few days (at least one full desktop session, a rebuild, and a reboot).
2. **Retire the backup** when satisfied: `wipefs`/`mkfs.ext4 -L models-slow`
   p2. (Do not delete the restored home's data.)
3. **Stop AI services**, then copy `/models` to p2:
   ```sh
   sudo systemctl stop strata sd-server lfm3 2>/dev/null || true
   sudo rsync -aHAX --sparse /models/ /mnt/models-slow/
   sudo umount /mnt/models-slow
   ```
4. **Mount p2 at `/models`** in `hosts/zen3-nixos/hardware-configuration.nix`
   (by UUID), rebuild, reboot, verify. `/` then has ~130G free.
5. If more space is wanted, use the freed space on the WD_BLACK for a new
   partition mounted at `/var/lib` or `/models-nvme` — **not** by moving the
   root filesystem.

This achieves the practical goal (root breathing room) with a reversible,
single-filesystem copy. The 681G home keeps 182G free.

### Option B — if `/home` must move to the second SSD

The current 500.9G p2 is **not a safe target** for a 475G home. Either:

- use a ≥600G SSD, or
- reduce the home first (move `Models` 164G and `Projects` 141G to the second
  SSD as separate mounts/symlinks) and document the exclusions, then copy the
  remaining ~170G with the safeguards above.

Then follow the switch sequence: `/home-new` → boot → verify → fstab switch →
boot → keep `/home-old` for a week. Only then delete the old partition.

### Option C — if `/` must be 930G

This requires moving the root filesystem leftward and is the highest-risk
operation in the fleet. Do it **separately**, after the home is stable, with:

- a complete root backup (194G) on the second SSD or the NAS,
- a GPT backup on the ESP,
- a tested offline procedure (prefer `gparted` from a live USB over a
  hand-rolled `dd` script; if scripting, verify the copied range with a
  checksum and keep the old partition table),
- a rescue USB and a known-good generation.

Do **not** let an initrd script delete the source partition in the same run.
Do **not** combine it with a home move.

## 7. Rescue appendix — recover a deleted partition's filesystem

If a partition is deleted from the GPT but its bytes were not overwritten:

```sh
# 1. Find the old start/size (sectors) from docs, `sgdisk -p` backups, or
#    the old hardware-configuration.nix / resize-once.nix.
START=1126400
SIZE=1428111360          # sectors
DISK=/dev/nvme0n1

# 2. Expose it read-only through a loop device (no GPT write).
sudo losetup -f --show -r \
  --offset $((START*512)) --sizelimit $((SIZE*512)) "$DISK"
sudo blkid -p /dev/loop0
sudo dumpe2fs -h /dev/loop0 | grep -E 'UUID|state|Block count|Free blocks'
sudo mount -o ro,noload /dev/loop0 /mnt/recovered

# 3. Verify the contents before doing anything else.
ls -la /mnt/recovered

# 4. If it is the right filesystem, recreate the GPT entry over the same bytes.
sudo umount /mnt/recovered
sudo losetup -d /dev/loop0
sudo sgdisk --new=4:${START}:$((START+SIZE-1)) \
            --typecode=4:8300 --change-name=4:home "$DISK"
sudo partx -a "$DISK" || echo "reboot to apply the new table"
sudo mount /dev/nvme0n1p4 /mnt/recovered

# 5. Back up the GPT immediately.
sudo sgdisk --backup=/boot/gpt-$(date +%F-%H%M).bin "$DISK"
```

If the filesystem needs journal recovery, mount it read-write once (after
making a sector-level backup if the data is irreplaceable), or run
`e2fsck -f` on the loop device.

---

*Recovery performed 2026-12-06 on zen3-nixos. Generation 446. The restored
home is the original fs; the p2 copy is a fallback, not the source of truth.*
