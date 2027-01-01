# AGENTS.md

Guidance for AI coding agents working in this repository. Read this before making changes.

This file is the **index**. Full backstory for each topic lives in `docs/` — read the linked doc when you need the details.

## Step 0: identify the host you are on — before anything else

**Do not assume you are on zen3-nixos.** This repo is checked out on several machines. Start by asking where you are:

```sh
hostname                      # == the hosts/<name> directory == the flake attribute
ip -4 addr show scope global  # which segment you are on (192.168.49.0/24 = LAN)
```

Then act on the answer:

- **`nixos-rebuild switch --flake .` without `--target-host` reconfigures the machine you are standing on**, not the one you were thinking about. On an autoRollback host a forgotten `sudo nixos-confirm` then reboots *that* box ~5 min later. Name the host you are deploying to in your reply before you do it.

- **Host-specific state does not exist elsewhere**, and querying it on the wrong host returns nothing and looks like a bug. zen3-nixos: the AI stack (`strata`, `llama-swap`, `sd-server`, Recallium, diamcp, llama-log-viewer), `/home/cjdell/Models`, `llama-logs/`, the R9700 (`amd-smi`), `/etc/tftp` + `/exports` (Pi 5 netboot), zram. grafton-router: `meter-relay`, dnsmasq leases, kanidm, Home Assistant, Frigate, WireGuard/headscale, the public nginx edge. N100-NAS: Jellyfin, Immich, Grafana, Postgres, qBittorrent. 3d-printer-server: the `podman-klipper` units.

- **Toolchains differ**: grafton-router has no `cargo`, `rustc` or `cc`; no host has `python3` on PATH; GPU tooling exists only on the GPU boxes; `nixos-confirm` only matters where `system.autoRollback` is on (see *Critical: auto-rollback + `nixos-confirm`* below).

- **The working tree is not the running system.** Check `git -C ~/nixos-config log -1 --format='%cd %s'` and `git status` against `/run/current-system` (or a `nixos-rebuild … dry`) before concluding a change is deployed — and remember `path:` flake inputs are frozen at their `flake.lock` `narHash`.

- If the task names a host you are **not** on, reach it over SSH with a `timeout` (`ssh <host>.grafton.lan` on the LAN, `<host>.grafton.tailscale` on the tailnet) instead of running the command locally, and say which host each result came from.

## Long tasks and context recovery

- **Only for long tasks:** when a task starts to become long, start logging your actions in an untracked directory in the repo (for example `.agent-logs/`); do not create a log for short tasks.
- Record the goal, actions taken, results, failed approaches, and current state as you go. Keep the log untracked and do not commit it.
- After context compaction, read the log before acting so you can recall what you did and avoid repeating actions or approaches that have not worked.

## Repository overview

A NixOS flake-based configuration managing many hosts. Key layout:

| Path | Purpose |
| --- | --- |
| `flake.nix` | Flake definition; builds every `hosts/<name>` dir as a NixOS config |
| `hosts/` | Per-host configuration. **Directory name == host name** |
| `common/` | Shared modules (`system.nix`, `desktop.nix`, `sops.nix`, …) |
| `users/` | User configs (home-manager) |
| `machines/` | Legacy configs for older machines (referenced from `flake.nix`) |
| `crates/` | Rust crates built by the root flake |
| `footage/` | Video cleanup kit; see `footage/README.md` |
| `llama-logs/` | Live `llama-server --log-prompts-dir` output |
| `secrets/` | sops-encrypted secrets |
| `scripts/` | Operational helpers; see `scripts/README.md` |

Formatting: `./format.sh` runs `nixfmt` over all `.nix` files.

## The servers on the network

All in `hosts/<name>`, on the `192.168.49.0/24` LAN with domain `grafton.lan`; tailnet names are `<host>.grafton.tailscale`. Static leases are in `hosts/grafton-router/networking/dns.nix`.

| Host | LAN IP | Role / rollback |
| --- | --- | --- |
| **grafton-router** | `.1` | Edge router + homelab apps; **autoRollback ON** |
| **zen3-nixos** | `.50` | AI workstation + primary build box; autoRollback disabled |
| **N100-NAS** | `.22` | Media/app NAS; **autoRollback ON** |
| **GEN8-NAS** | `.23` | Bulk file + snapshots |
| **N40L-NAS** | `.21` | Backup target |
| **zen1-nixos** | `.51` | folding@home heater |
| **haswellatx-nixos** | `.54` | folding@home heater + Plasma console |
| **3d-printer-server** | `.60` | Klipper 3-D-print server |
| **asus-i7-6700-nixos** | `.65` | folding@home heater + Plasma console |
| **kabylakeitx-nixos** | `.55` | folding@home heater + video workbench |
| **asus-x555la-nixos** | `.70` | e-waste laptop; no role yet |
| **hp-z240-xeon-1240v6-nixos** | `.59` | folding@home heater |
| **colin** | `.10` on `192.168.178.0/24` | Satellite server; **autoRollback ON**, builds locally |
| **pi5** | `.92` | aarch64 netboot node; currently off |
| **macbookair-nixos** | `.69` | aarch64 build machine; rebuild it on itself |

Full per-host backstory: **`docs/hosts.md`**. Load-bearing hosts not in this flake include dbthr33-server, inverter-pi, zigbee, jk-bms-can, and the OpenWrt APs; clients include alderlake-thinkpad, rocketlakelatitude, and legacy `machines/*` configs.

## Deploying an update to a host that cannot build it

Fleet hosts normally use zen3-nixos as a remote Nix builder; colin builds locally. For a NAS/router, update the checkout with agent forwarding:

```sh
ssh -A -i ~/.ssh/id_ed25519_ps cjdell@<nas> "cd nixos-config && git pull --ff-only"
```

If the target cannot reach zen3, build the toplevel on zen3 and stream the closure delta into the NAS store as root. A kernel bump means the ZFS module loads only on the next boot. grafton-router must be evaluated on the router because its `frigate-monitor` input exists only there. Kanidm upgrades are one-minor-version migrations; run `kanidmd domain upgrade-check` with the old server running before switching.

## Critical: auto-rollback + `nixos-confirm` (READ THIS FIRST)

`system.autoRollback.enable = true` is set on **N100-NAS**, **grafton-router** and **colin**. It is disabled on zen3-nixos.

- An `auto-rollback.timer` fires **5 minutes after every activation**.
- It compares `/run/current-system` against `/nix/var/nix/profiles/system-good`; if they differ, it restores the good generation and **reboots the machine**.

- `system-good` is only updated by `nixos-confirm`.

After **every** `nixos-rebuild switch` or `boot` on such a host, run:

```sh
sudo nixos-confirm
```

Failure to confirm means the host will roll itself back and reboot within ~5 minutes.

## Building and deploying

```sh
sudo nixos-rebuild boot   --flake .
sudo nixos-rebuild switch --flake .
```

- `--impure` is not needed; the flake evaluates in pure mode.
- Deploy locally when you are already on the target host; otherwise use SSH with a timeout and name the host in your reply.

- **Never put a timeout on a Nix/NixOS build or rebuild.** Let it run in the background until it completes; timeouts are for network calls, not builds. A build timeout kills a valid build and discards its progress. If a job is interrupted, inspect its log and process state before rerunning it—never blindly start a duplicate or assume the interruption was a build failure.

- zen3-nixos is the fleet build server. A client without an authorized root key silently falls back to local builds; check `sudo cat /etc/nix/machines`.

- Always run `sudo nixos-confirm` on autoRollback hosts.
- If a rebuild hangs in `nix-instantiate --find-file nixos-system`, inspect `sudo lslocks -o PID,COMMAND,PATH | grep /nix/var/nix/db/big-lock`. Orphaned `nix-daemon <pid>` workers can hold that lock indefinitely. Kill only those stale workers (TERM, then KILL if needed); leave the main `nix-daemon` and the active rebuild alone. The rebuild should then continue.

- Check that builds are actually running and producing output; do not wait hours for a stuck rebuild. Diagnose a stalled lock as above rather than starting duplicate rebuilds.

- Local `path:` inputs freeze at the `flake.lock` `narHash`; use `nix flake update <name>` after editing them. Prefer `git+file://` for local inputs with build trees.

- `hosts/grafton-router/secrets/` is tracked despite the ignore rule; use `git add -f` for genuinely new files there and check `git status`.

## Topic index

- zen3-nixos: `docs/zen3-nixos.md`, `docs/zen3-gotchas.md`, `docs/pi5-netboot.md`, `docs/sd-server.md`, `docs/strata.md`, `docs/looped-flash-next.md`, `docs/qwen4-35b.md`, `docs/mistral5-nano-radiance.md`, `docs/deepseek-v41.md`, `docs/lfm3.md`, `docs/recallium.md`, `docs/opencode-supervisor.md`, `docs/ik-llama-cuda-build.md`.

- llama-log-viewer: `crates/llama-log-viewer/README.md`.
- grafton-router: `docs/meter-relay.md`, `docs/hass-rs.md`, `docs/thread-border-router.md`, `docs/leighhack-tailscale.md`.

- Other hosts: `docs/hosts.md`, `docs/precision-alvr.md`, `docs/klipper-3d-printer.md`, `docs/pctv-320cx.md`, `docs/pctv-analog-capture.md`.
- win11-iot: read `docs/win11-iot-recovery.md` before resizing, force-stopping, or restoring its disk; it records the failed overlay restore and the verified recovery sources.

- Documentation index: `docs/README.md`.

## Deployment and hardware warnings

- **zen3 GPU lease:** `gpu-mode sd|game|off` stops `strata.service`; do not restart Strata while a partner engine owns the card. After a switch, follow `docs/strata.md` for lane restoration.

- **meter-relay:** confirm even when `nixos-rebuild switch` exits non-zero. Check `readlink /run/current-system`; if the profile moved, run `sudo nixos-confirm` unconditionally.

- **Thread border router:** never start `podman-otbr` during activation. Its lifecycle is udev-driven; see `docs/thread-border-router.md`.

- **3d-printer-server:** with an in-range-but-wrong thermistor reading Klipper can hold 100% heater duty; do not leave a heater running. See `docs/klipper-3d-printer.md`.

- **NVIDIA/CUDA:** the current patchelf pin breaks NVIDIA/CUDA binaries; see `docs/patchelf.md`. nixpkgs CUDA builds can compile every architecture; pin `sm_75` on old cards and check `swapon --show` before expensive builds. See `docs/ik-llama-cuda-build.md`.

## Web fetching (context safety)

- `fetch` can return an entire page. Use it only for small, known endpoints.
- For large pages, download with the terminal and inspect surgically with `grep` or `read_file`; bound inline output with `head -c 20000`.

- Never return multi-megabyte content into the conversation.

## gpu-probe

See `scripts/gpu-probe/README.md`. A kill is not recoverable without a reboot; the ladder **halts** rather than rebooting. Do not interpret idle `link-transitions` as faults — the signal is `under-load-drops` while utilization is above 80%.

## Markdown formatting

- **Markdown is one line per paragraph — never hand-wrap, and never re-flow a viewer's wrap back into the source.** `common/check-markdown.nix` (`just check-md`) refuses wrapped lines, forced breaks, glued headings/lists/fences, ragged tables, unclosed fences, and `file.md:123` citations into files this repo reflows — and caps no line length, because the wrap column is a property of whoever is looking. A hand-wrapped paragraph is the same text reflowed differently in every file: the diff hides a one-word edit inside it and every line-numbered pointer into it (`git -U3`, `grep -n`) names a place nobody can point at. `.editorconfig` carries the same instruction to editors.

## Workflow conventions

- **Prefer declarative changes.** All suggested configuration changes should be expressed declaratively in the appropriate NixOS/Home Manager modules whenever possible; use imperative commands or manual setup only when declarative configuration is not possible.

Publish and deploy completed work by default; verify each touched checkout is content-identical to `origin/main` and clean. Do not destroy pre-existing submodule dirt. Avoid heavy builds unless required, set timeouts on network calls, and poll long jobs with bounded loops. Full conventions: `docs/workflow-conventions.md`.
