# AGENTS.md

Guidance for AI coding agents working in this repository. Read this before making changes.

This file is the **index**. Full backstory for each topic lives in `docs/` — read the linked doc when you need the details.

## Step 0: identify the host you are on — before anything else

**Do not assume you are on zen3-nixos.** This repo is checked out on several
machines — verified 2026-10-08: `~/nixos-config` exists on **zen3-nixos,
grafton-router, N100-NAS, GEN8-NAS and N40L-NAS** (plus alderlake-thinkpad and
the MacBookAir, where the rebuild is `just switch`, and since 2026-10/11 also
haswellatx-nixos, asus-i7-6700-nixos and kabylakeitx-nixos, and since 2026-11-15
hp-z240-xeon-1240v6-nixos, and since 2026-11-18 asus-x555la-nixos (clone
pushed to it from zen3 over the LAN — it has no GitHub key of its own) — and the flake evaluates/builds *every* host from
*any* of them. Start by asking where you are:

```sh
hostname                      # == the hosts/<name> directory == the flake attribute
ip -4 addr show scope global  # which segment you are on (192.168.49.0/24 = LAN)
```

Then act on the answer:

- **`nixos-rebuild switch --flake .` without `--target-host` reconfigures the
  machine you are standing on**, not the one you were thinking about. On an
  autoRollback host a forgotten `sudo nixos-confirm` then reboots *that* box ~5
  min later. Name the host you are deploying to in your reply before you do it.
- **Host-specific state does not exist elsewhere**, and querying it on the wrong
  host returns nothing and looks like a bug. zen3-nixos: the AI stack (`strata`,
  `llama-swap`, `sd-server`, Recallium, diamcp, llama-log-viewer),
  `/home/cjdell/Models`, `llama-logs/`, the R9700 (`amd-smi`), `/etc/tftp` +
  `/exports` (Pi 5 netboot), zram. grafton-router: `meter-relay`, dnsmasq leases,
  kanidm, Home Assistant, Frigate, WireGuard/headscale, the public nginx edge.
  N100-NAS: Jellyfin, Immich, Grafana, Postgres, qBittorrent. 3d-printer-server:
  the `podman-klipper` units.
- **Toolchains differ**: grafton-router has no `cargo`, `rustc` or `cc`; no host
  has `python3` on PATH; GPU tooling exists only on the GPU boxes; `nixos-confirm`
  only matters where `system.autoRollback` is on (see *Critical: auto-rollback +
  `nixos-confirm`* below).
- **The working tree is not the running system.** Check
  `git -C ~/nixos-config log -1 --format='%cd %s'` and `git status` against
  `/run/current-system` (or a `nixos-rebuild … dry`) before concluding a change
  is deployed — and remember `path:` flake inputs are frozen at their
  `flake.lock` `narHash`.
- If the task names a host you are **not** on, reach it over SSH with a
  `timeout` (`ssh <host>.grafton.lan` on the LAN, `<host>.grafton.tailscale` on
  the tailnet) instead of running the command locally, and say which host each
  result came from.


## Repository overview

A NixOS flake-based configuration managing many hosts (NAS boxes, ThinkPads, a Zen 3 GPU workstation, etc.). Key layout:

| Path | Purpose |
| --- | --- |
| `flake.nix` | Flake definition; builds every `hosts/<name>` dir as a NixOS config |
| `hosts/` | Per-host configuration. **Directory name == host name** (e.g. `zen3-nixos`) |
| `common/` | Shared modules (`system.nix`, `desktop.nix`, `sops.nix`, …) |
| `users/` | User configs (home-manager) |
| `machines/` | Legacy configs for older machines (referenced from `flake.nix`) |
| `crates/` | Every Rust crate in this repo (`llama-log-viewer`, `gpu-panel`, `ollama-bridge`, `meter-relay-rs`), built by the root flake |
| `footage/` | Video cleanup kit: `footage-clean`/`footage-probe` CLI. `nix build .#footage-kit`, usage in `footage/README.md` |
| `llama-logs/` | Live `llama-server --log-prompts-dir` output consumed by the viewer |
| `secrets/` | sops-encrypted secrets |
| `scripts/` | Install/PXE helper scripts, plus `scripts/gpu-probe/` (see its README) |

Formatting: `./format.sh` runs `nixfmt` over all `.nix` files.

## The servers on the network (who runs what)

All in `hosts/<name>`, on the `192.168.49.0/24` LAN with domain `grafton.lan`; tailnet names are `<host>.grafton.tailscale`. Static leases are in `hosts/grafton-router/networking/dns.nix` — that file is the network map.

| Host | LAN IP | Role |
| --- | --- | --- |
| **grafton-router** | `.1` | Edge router + main homelab app host (kanidm, Home Assistant, Frigate, Jellyfin, meter-relay, nginx edge, …). **autoRollback ON** |
| **zen3-nixos** | `.50` | AI workstation + primary build box (Strata/Avalon, sd-server, Recallium, diamcp, llama-log-viewer, gpu-panel, nginx `*.ai.chrisdell.info`). autoRollback commented out |
| **N100-NAS** | `.22` | Media/app NAS (Jellyfin, Immich, Silo, Grafana, qBittorrent, Postgres). **autoRollback ON** |
| **GEN8-NAS** | `.23` | Bulk file + snapshot host (Samba/NFS, sanoid/syncoid) |
| **N40L-NAS** | `.21` | Backup target (ZFS `sas-16tb`) |
| **zen1-nixos** | `.51` | folding@home space heater (Ryzen 1800X + RX 5600 XT) |
| **haswellatx-nixos** | `.54` | folding@home space heater + Plasma console (i5-4460, R9 290/390) |
| **3d-printer-server** | `.60` | Klipper 3-D-print server (Smoothieboard) |
| **asus-i7-6700-nixos** | `.65` | folding@home space heater + Plasma console (i7-6700, GTX 1060 + 970) |
| **kabylakeitx-nixos** | `.55` | folding@home space heater + video workbench (i7-7700, RTX 2060) |
| **asus-x555la-nixos** | `.70` | e-waste ASUS X555LA laptop (adopted 2026-11-18, no role yet) |
| **hp-z240-xeon-1240v6-nixos** | `.59` | folding@home space heater (Xeon E3-1240 v6, GTX 1060 console) |
| **colin** | `.10` on `192.168.178.0/24` (satellite site, not the fleet LAN) | ElectroNerds home server: AdGuard, Frigate, Home Assistant, Jellyfin, Immich, filebrowser, qBittorrent, UniFi, Whoogle, LibreSpeed, Samba, Mosquitto, Postgres, own nginx/ACME edge, WireGuard client, `create_ap` AP. **Fully unified 2026-11-26** (fleet pin, `common/system.nix` + `users/cjdell` via `mkHost`, Immich 3.3.3 + VectorChord; no 25.11 pins left); `system.autoRollback` ON; **builds locally** — `fleetBuildClient.enable = false`. Since 2026-11-26 it *does* reach the fleet LAN (`192.168.49.0/24`) — over the tailnet, via grafton-router's subnet routes (`--accept-routes=true` in `hosts/colin/wireguard.nix`), not the WAN. See `hosts/colin/README.md` |
| **pi5** | `.92` | aarch64 netboot node — **currently off** (netboot imports commented out) |
| **macbookair-nixos** | `.69` | **aarch64** build machine (Apple M1 / Asahi, MAC `00:0e:c6:8e:b3:ff`) — the fleet's only ARM box; zen3 dispatches aarch64-linux derivations here (the Pi 5 netboot image). **Adopted into the flake 2026-12-13** (colin-style: `common/system.nix` + `users/cjdell` + `home-manager`, `mkHostFor "aarch64-linux"`), also runs a `llama-server` (Vulkan/Honeykrisp, PrismML fork) + podman + libvirtd + nushell. Asahi firmware lives on the ESP (`/boot/vendorfw`), so **rebuild it on itself** — `nixos-rebuild switch --flake .#macbookair-nixos` on the device |

Full per-host backstory (what each actually runs, deploy notes, gotchas): **`docs/hosts.md`**.

Load-bearing hosts **not** in this flake: **dbthr33-server** (offsite backup target), **inverter-pi** `.30` (`ser2net` Modbus-RTU bridge for meter-relay — Buildroot appliance: dropbear host keys regenerate on reboot, no NTP so its logs are 1970, three serial-less CH341s behind one hub, and `kill -9`ing ser2net while connected leaves orphans holding the device flocks; 2026-11-27 pm incident: **`online` in `/api/connections` means only "a TCP socket exists"** — verify the serial side with `rx_frames` deltas and `ls /proc/$(cat /var/run/ser2net.pid)/fd | grep ttyUSB`, see `docs/meter-relay.md`), zigbee `.31`, jk-bms-can `.32`/`.33`, and the OpenWrt APs `.2`/`.3`.

Clients, not servers: `alderlake-thinkpad`, `rocketlakelatitude`, and the legacy `machines/*` configs.

## Deploying an update to a host that cannot build it (NAS boxes, router)

Since 2026-10-17 every host in this flake uses zen3-nixos as a remote Nix builder, so `nixos-rebuild switch --flake .` run **on** a NAS/router dispatches its builds to zen3. The closure-streaming procedure below is no longer the only option — it remains useful when the target cannot reach zen3, or when you want to guarantee the exact toplevel you built here.

- **SSH to the NAS hosts:** `cjdell` with key `~/.ssh/id_ed25519_ps` (passwordless sudo). The default `id_ed25519` is *not* authorized there. None of the three has GitHub credentials of its own, so update their checkouts with **agent forwarding**: `ssh -A -i ~/.ssh/id_ed25519_ps cjdell@<nas> "cd nixos-config && git pull --ff-only"`.
- **`nix copy --to ssh://cjdell@nas` fails** — `cjdell` is not a trusted user on any NAS. Instead build the toplevel on zen3 and stream the closure *delta* into the NAS store as root: `nix-store -qR <toplevel>` (zen3) vs `nix-store -qR /run/current-system` (NAS), `comm -23` the two lists, then `nix-store --export $(cat delta) | zstd -T2 -3 | ssh cjdell@nas 'zstd -d -q | sudo -n nix-store --import'` (~6 GB per host, a few minutes on the LAN), then on the NAS `sudo nix-env -p /nix/var/nix/profiles/system --set <toplevel>` and `sudo <toplevel>/bin/switch-to-configuration switch`. `nixos-confirm` afterwards on **N100-NAS** only.
- **A kernel bump means the ZFS module only loads on the next boot** — reboot each ZFS host to actually move onto the new kernel.
- **grafton-router cannot be *evaluated* on zen3 at all**: `frigate-monitor` is a `path:/home/cjdell/Projects/frigate-monitor` flake input that exists only on the router. Rebuild it on the router — evaluation happens on the router and only the derivations go over ssh-ng.
- **kanidm** is `pkgs.kanidm_1_11.withSecretProvisioning` (1.11.2, domain level 15). Kanidm only migrates **one minor version at a time** — the next bump must be 1.11 → 1.12. Procedure: tar `/var/lib/kanidm` with the service stopped, run `kanidmd domain upgrade-check -c <server.toml>` **while the old server is running**, then `nixos-rebuild switch`. Verify with the OIDC discovery endpoint and `ldapwhoami -H ldaps://kanidm.home.chrisdell.info:8998 -x`.

## Critical: auto-rollback + `nixos-confirm` (READ THIS FIRST)

`system.autoRollback.enable = true` is set on **N100-NAS**, **grafton-router** and **colin** (live since 2026-11-26 — colin is internet-only, so this is its remote safety net). It is **commented out (disabled) on zen3-nixos**. The module comes from the `nixos-utils` flake input.

- An `auto-rollback.timer` fires **5 minutes after every activation**.
- It runs `auto-rollback-start`, which compares `/run/current-system` against the symlink `/nix/var/nix/profiles/system-good`. If they differ, it broadcasts a 30-second warning, runs `switch-to-configuration boot` on the good generation, and **reboots the machine**.
- `system-good` is only updated by `nixos-confirm`.

**Consequence:** after **every** `nixos-rebuild switch` or `boot` on such a host, you must run:

```sh
sudo nixos-confirm
```

`nixos-confirm` (already on PATH via `systemPackages`): stops `auto-rollback.service` and `auto-rollback.timer`, and points `/nix/var/nix/profiles/system-good` at the current generation. You can also pass a generation number: `sudo nixos-confirm 189`.

> Failure to confirm means the host will roll itself back (and reboot!) within ~5 minutes of the rebuild.

## Building and deploying

Per-host rebuilds use the flake; the canonical commands:

```sh
sudo nixos-rebuild boot   --flake .
sudo nixos-rebuild switch --flake .
```

- **`--impure` is no longer needed** — the flake evaluates in pure mode. Don't reintroduce `--impure` unless a genuinely impure read comes back.
- **Deploy locally when you're already on the target host:** check `hostname` first — if it matches the target host name, the flake is checked out on this machine, so run the rebuild here.
- **zen3-nixos (192.168.49.50) is the fleet's build server**: `common/build-client.nix` sets `nix.distributedBuilds` + one ssh-ng `nix.buildMachines` entry (root@zen3, 16 jobs, `speedFactor 4`) and keeps `nix.settings.max-jobs = mkDefault 1` — one local build slot as a fallback. The module self-disables on zen3, which builds locally (`max-jobs = 16`) and dispatches aarch64-linux to the MacBookAir via its own entry. **`publicHostKey` is the bare Base64 key body**, not `ssh-ed25519 AAAAC3…`.
- **Onboarding a build client**: on the client `sudo ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519 -N ''`, add the printed public key to `users.users.root.openssh.authorizedKeys.keys` in `hosts/zen3-nixos/default.nix`, rebuild zen3, then rebuild the client. A client whose key is not authorized silently falls back to local builds — that's the symptom. NixOS writes `openssh.authorizedKeys.keys` to **`/etc/ssh/authorized_keys.d/<user>`**, not `~/.ssh/authorized_keys`. The real client-side check is `sudo cat /etc/nix/machines`.
- Always follow with `sudo nixos-confirm` on hosts that enable autoRollback.
- **Local `path:` flake inputs freeze at the `narHash` in `flake.lock`.** Editing such a checkout changes *nothing* until `nix flake update <name>` rewrites that lock entry. A `path:` input also copies the WHOLE directory into the store — `target/` and `.git` included — so prefer `git+file://` for any local input with a build tree in it. In a flake's *own* checkout Nix reads the git tree instead, so a new file must be at least staged (`git add`) or it is invisible to the build.
- Avoid running `nix build`/`nixos-rebuild` for heavy jobs unless the task calls for it; the user often deploys manually.
- **`hosts/grafton-router/secrets/` looks ignored but is tracked.** The root `.gitignore`'s `secrets/` has no leading slash, so it matches at *any* depth — yet `hosts/grafton-router/secrets/secrets.yaml` is in HEAD. `git add` on it prints "The following paths are ignored … use -f" **and exits 1**, while quietly staging it correctly: in a `git add … && git commit` chain the commit never runs. Check `git status` rather than trusting the exit code, and use `git add -f` for a genuinely *new* file under there.

## The live target host: `zen3-nixos`

The repo lives here (`192.168.49.50`). It runs the AI stack: Strata (or Avalon, disabled) on `:8080`, sd-server (Flux-schnell) on `:8085`, Recallium, diamcp, llama-log-viewer, gpu-panel, nginx `*.ai.chrisdell.info`. Full details — llama-swap (disabled), the `-cram` OOM history, nginx layout, public HTTPS, the `/api/` split — in **`docs/zen3-nixos.md`**.

## Pi 5 netboot (aarch64) — currently switched OFF

A headless Raspberry Pi 5 network-boots NixOS from zen3. **None of this is deployed at the moment** (netboot imports commented out of `hosts/zen3-nixos/default.nix` since `dc54f4a`). Full journey + gotchas: **`docs/pi5-netboot.md`**.

## 3d-printer-server (Klipper on a Smoothieboard, live)

Host `3d-printer-server` = `192.168.49.60` (no autoRollback). Runs the `mkuf/prind` Klipper stack as three rootful podman units with Mainsail on nginx :80. Board is a **Smoothieboard (LPC1768)**.

- **Full runbook: `docs/klipper-3d-printer.md`.** Read it before touching this host.
- **MCU firmware:** `sudo klipper-firmware-update [--status|--to-sd DIR|--flash]` — the container tracks the floating `latest` tag and re-pulls on every start, so the host version drifts silently while the flashed firmware doesn't change.
- **"Mainsail doesn't load" is usually not a Mainsail problem** — klippy wedges and Moonraker's requests hang 60 s. Recovery: restart `podman-klipper` + `podman-moonraker`, then `FIRMWARE_RESTART`.
- **Open fault:** both thermistor readings sit at a stable but wrong ~81/86 °C and don't respond to heating. Leading suspect: the analog rail feeding the thermistor pullups. **Do not leave a heater running** — with an in-range-but-wrong reading Klipper holds 100 % duty and `max_temp` can't trip.

## llama-log-viewer

`crates/llama-log-viewer/` is a **zero-dependency Rust** app (stdlib only). Frontend (`index.html`, `app.js`, `style.css`) is embedded into the binary via `include_str!`.

- **Any frontend change requires rebuilding the Rust binary** (the served files come from the compiled binary, not the repo dir on disk).
- The index (trie over message sequences) is rebuilt on demand when new log files appear.
- Log files: one `.txt` per API call containing the complete context; formats handled: Qwen `<|im_start|>` and opencode `<system>…</system>` style.
- See `crates/llama-log-viewer/README.md` for API endpoints and design.

Rebuild + deploy on `zen3-nixos`:

```sh
sudo nixos-rebuild switch --flake . --max-jobs 1
sudo nixos-confirm
```

## stable-diffusion-cpp + sd-server + gpu-mode (zen3-nixos)

`stable-diffusion-cpp` is installed as a **Vulkan build** (nixpkgs default is CPU-only). Since 2026-11-06 the service runs **FLUX.1-schnell**; SDXL remains on disk for ad-hoc `sd-cli` use. `sd-server` (`hosts/zen3-nixos/ai/sd-server.nix`) runs on `127.0.0.1:8085`, no `wantedBy` — `gpu-mode sd` starts it and waits until `GET /v1/models` answers.

`gpu-mode` (`hosts/zen3-nixos/ai/gpu-mode.nix` + `./gpu-mode.sh`) makes the 32 GiB card a **lease**: `llm` (boot default, stops sd-server, starts strata, waits for `/v1/status` `loaded:true`), `sd` (stops strata, starts sd-server), `game`/`free`/`off` (stops both). The lease is exclusive by *unit state* — sd/game **stop** `strata.service` outright, so background traffic cannot auto-reload the 90 GB model into VRAM mid-game. Every switch also writes **`/var/lib/gpu-mode/lease`** (`llm|sd|game`), which the swap shim reads before the virtual model `r9700-current` is allowed to load an engine from cold.

Full details (weights, schnell recipe, VAE-tiling gotcha, SDXL test command, lease semantics): **`docs/sd-server.md`**.

## LFM3-1.7B on the RX 580 (`lfm3.service` — the second-card lane)

`hosts/zen3-nixos/ai/lfm3.nix`: stock llama.cpp **Vulkan** serving `LFM3-1.7B-Q4_K_M.gguf` on the **RX 580 = the console GPU** (`1002:67df`). Loopback `127.0.0.1:8086`; `lfm3.ai.chrisdell.info` (UI + API) and `/lfm3/` on the IP vhost.

- **Not part of the `gpu-mode` lease** — the unit pins `MESA_VK_DEVICE_SELECT=1002:67df!`, so the R9700 is invisible to it. Always on (`wantedBy`).
- **Server-side tools are ON** (`--tools all`) with `--tools-runtime podman:docker.io/library/python:3.11-slim` — **never drop the runtime flag on a reachable endpoint** (without it the tools execute as root). The unit needs `path = [ pkgs.podman ]`.
- The `lfm3.ai.chrisdell.info` vhost is allow-listed to LAN/VLAN10/WG/tailnet + the LAN /64 + leighhack's `2001:8b0:1d14::/48` (`deny all`).

Full details (ctx sizing, measured tok/s, reasoning-hybrid quirk, MCP not wired): **`docs/lfm3.md`**.

## Inkling-2-Mini swap lane (`inkling-2-mini.service` — now strata-inkling)

⚠️ **Switched from llama.cpp to Strata's own `strata-inkling` engine on 2026-11-24; bumped to the 0.2.23 bleeding edge on 2026-11-28** (engine 0.1.70, HIP/gfx1201, native **SQv2-20** pack + Vision-v2, **DFlash 2 drafting ON** — `dflash2.safetensors` sits beside the model and serve adds `--draft dflash2 --draft-beam 1 --draft-adapt` itself; DSpark files stay on disk as unread legacy). Upstream's 0.2.23 table puts the R9700 at **72.6→136.7–150.2 t/s decode** with exactly this config, and it is a **bleeding-edge test deploy**: fast mode is also ON by default for the R9700 (answers can shift; `STRATA_INK_SM120=0`), so re-verify depth behaviour before trusting it. Our C++ `inkling-conversation-park.diff` + the two multi-slot serve defences were **dropped** at this bump (inert at `parallel=1`; upstream #7226 now owns multi-slot retention) — restore from `c3befbcf` if `parallel=2` is ever retested; the three surviving serve diffs were rebased onto 0.2.23 chain-exact. Thinking Machines' Inkling 2 Mini (2026-11-20, Apache 2.0) is the one model here with a **depth wedge open upstream** — 81–122K prompts that must replace a resident context read "complete" (79K tokens in 10 s: skipped) and then never emit a token while the engine spins. Evidence, the four configurations that all wedge, and the one variable that changed it (`--chunk 512`, **still set** — one-line revert to `"2048"`) are in **`docs/inkling-depth-wedge-2026-11-24.md`**; upstream report **Niko1221/Strata#7096** — maintainer replied 2026-11-25; the three tests they asked for were **run 2026-11-25** and all completed (no reproduction at `--chunk 2048`, and the "190 s first chunk" reading was retracted as queue wait) — results and the reply in **`docs/inkling-7096-test-plan.md`**; no maintainer activity since, and no wedge fix named in the 0.2.22/0.2.23 notes, so the 0.1.70 + SQv2-20 + DFlash2 run is itself the next wedge probe.

- **Fallback = the old llama.cpp run line** (still in this file's git history and in `docs/inkling.md`): UD-Q4_K_XL, `-c 131072`, `-fa on`, `-ctk/-ctv q8_0`, `-b 1024 -ub 512` (load-bearing), `--device ROCm0` — 33–36 t/s, 131K, 99.9 % reuse, never wedged.
- **Files**: SQv2-20/SQ-15/SQ-10 + Vision-v2 + the DFlash 2 sidecar by `scripts/fetch-inkling-strata.sh` (size+sha pinned to v0.2.23's `inkling_family.py`, HF sources pinned to commits); the GGUF by `scripts/fetch-inkling-2-mini.sh`. Old SQ-20 v1 + Vision v1 + the DSpark files are recognised legacy — delete once `--check` passes on the new set.
- ⚠️ **A `nixos-rebuild switch` starts `strata.service` even while a partner engine is live** — after any switch on zen3: `sudo systemctl stop strata && sudo systemctl start inkling-2-mini`.

Full details (backend A/B, prefill curve, `-ub` sweep, why Flash-Next differs): **`docs/inkling.md`**.

## opencode supervisor plugin (`users/cjdell/opencode/plugins/supervisor.ts`)

A plugin of the auto-context family that lets the **LFM3 lane police the Strata lane**: it subscribes to opencode's thinking events and intervenes on long-horizon agent runs so they finish unattended. Live since 2026-11-11.

- **Large-steps-only policy**: a thinking step under 4000 chars is not supervised at all.
- Three gates: **(1) token collapse** (unique-char-8-gram ratio < 0.01 → interrupt + steer), **(2) verbatim loop** (≥3 consecutive similar BIG steps → deterministic interrupt), **(3) premature stop** (on `session.idle`, deterministic when unambiguous, LFM3 judge when ambiguous → queued nudge). Budgets: 4 loop + 3 stop nudges/h/session.
- **Judge lanes = fleet-wide**: `http://127.0.0.1:8086` first (zen3), then `http://192.168.49.50/lfm3/v1` via nginx.
- **Judge reliability**: LFM3 JSON prompts need `max_tokens 1200` (at ≤900 it dies `finish=length` with empty `content`).

Full details (ops traps, event-type gotchas): **`docs/opencode-supervisor.md`**.

## Recallium (memory server, live on zen3-nixos)

Recallium (`recalliumai/recallium` container, rootful podman like `diamcp`) is a memory server for AI agents: MCP + web UI + Postgres. Its LLM processing runs on the **Strata engine** (no cloud).

- **UI**: `http://192.168.49.50:9001`, `/recallium/`, or `https://recallium.ai.chrisdell.info/`
- **MCP**: `http://192.168.49.50/recallium-mcp` or `https://recallium-mcp.ai.chrisdell.info/`
- **REST**: `http://127.0.0.1:8001/api/...` or `https://recallium.ai.chrisdell.info/api/...`; Postgres on `127.0.0.1:5433`
- **Chain**: container → nginx `/recallium-llm/` → **`recallium-llm-shim` on `127.0.0.1:8090`** → **Strata on `127.0.0.1:8080/v1`**. The shim adds `chat_template_kwargs.enable_thinking=false` to `/chat/completions` bodies (Recallium asks for `max_tokens=2000` and Strata's `answer_room` spends 1488 of it thinking).
- **Operational essentials**: `POST /api/memories/` always returns 500 (upstream bug — the row is still created; read it back via `GET /api/memories/{id}`); there is no API to change the LLM model (edit `llm_provider_configs` in Postgres directly, then `sudo podman restart recallium`); zombie generations (a slow/looping model leaves an orphan that blocks the single slot — last resort is `sudo systemctl restart strata`); `recallium-healthcheck` oneshot must always exit 0.

Full usage docs: **`docs/recallium.md`**.

## hass-rs shadow hub (grafton-router, shadow mode)

`crates/home-assistant-rust` (upstream `cjdell/home-assistant-rust`) is a Rust rewrite of Home Assistant core that runs **beside** the real HA container on grafton-router. It is a git submodule, consumed as the `home-assistant-rust` **`git+file`** input (`flake = false`).

- **Config** is a `linkFarm`: generated `configuration.yaml` with Mosquitto at `192.168.49.1:1883` (client id `hass-rs-shadow`) and a `.storage` symlink to `/srv/homeassistant/config/.storage`. Areas, entity/device ids and `core.restore_state` are imported read-only from the live HA install.
- **Ports**: HA-compatible API on `127.0.0.1:8126` (loopback only), dashboard on `127.0.0.1:8125`.
- **Dashboard**: `https://hass-rs.home.chrisdell.info` → nginx → `:8125`. Server-rendered (Topcoat, pinned 0.6.2), **no login**; nginx allow-lists LAN/VLAN10/WG/tailnet + the LAN /64, then `deny all`. That is the whole authentication story — do not remove the allow-list.
- **Shadow mode**: `--no-automations`; the real HA owns the automations. Buttons/sliders *do* publish to `zigbee2mqtt/<dev>/set`, so do not click them in smoke tests.

Full details: **`docs/hass-rs.md`**.

## Thread border router / Matter over Thread (grafton-router, staged 2026-11-26 — radio flashed & verified, awaiting its USB socket there)

A spare **Sonoff ZBDongle-P** (TI CC2652P10, shield "C2652P") runs as a **Thread border
router radio** for Matter devices. ⚠️ This is the **community** firmware path: Sonoff's own
flasher is Zigbee-only for the CC2652P (their OTBA guide's "Thread" entry is the newer
Dongle-PP10). RCP firmware = Koenkk `ot-ti` 2025.3.1 `CC1352P2_CC2652P_launchpad` build
(pinned sha256 in the script), flashed via `nixpkgs` `cc2538-bsl --bootloader-sonoff-usb` —
`sudo ./scripts/flash-thread-rcp.sh flash` on the box the stick is plugged into, no disassembly.

- **Service**: `hosts/grafton-router/services/otbr.nix` — official `openthread/border-router`
  image (digest-pinned) on host network, `OT_RCP_DEVICE=spinel+hdlc+uart:///dev/otbr-rcp?uart-baudrate=460800`
  (no HW flow control), infra iface `lan`, REST on loopback :8081, mesh state persists in
  `/srv/otbr/thread` (back it up; loss = recreate mesh + re-commission devices).
- **Device identity**: this stick is the **CP2102N** P revision (`10c4:ea60`) with a
  **unique serial** → udev matches the serial (`rcpSerial` in otbr.nix) and symlinks
  `/dev/otbr-rcp`; it can sit in any USB socket, and the box's other serial adapters
  (idle CH340 on 1-7, an FTDI) can never be grabbed. Swapping the physical stick ⇒ update
  `rcpSerial` (empty = service fully inert). Radio verified after flashing with
  `otbr-agent --radio-version` → `OPENTHREAD/1.4.0-Koenkk-2025.3.1; CC13XX_CC26XX`.
- **Firewall**: `forward` is `policy drop` here — the `lan ↔ wpan0` pair in
  `networking/firewall.nix` is load-bearing; otbr's own `OT_FORWARD_INGRESS` ip6tables chain
  (mesh-into-unicast filter) also shows up and is expected, not cruft.
- **Never let this unit start during activation** (proven 2026-11-27: a unit failing to
  start mid-switch aborted the switch AFTER the profile moved → autoRollback REBOOTED the
  router 5 min later). `podman-otbr` is `wantedBy=[ ]`; the lifecycle is udev
  (`TAG+="systemd"`+`ENV{SYSTEMD_WANTS}="otbr-rcp-plug.service"` on the stick's
  rule — `RUN+="systemd"` is program-exec and NixOS rejects it at build time)
  plus an `otbr-udev-nudge` oneshot (boot + first-rule-deployment). Four
  traps learned live: (1) **never** drive this from a systemd `.path` unit —
  `PathExistsGlob` re-triggers whenever the triggered unit *deactivates*, so a
  oneshot loops at script-execution speed (2757 activations/2 min measured;
  systemd.path(5) semantics, no udev/container involvement). (2) The plug unit
  guards on device `inode:ctime` vs `/run/otbr-rcp-plug.state` so repeat events
  no-op — and must never run `udevadm trigger` itself (trigger inside the unit
  its own rule starts = the same loop). (3) podman `--device` resolves symlink
  sources — the explicit `src:target` form is mandatory or the agent ENOENTs
  the radio URL. (4) `systemctl try-restart` on an inactive unit is a silent
  no-op — the plug uses plain `restart`.
- **HA**: no HAOS add-ons on this fleet — add the `otbr` integration (`http://127.0.0.1:8081`)
  → `thread` integration appears → set preferred network → commission via the existing
  matter-server (BLE hci0). Upstream caveat: one closed report of OTBR losing the CC2652P RCP
  when a device joins — the rollback is flashing any Koenkk Z-Stack coordinator hex back.

Full runbook + hashes: **`docs/thread-border-router.md`**.

## DeepSeek Harness web GUI (`dsh-web-harness`, live on zen3-nixos + grafton-router)

The forked DeepSeek Harness Web GUI, as an always-on service: `common/dsh-web-service.nix` (`services.dshWebHarness`), enabled by `hosts/zen3-nixos/dsh-harness.nix` (`192.168.49.50:3080`) and `hosts/grafton-router/dsh-harness.nix` (`192.168.49.1:3080`).

- **The bare URL is `401` by design.** `dsh web` mints a random launch token per process; that URL is the bootstrap. Get the live one with **`dsh-web-url`** (prints the LAN URL; `--local` for loopback, `--open` to open it in a desktop browser).
- **What it mints is the bookmark.** The token sets an HttpOnly, SameSite=Strict `dsh-auth-…` cookie, bound to the authority it was issued for and signed with a durable secret, so it survives restarts and rebuilds. It lives `services.dshWebHarness.cookieMaxAgeDays` (default 3650 days).
- **Don't undo the `!!js` line** in the module's cordis patch layer — a patch **replaces** the matched row's whole `config`, so the row restates `trustedHosts: !!js ctx.webRuntime.trustedHosts` verbatim.

Full details: **`docs/dsh-harness.md`**.

## meter-relay-rs (grafton-router, live)

The solar-inverter meter relay on **grafton-router** is built from the Rust crate at `crates/meter-relay-rs` in this repo. It reads the grid meter over serial Modbus RTU, re-serves those registers to the inverters, nudges them with per-inverter PIDs so grid export tracks `MR_METER_TARGET_POWER`, charges the batteries in the Octopus Go window, publishes to Home Assistant + InfluxDB, and serves a Solid.js dashboard on `:8484`
(`https://meter.home.chrisdell.info` from our networks — allow-listed nginx vhost,
no login, SSE-aware).

- **The endpoint→role mapping is discovered at startup** (the ports are not stable). `MR_*_PORT`/`MR_STATS_PORT` are **hints**; at startup `src/discovery.rs` *listens* for each inverter's own meter polls and *probes* only the endpoints that stayed silent. `MR_DISCOVERY_STRICT=true` (the deployed setting) refuses to start when a required connection cannot be placed.
- **Every connection reconnects on its own** (250 ms backoff doubling to 10 s). `/api/connections` and the diagnostics page make drops visible.
- **The grid meter's identity is a probe answer, not a path**: startup discovery probes every kernel-enumerated port (`src/serial.rs`, `MR_SERIAL_AUTO`); if the live meter adapter's node vanishes from the bus for `MR_METER_GONE_AFTER_MS` (default 60 s) the relay exits and the systemd restart re-places it — the 2026-11-27 FT232R death was 9 h of re-dialling a dead by-id path while the plant ran on a frozen reading. `MR_SERIAL_EXCLUDE=/dev/otbr-rcp` keeps probes off the Thread radio while otbr holds it.
- **A stale grid reading defaults to 0 and the plant holds**: meter registers have a freshness window; stale ones — **flow only, power and current** — read 0 (voltage, apparent power and energy counters keep their last believable value: an inverter cross-checks its meter, and 45 W at 0.00 V latched a Solis `Meter Select Fail` on 2026-11-27; cold boot serves a believable 230 V for the same reason). The central PID `hold()`s rather than chase the fake 0; per-inverter loops keep running on live battery readings.
- **It pushes on problems**: `src/alerts.rs` debounces stale feed / dead links (60 s grace) onto `notify.*` services from `MR_ALERT_HA_SERVICES` + `sensor.meter_relay_alerts`; a relay that cannot start alerts via the `meter-relay-alert.service` `OnFailure=` unit (rate-limited 10 min, RECOVERED push on the first clean run). Live test: `sudo kill -9 $(pidof meter-relay)`.
- **A deaf inverter is not a dead inverter — the BMS switches are its remote power-cycle**: when solis1's RS485 slave latched (22:16, right as the relay's own uncapped probe sagged the bank), the recovery that worked was **opening both `switch.jk_bms_[12]_discharge_switch` entities in HA for 60 s** at near-zero bank current — the inverters' comms stacks ride the DC side, so battery isolation IS a power-cycle; it answered the bus within 65 s (43007 comes up 190 = on, not latched). Check first: HA's `switch.*` namespace has no plug on the inverter, there is no second comms path, and a YamBMS board restart (`button.yambms_board_restart`) is harmless but fixed nothing. The bank's own telemetry settles any "is the refusal real" question: `requested_discharge_current` 0.0 A against `requested_charge_current` 80.0 A, SOC/ volts/ zero errors. Full night-one narrative (the 2970 W probe mistake, the retry storm that choked the shared stats lane, the recovery): `docs/meter-relay.md`.
- **The plant is a priority list**, not two hardcoded inverters. `MR_INVERTERS` orders it; each entry takes `MR_<ID>_*` overrides. Since 2026-11-28 it is **`solis,solis2,solax`** and `MR_<ID>_PRIMARY` splits that order into a **primary group** (both Solises) and a **reserve** (the Solax). Since 2026-11-30 (**efficiency first** — `MR_METER_TARGET_POWER = "0"`, no standing export) the group runs **one lead at a time**: below the lead's *learned* authority (capped at its own rating) a single inverter carries the whole house, the second Solis takes only the overflow, and the Solax stays third, waking past the *group's* summed authority (~6.6 kW) rather than one unit's. The lead role **rotates daily** between the two Solises (`MR_LEAD_ROTATE_MS = "86400000"`, epoch parity, non-reporting members skipped; hourly for its first day) — wear is spread across time now, not across units at once — and a primary that stands by with nothing to do for 10 min is **put fully off** via the Solis remote on/off register **43007 (FC6: 222=off, 190=on** — proven live 2026-11-30 in both directions, wake <60 s; `MR_<ID>_SLEEP_STANDBY`, driver `power_ctrl` in `inverters.rs`) — **except the unit the PV array is wired to while the sun window is open** (`MR_SOLIS_PV` on solis1, the flaw found 2026-12-02: the daily rotation makes the PV unit the *standing* member every other day, every sleep gate passes from about dawn, and no wake override knows the sun is up — a remote-off bridge discards its own harvest and cannot report its solar register either). The window (`Allocator::pv_watch`) is a strict ladder, never a mix: fresh Home Assistant `sun.sun` (polled every 5 min by `sun_loop`) → computed from `MR_PV_SUN_LAT/LON` by the sunrise equation (`sun_events`, almanac-tested ±10 min, the tier that keeps MR independent of HA — coords or none, half a pair is a startup refusal) → **neither = fail-safe open, PV never sleeps** (sensible default: night sleep needs a positive answer from a real source). `MR_PV_SUN_MARGIN_MS` (15 min live) pads both sides, so the wake lands before first light even under a dark latch — the window wake outranks the latch, making the PV unit dark standby's reliable sunrise witness whose `solar` reading the exit can actually see. At night the PV unit is an ordinary sleep candidate again (its ~121 W idle reclaimed, dark included); `sun` (`source`/instants) is in `/api/status` and the dashboard shows it as a Sun-window KPI). The allocator only states a wish (`desired_sleep`), `Controller::sleep_loop` writes the register and the **polled** 43007 decides reality, a sleeper contributes **zero** authority (it answers the bus while off — the experiment proved a remote-off unit is NOT `stale`, and the old code summed its 3.6 kW anyway), is never a rotation candidate until `SLEEP_BOOT_MARGIN_MS` past its wake, is woken 5 min + 90 s before its lead turn, **and is woken the instant the plant runs dry** — reserve activity is a wake-now override, and there reachability is bus freshness (`fresh_now`), **never** `authority.available()`: `observe` marks every sleeper unseen (that is how its watts leave the group limits), so a guard keyed on availability makes the override dead for all sleepers — live 2026-12-01: solis2 slept from 05:40 while evening demand pinned the central PID at lead + Solax authority importing a kW until the midnight rotation; `unmet_demand_past_the_awake_group_wakes_the_standing_sleeper` pins the fix). The Go-window charge still runs both Solises at full `charge_power` simultaneously (owner: night charge needs max power; `split_charge` is deliberately not rotated) and the charge regime never sleeps anything. When the **bank itself** refuses — every sleep-capable primary fresh, awake, and measuring (almost) zero delivered **watts** while demand keeps asking, sustained 5 min (the signal is the measured flow, **not** the learned authority: a collapsed estimate chases its own floor back up because the loop commands whatever it estimates, so it oscillates), no sun — **dark standby** (`MR_DARK_STANDBY_PROBE_MS`, 30 min live) lifts the lead/last-one-up exemptions and sleeps the whole group, probing one rotation-parity unit per period **capped to 300 W while the latch holds** (a sleeper's learned authority is frozen or re-climbing to rating — handing it to the probe drove 2970 W into a sagging, nearly-empty bank once, live 22:16, hence `DARK_PROBE_CAP_W`): sustained watts / sun / stale probe / charge-window each end it; a measurement blackout never enters it (an empty bank at 19:5x 2026-11-30 kept three bridges warm refusing 1441 W — this is why it exists). Entry needs one refusing **witness** measured awake (shared BMS — it proves refusal for off siblings, so a bridge that died on the bus mid-release can't strand the plant warm; probe designation then prefers bus-reachable members, and a sleeper that's unreachable is exempted from the reserve-engaged wake). Default primary is the first entry, so other hosts are unchanged. `lead`/`asleep` are in `/api/status` and the dashboard shows which unit is on duty or sleeping. Full story: `docs/meter-relay.md`. The second Solis (S6 hybrid, meter line `:2003` on an FT232R — needs `modprobe ftdi_sio` on the pi, persisted in `/etc/init.d/S02modules`) speaks the Eastron **SDM630** three-phase meter dialect (`MR_<ID>_METER_DIALECT = "sdm630"`, `MR_<ID>_METER_POLL` for discovery; `eem` remains the default). It was armed charge-only on 2026-11-28, commissioned on-grid the same morning (the blocker was Solis `43110` **bit 2**, the Off-Grid *switch* inside the Off-grid page — not the Work Mode radio), and found to be **driving the plant into an oscillation**: its battery registers (33133/34/49) mirror the **BMS/CAN** stream rather than measuring the inverter — `33134` is byte-for-byte the bank current and `33149` even flaps sign with `33135` — so its per-inverter PID was fed solis1's work as its own error and limit-cycled **±3.9 kW at ~66 s** all night. Fix: `MR_SOLIS2_POWER_SOURCE = "ac"`, which measures that loop (and its freshness gate) by **Inverting Power (33151-52)** — valid because solis2 has no PV and no load output, so every AC watt is a battery watt. That register is also published as `sensor.<prefix>_inverting_power` and shown as the *actual* row for both Solises. Since 2026-12-01 the phantom is **retired everywhere, not merely avoided**: `SolisInverter::readings()` publishes `battery_power` as **NaN for any AC-source unit** — one choke point, so Home Assistant's battery trio (`power`/`charge_power`/`discharge_power`) is never published, `/api/status` carries `null`, the dashboard has no figure left to show, and `an_ac_measured_unit_publishes_no_battery_power_at_all` pins it — and `Controller::retire_phantom_battery_entities` deletes the entities older builds created (`sensor.solis2_battery_*`) with a startup REST `DELETE`, since this HA integration pushes states and has no retained-discovery to un-publish anything. Inverting power is now the **only** power figure for solis2 — and the energy path for it: since 2026-12-01 the relay splits that signed figure into `sensor.solis2_ac_charge_power`/`…_ac_discharge_power`, two HA Riemann-sum helpers integrate them, and `.storage/energy` has a solis2 battery row over the pair (grid cost rides the relay's price entities: `MR_PRICE_IMPORT_DAY/NIGHT` 34.25p/9.40p, `MR_PRICE_EXPORT` 12p, published on `sensor.energy_current_price_per_kwh`/`…export…` — the tariff lives in the module, not in `.storage`). The first Solis is officially **Solis1** (`MR_SOLIS_NAME` — the bare brand read as both "Solis the brand" and "this unit" once a second Solis existed; the internal id stays `solis`, keeping `MR_SOLIS_*` vars and `/api` ids stable; since the 2026-12-01 naming pass the HA entity prefix is `solis1` too — `sensor.solis1_*`, renamed across helpers, energy config, Lovelace and statistics metadata, the old `sensor.inverter_*` ids live only in git history). Sign guarantees are pinned by tests, not argued — see `PowerSource` in `inverters.rs`. Discharge armed into the group the same evening, **ceilings and `NUDGE_LIMIT` at each unit's own rating — 3600 W / 3000 W** (owner's spec: a full sweep of both units' register maps found **no rated-power register on the bus**, so these numbers are the plate, not a measurement; CCL/DCL are the same 81.0 A on both because the bank has one BMS, so the *pair* is pack-capped near 125 A of a 162 A DCL, and solis2's Max-Grid-Charge-Current is 30 A against solis1's 99 A). **The nudge limit is the inner loop's only lever**, so a clamp below the allocator's ceiling caps the command anyway and the authority learner reads the shortfall as the battery refusing power → collapse to the 150 W floor. Full story + register table + arming checklist: `docs/meter-relay.md`.
- **The authority learner has two traps that only a *group* springs** (`allocation.rs`): it relaxed an estimate back up only while the loop *leaned on* that estimate — a collapsed member could stay starved forever if nothing ever asked it for real power (the earn-back path is now gated on power actually flowing, and gating it on the *command* just moves the dead zone down; under the 2026-11-30 lead rotation the *rotation itself* guarantees every member gets commanded real demand within an hour, which is what keeps a standing member's estimate honest); and the split hands an inverter its demand the instant the relay starts, seconds before its own loop can wind the nudge up, which measured as a refusal and collapsed 3.0 kW → 163 W in under 4 s (hence a 15 s `grace_until` after start or after a measurement gap closes). If a member "refuses power" after a restart, check for one of these before blaming the pack.
- **Allocation fills lead-first in both directions** (2026-11-30): one inverter before two — the primary group's lead up to its authority, then the group's other member, then the reserve; surplus the lead cannot absorb spills down the same order.
- **Home Assistant is telemetry, never a control gate.** After the 2026-12-03 core update briefly stopped the Go charge, `read_boolean` is tri-state: the `octopus_go` gate **holds the last confirmed toggle** across HA outages (holding is provably right — HA is the boolean's only writer and restores it across its own restarts) and the last confirmed value persists to `/var/lib/meter-relay/octopus-go` (`StateDirectory`, `MR_STATE_DIR`), so a relay restart while HA is down still runs the night's charge — a confirmed *off* survives too. The sun ladder (`sun.sun` → computed almanac → fail-safe open) was already the model for this.
- **Module**: `hosts/grafton-router/services/meter-relay.nix` is the relay's entire configuration — the plant is declared there as an attrset applied via systemd `Environment`.
- **Build**: the crate lives in this repo; the root flake builds it. No Rust toolchain on grafton-router — use `nix shell nixpkgs#cargo nixpkgs#rustc nixpkgs#pkg-config nixpkgs#stdenv.cc nixpkgs#udev.dev nixpkgs#clippy --command bash -c 'cd crates/meter-relay-rs && cargo test && cargo clippy --all-targets -- -D warnings'`.
- **Deploy**: `scripts/deploy-meter-relay.sh` does all of the below and verifies the result (`--no-rebuild` evaluates and reports only; it refuses to switch on any host but grafton-router). By hand: `git status crates/meter-relay-rs` → `git add -A crates/meter-relay-rs` (new files must be staged or Nix cannot see them) → `git commit` → `sudo nixos-rebuild switch --flake .` → `sudo nixos-confirm` → `systemctl status meter-relay && journalctl -u meter-relay -f`.
  ⚠️ **Confirm even when `switch` exits non-zero.** On grafton-router a known `podman-otbr.service` mid-activation failure aborts `switch-to-configuration` with `status 4` **after** the system profile has already moved (`/run/current-system` is the new store path) — and it starts `auto-rollback.timer`. A `switch && nixos-confirm` chain then **skips the confirm** (short-circuited by the non-zero rc), so `system-good` still points at the *old* generation and the router **reboots itself ~5 min later**. So: don't rely on `&&`; after any switch (success or a status-4 abort), check `readlink /run/current-system` and, if it is the intended generation, run `sudo nixos-confirm` unconditionally. (Proven live 2026-12-10: an `MR_MAX_GRID_IMPORT` deploy failed on `podman-otbr` with rc=4, the profile moved, `auto-rollback.timer` started, and a manual `nixos-confirm` stopped the pending reboot.)

Full details (discovery, estimator, known gaps, failure modes): **`docs/meter-relay.md`**.

## Avalon (Qwen3.8-Flash-Next on the R9700 — DISABLED 2026-11-04, same day)

Avalon (github.com/freriadoc/Avalon) replaced Strata on `:8080` on 2026-11-04 — deliberately, keeping **every client URL identical**. It is a fork of llama.cpp tuned for exactly the one model this box serves (Qwen3.8-Flash-Next, 512-expert MoE), with the experts hosted in system RAM, a GPU expert cache prefilled from `moe-cache-ranking.bin`, MTP speculative decoding from a shared draft head, and fused RDNA kernels. **Rolled back to Strata on 2026-11-04** — the flip-back is the import swap in `hosts/zen3-nixos/ai/default.nix` (comment `./avalon.nix`, uncomment `./strata.nix`) **plus** restoring `gpu-mode.sh` + `sd-server.nix` to the matching era's version from git history.

Full details (flake, service, model data, rollback procedure): **`docs/avalon.md`**.

## Strata (Qwen3.8-Flash-Next on the R9700 — LIVE AGAIN since 2026-11-04)

The serving engine is **Strata** (a separate stack from llama.cpp), on **v0.2.23** (tag `4560d037`, engine **0.1.70** — verified live on `/v1/status`; the release manifest's 0.1.69 is stale, the binary is 0.1.70). Bumped back to bleeding edge on **2026-11-29** (commit `f23da41`, port to the 0.2.16 `engine/ terminal/` tree layout; the kernel-audit diff is dropped, not yet re-based onto the new tree) as the "re-test Flash-Next on 0.1.6x/0.1.70" the prefill-stall docs call for. **This re-exposes the lane to upstream #6420** (layers 18-22 prompt-read spin, closed as housekeeping not fixed — `docs/strata-prefill-stall-2026-11-20.md`); #6420 has **not** been reproduced since the bump (zero `no progress`/`exit -6`/restarts). The one anomaly observed — a cluster of **90-210 s inter-turn pauses** (queued request idle, engine silent, then full 60-70 tok/s again) at 16:43-17:06 — was **confined to the first 40 minutes of the 0.2.23 run and never recurred**: over 8 h and 452 requests of real agent traffic after it, every silent stretch ≥90 s in the journal was proven idle (the last engine line before each was a `done:`; `si=so=0`, no reclaim), and a queue-conditional trap (fires only on `in_flight≥1`/client-conns **while** the engine journal is silent ≥45 s, 3 h × 2 windows) caught nothing. Read as **warm-up** (cold conversation cache, checkpoint pool, 94 GB GGUF page cache); lane stays on 0.2.23. The **known-good revert** is `git revert f23da41` (back to 0.2.13.1+main-13eedf55 / engine 0.1.59.1, the pin that ran 11-13→11-18 and 11-20→11-29 clean), or the untested upstream remedy `drafting = "mtp"` in `strata.nix`.

- **One request at a time** (`/v1/status` → `concurrency.serving: 1`): Strata's batching is available but off by default — toggled by **`strata-batch on|off|status`**. Measured on 0.2.13.1 with it ON, then switched back off: slots cost 2.34 GiB VRAM + 85 MiB×2 DFlash2 slot-drafters and ~10 GiB pinned RAM, shrinking the expert cache 24.54→21.99 GiB (−10.3 %); a *lone* stream decodes 39.2 vs 56.9 tok/s. Analysis: **`docs/strata-batching.md`**.
- **The whole card is a lease, not an allocation**: `gpu-mode sd|game` **stops `strata.service` outright** — do not "restart it for good measure" while testing SD or gaming.
- **DFlash2 is LIVE as the drafter** (`"drafting": "dflash2"` in `strata.nix`'s `configFile`): 0.2.10 made it the `auto` pick for Qwen3.8-Flash-Next on CUDA/HIP/Metal/SYCL. Since 0.2.12 `auto` now picks MTP on gfx1201 (the DFlash2 prompt stall is open), so the explicit `"drafting": "dflash2"` is what we run. `"drafting": "mtp"` remains the one-line revert.
- **One pack live, two kept as schema**: `config.ai.strataModel` = `"ud-iq4-xs-v31"` (Unsloth's Dynamic v3.1 re-cut of UD-IQ4_XS, 93.7 GB / 4 shards, live since 2026-11-05 15:20). The old three-shard UD-IQ4_XS and the GSQ-RCO IQ3_S GGUFs have been deleted.
- **Second family, selectable since 2026-11-18**: `models.qwen36-ud-q4-k-xl` — Qwen3.6-35B-A3B (35B MoE / 3B active / 256 experts / top-8, arch `qwen35moe`). An own-path engine: reads ONE GGUF in place, no iq_pack, no expert profile, no PLE shard, no `--resident-budget-gib`. Run line = `--native <gguf> --max-context 131072 --prefill auto --mtp 2`. **On the pinned 0.1.59.1, 256K cannot be fully VRAM-resident at UD-Q4_K_XL** (weights+KV = 32.83 GiB before buffers; ceiling ≈145–167K, and `--max-context 262144` starts *silently in hybrid mode* — upstream's fit rule only predicts starting) — quant options that do fit, the memory model, and the safe test: **`docs/qwen36-256k-vram.md`**.
- **Qwen3.6 q36 lanes on engine 0.1.67, MEASURED 2026-11-26**: engine 0.1.6x has KV widths on this path (`--kv fp32|fp16|fp8|fp4`; at 262,144 that is 11.56 -> **1.65 GiB** fp4), so the existing `UD-Q4_K_XL` file does 256K **fully resident** - measured, not predicted: `every routed expert in VRAM (18.75 GiB)`, 2,567 MiB free, decode **165 tok/s cold / 48.4 at 138K fill / 24.9 at 258K fill**. Three lanes on the v0.2.21 build (`hosts/zen3-nixos/ai/strata-q36-package.nix`, target `strata-q36` only; `nix build .#strata-q36`) while Flash-Next stays on 0.1.59.1: `qwen36-256k-fp4` (8097, the 256K default), `qwen36-256k-fp8` (8096, 19.6 at 253K - slower at depth, better KL), `qwen36-128k-fp8` (8099, 131072 + fp8 cache). **The 128K lane is the big result**: narrowing the cache there is worth **3.25x at 60K fill and 4.15x at 122K** (75.4 / 49.0 tok/s against fp32 KV's 23.2 / 11.8 on the same engine), because the depth collapse is the dense attention read - NOT the K-quant loader bug (#3925, #5595) this file previously suspected: on 0.1.67 with fp32 KV the 60K-fill decode is 23.2 against the pin's ~22.5, i.e. unchanged. What 0.1.67 does add is MTP, which was **dead on the pin** (`drafts accepted 0 of 0` on every request in `/var/lib/strata-qwen36-ud-q4-k-xl/strata.log`) and is worth +63 % cold; `--mtp 2` beats 0 and 3. Measurement harness: `scripts/qwen36-256k-check.sh` (`status` / `go fp4|fp8|128kfp8` / `single` / `restore`), full tables in **`docs/qwen36-256k-vram.md`**.
- **Third Flash-Next pack, selectable since 2026-11-22**: `models.coder-iq1m` — Qwen3.8-Flash-Next Coder (IQ1_M, 58.4 GB in two shards). DFlash2 must NOT be configured for it (`dflash2 = false`).
- **Model choice via the API — `strata-swap`, live on `:8080` since 2026-11-18**: the shim owns `127.0.0.1:8080`; the engines moved behind it (primary `strata.service` → `:8091`; one unit per selectable model → `:8092+`). A request whose `model` exactly names a non-live engine triggers a SWAP — wait for the live engine's `activity.in_flight` to drain → stop live unit → wait for free VRAM → `systemctl start strata-<key>` → poll `/v1/status` `loaded:true` → forward the buffered request. Name-blind traffic follows the live engine.
- **Virtual model `r9700-current` (since 2026-12-21)** — a name for the **card**, not an engine. Naming it **never swaps**: whatever is resident answers. If nothing is resident the shim loads the primary lane (`qwen38-looped`), but only while `/var/lib/gpu-mode/lease` says `llm` (`gpu-mode.sh` writes it on every switch; absent = boot = llm) — so a background agent can never grab VRAM during `gpu-mode sd|game`. Advertised on `/v1/models` as loaded with the live lane's `meta.n_ctx`, so opencode's picker shows it without any client config. Per-alias counters are on `GET /swap/metrics` (`aliases`) and `…/swap/metrics/prometheus` (`strata_swap_alias_*`). Use it for agents that only need "competent"; name a model explicitly when you want a specific one.
- **The engine does not run on nixpkgs' ROCm — it runs on a store-built ROCm 10.0.0** (`hosts/zen3-nixos/ai/rocm10-runtime.nix`). Do not "simplify" it back to `pkgs.rocmPackages`.
- **Verify the running engine, don't assume**: `systemctl show strata -p ExecStart` and `readlink /proc/$(pgrep -f '[b]in/strata --serve')/exe` must show the store path from the latest build.
- **Deploy**: edit `strata-package.nix`, `nix build .#strata --no-link`, then `sudo nixos-rebuild switch --flake .` (zen3-nixos has autoRollback commented out — no `nixos-confirm`).

Full details (0.1.43/0.1.44/0.2.12 answer-changing defaults, the #879 audit, the fp16-overflow clamps, the hang-watchdog class, the 0.2.17 port notes, the swap shim contract): **`docs/strata.md`**.

## Looped Flash-Next lane (`qwen38-looped` — the Strata primary/fallback, selectable by name since 2026-12-03)

A third way to run **the same v31 pack**: the recurrent-depth adapter from `alesha-pro/Looped-Qwen3.8-Flash-Next` (268 MB, MIT — loops core layers 16–31 T times, T=2 → 64 effective layer applications, base weights 100 % frozen) on the `alesha-pro/Strata` fork `feat/looped-qwen4exp@d16b9bb` (bumped 2026-12-13 from `aebf1cf` for the two loop-path correctness fixes: **GDN value-head LoRAs uploaded in the GGUF's tiled order** — the HF order misrouted 46 of 48 value heads in every looped GDN layer — and **`ssm_conv_channels` as the prefill `kGdnQkv` LoRA stride**, which a shadowed local `C` had been feeding `cublasSgemm` wrong, silently skipping the GDN qkv LoRA delta on the prompt path) — engine **0.1.70, the same one the main lane runs** (the fork base is still upstream main in our v0.2.23 era; upstream PR **#7673 merged 2026-12-04 into v0.2.26**, so the fold-back is open, but the two 12-07 fixes are not upstream yet — keep the fork until they back-merge).

- **Strata primary/fallback since 2026-12-21** (`ai.strataModel = "qwen38-looped"`): `strata.service` runs it and it remains selectable by name. Since 2026-12-26 the idle-card default is Radiance `breadchonk-nano` (`ai.defaultSwapEngine`), so `gpu-mode llm` and a cold `r9700-current` request load Breadchonk instead. The stock unit is `strata-ud-iq4-xs-v31`.
- **Switch by name on :8080**: `qwen3.8-flash-next-unsloth-ud-iq4-xs-v31-looped` ↔ `qwen3.8-flash-next-unsloth-ud-iq4-xs-v31`. **T is fixed at startup per unit** — the fork lacks #7673's per-request `loop_passes` override, and name-blind traffic (Recallium, whose shim forces thinking OFF) follows the live engine, so whatever is resident gets the name-blind traffic.
- **The trade** (authors' paired eval): thinking tokens −33.5 %, LiveCodeBench v6 +8 pp at T=2, total wall-clock ~flat; **per-token decode −~30 %** and **−4.2 pp on non-thinking direct** at T=2. Kept as the Strata fallback for long-think agentic work; the −4.2 pp is the cost Recallium's thinking-off traffic can pay when this lane is live. **Measured here: 48.4 tok/s decode at T=2** (stock lane 62–68) — matches the Strix Halo report, swap ~35 s either way.
- `--loop-cd-omega` stays 0 (upstream uses 0.15 only for T=3). **The fork REFUSES `--batch` with `--loop-adapter`** — the entry's `noBatch` pins its batch config to parallel=1 so `strata-batch on` cannot crash-loop it. DFlash2 drafts normally at T=2 (88–91 % acceptance per fork + the Strix Halo run).
- **Adapters live on `/models-nvme`** (on the fast WD_BLACK root, with the rest of the models): `scripts/fetch-looped-flash-next.sh`, HF commits + sha256 pinned — sliderforthewin's **merged** ckpt live (measured faster than the original), alesha-pro's original beside it for adapter A/B.

Details (flags, memory model, our numbers, revert): **`docs/looped-flash-next.md`**.

## Qwen4-35B-A3B lanes (`qwen4-vk` = max speed, `strata-qwen4-35b-a3b` = :8080 swap)

**Qwen4-35B-A3B** (2026-12-03, Apache-2.0) is the first public model on the
`qwen4exp` family's small `q4_lite` shape — the same architecture line as our
Flash-Next lanes (35B/~3.8B active, 40 layers = 3×Gated DeltaNet + 1×Qwen
Sparse Attention per block, 256 experts top-8+1, the 20B n-gram **engram**
table, native MTP head, **1M** context, multimodal). Two engines share the
R9700 lease for it; **the fastest fork is `qwen4-vk`, and we run it**.

- **`qwen4-vk.service` — the max-speed lane (:8102)**: `harsha-gouru/qwen4-vk`
  (MIT, pinned `5300c0d`, `./qwen4-vk-package.nix`) is a from-scratch C++17 +
  **Vulkan 1.3** engine (42 SPIR-V Wave64/WMMA shaders, zero ROCm, zero GGUF)
  measured on this exact card: routed MoE packed to **NVFP4** (16.88 GiB) +
  per-row FP8 dense, 20.5 GiB engram CPU-mmapped (**0 GiB VRAM**), 262K
  **lossless FP16 KV**, and RadixArk **DFlash2 K=4** — upstream at this pin
  measures **130.1 tok/s B=1 / 173.9 tok/s with DFlash2** (Dec-5 commits:
  4-wave `gdn_step`, `s_lut2` LUTs, double-buffered B=1 command buffer, bug
  fixes) / 26.52 GiB / 2.71 s cold load. K=4 is the binary's `--spec-k`
  default and
  `auto` prefers DFlash2 when `dflash2_meta.json` is present, so the max run
  line is just `systemctl start qwen4-vk`. **A :8080 swap entry since
  2026-12-11**: `strata-swap.py` has a `kind = "vk"` dialect for it (`/health`
  answering = loaded — server.py opens its HTTP side only after the engine
  prints READY — and the drain rule counts the shim's own proxied streams,
  because that engine reports no in-flight count anywhere), so naming
  `qwen4-35b-a3b` on :8080 swaps the card like any other lane (measured 14 s in,
  40 s back to flash-next). Direct routes still work: `127.0.0.1:8102`,
  `/qwen4-vk/` on the IP vhost, allow-listed `qwen4-vk.ai.chrisdell.info`.
  The swap-table entry is what puts the unit in `ai.strataEngineUnits` (the
  gpu-mode stop list) — naming it there as well would list it twice; no
  `wantedBy`; `MESA_VK_DEVICE_SELECT=1002:7551!` pin. Data:
  `scripts/fetch-qwen4-vk.sh` (official `Qwen/Qwen4-35B-A3B-FP8` 33 shards
  ~57 GB + `RadixArk/…-Dflash2`, size+sha256 pinned, `REV=HEAD` lesson same
  as the other fetchers) → `scripts/pack-qwen4-vk.sh` (pack_weights →
  repack_dense_fp8 → pack_mtp → pack_dflash2 into
  `/models-nvme/qwen4-vk/models/qwen4-nvfp4-bf16`; the two argparse-less
  upstream scripts are patched in-tree to read `$QWEN4_VK_MODELS`).
- **`strata-qwen4-35b-a3b` — the :8080 swap lane (:8101)**: Unsloth's
  `UD-Q4_K_XL` on **official Strata tag v0.2.29** (Niko1221/Strata@3f72fa2,
  `-DSTRATA_GEOMETRY=q4_lite`; #7774 merged, q4_lite shipped in v0.2.26; the
  PR-branch pin ran 12-04→12-11 and is in git history). Smoke-measured
  **135–143 tok/s** on this card with the Dec-7 MTP draft layer. **Switch by
  name on :8080**: `qwen4-35b-a3b-ud-q4_k_xl`. Text-only (`vision = null`),
  MTP `--spec 4` — DFlash2 in Strata is still NVIDIA-only; open PRs
  **#9165/#9169** bring the gfx12 batch stack + DFlash2 defaults (CyberZenSec
  measured 228 tok/s aggregate at 6×128K on one R9700 with them).
- **The Strata run line has three load-bearing quirks** (all from the PR's
  `docs/QWEN4_35B.md`): `--native` is the **40-block trunk view**
  (`qwen4_split_gguf.py` splits llama.cpp's merged tensors and drops the
  in-file MTP tail — the guard still refuses the raw 41-block file);
  **`--native-dense-gguf` MUST name it too** (else the `--ple-gguf` shard is
  added to the dense list and every doubled tensor is refused); `--mtp` is
  the `mtp_qwen4_rt.py` conversion of the published `mtp-Q8_0` sidecar —
  **not** the shared 48-layer `/home/cjdell/Strata/mtp/rt`.
- **All data on `/models-nvme`** (fast WD_BLACK root): Strata side
  `scripts/fetch-strata-qwen4-35b-a3b.sh` + `repack-strata-qwen4-35b-a3b.sh`
  (trunk view + pack + **40×256** profile via `--n-layer 40` + MTP runtime).
- Upstream reference (3× V100): 100–104 tok/s decode, 4.5K tok/s prefill,
  1M-context needle correct at 2,883 tok/s, MTP +15 % chat/+27 % agent.
  Community R9700/ROCm llama.cpp: 61 tok/s @8K → 37 @262K.

Full deep dive (ecosystem: llama.cpp #33626, Unsloth/ggml quant tables, the
Strata PR stack, the qwen4-vk optimization ladder, R9700 community numbers) +
our measurements: **`docs/qwen4-35b.md`**.

- **Pick the lane by prefill, not by the decode headline.** `qwen4-vk` prefills
  ~1.1–1.3K tok/s, the Strata `q4_lite` lane ~5.0–5.4K; the vk lane only wins
  when the answer is longer than ~21 % of the prompt, so long-context/agent
  traffic belongs to `qwen4-35b-a3b-ud-q4_k_xl`. Cause: in that engine
  `forward_batch(B)` costs ~B single forwards (30 of 40 layers run `gdn_step`'s
  serial scalar recurrence, the MoE path is matvec-shaped at ~8 tokens/expert),
  which also makes its DFlash2 drafting (engaged only for prompts ≤ 2048 tokens,
  acceptance ~30 % here) a net loss: decode 67 tok/s with drafting, 117 without.
- **Both lanes have a thinking cap now (2026-12-12)** — the Qwen4 "loop" is a
  decision oscillation, not verbatim repetition, so upstream's
  `reasoning_loop_recovery` never fires on it. Strata lane:
  `thinkingBudget = 8000` → `reasoning_budget_tokens` in the serve config
  (without it serve's `answer_room` allots 24000 thinking tokens and the journal
  logs turns that reach max tokens with no answer). vk lane: this engine has no
  thinking concept, so the serve layer is patched to cut the first pass at
  `QWEN4_VK_THINKING_BUDGET` (8000), inject `</think>`, and continue from the
  engine's live KV state in a second pass. Reverts: delete the
  `thinkingBudget` line; set `QWEN4_VK_THINKING_BUDGET=0`. Per-lane
  `reasoning_chars` / `reasoning_chars_max` / `turns_no_tool_call` are counted by
  the shim and scraped by Grafana. Full story: **`docs/qwen4-35b.md`**
  ("Thinking loops: the two caps").

## Mistral 5 Nano / NemoChonk-Nano-95B-A7B (`radiance-nano.service` — the Radiance lane, :8104)

Mistral 5 Nano (2026-12-17, 95B total / 6.7B active, 512 MXFP4 routed experts top-10, GDP
linear + DSA sparse attention with ONE 256-dim KV head, 1M context, Pixtral vision) runs on
zen3-nixos as a `kind = "radiance"` strata-swap lane. **Radiance**
(codeberg.org/StillDeadcode/radiance, `docker.io/stilldeadcode/radiance:2.13.0`) is an
AMD-native engine — AQL kernel dispatch, IQ*R trellis quant, native FP8 KV, DFlash2 drafting.
Measured here 2026-12-22 (`scripts/bench-radiance.sh` vs `scripts/bench-llama-lane.sh`, same
prompts): **141.4 tok/s decode / 7,088 tok/s prefill** vs the llama.cpp HIP lane's 17.6 /
1,050 — 8x. At 200K depth: 97.0 vs 16.0 tok/s.

- **Pack:** `nemochonk-nano-iq2r-xl-df2.rad` (34.34 GiB, the maintainer's TP1 build, KLD 0.0494
  / PPL +3.8 % vs native) — `scripts/fetch-radiance-nano.sh` pins repo rev + size + LFS sha256
  into `/models-nvme/Mistral-5-Nano-Radiance`. The better-quality packs are TP2 builds and do
  not fit one card.
- **Load-bearing config:** `placement: expert_tiered` + `host-pool-mib: 8192` (all_vram cannot
  give the KV its 1.88 GiB for a 262144 window — it OOMs by 708 MiB; tiering costs zero
  measured speed), `num-speculative-tokens: 3` (3 → 141.4, 7 → 129.5, 0 → 90.0 tok/s: DFlash2
  is +57 %), `LimitMEMLOCK=infinity` (rootless podman's 8 MiB hard limit leaves the expert pool
  swappable), `reasoning-effort-map` (the v15 template only knows low/high/max; `medium` is a
  400 without it).
- **Not power-bound:** raising the card cap 240 W → 300 W changed decode by 0.2 %.
- **Default since 2026-12-26:** `ai.defaultSwapEngine = "breadchonk-nano"` makes Breadchonk the idle-card default for `gpu-mode llm` and a cold `r9700-current` request. The looped Flash-Next lane remains the Strata primary/fallback; OpenCode's local catalog default is also `breadchonk-nano`.
- **Dashboard plumbed in:** `https://radiance.ai.chrisdell.info/` (the engine's own SPA: live
  VRAM, throughput, draft acceptance, queue depth; allow-listed, `deny all`) and the API prefix
  `http://192.168.49.50/radiance-nano/`. `/metrics` is Prometheus-shaped (vLLM names) for
  Grafana. The UI is down whenever `gpu-mode` moves the lease — the unit is stopped by design.
- **Swap by name** on `:8080`: `mistral-5-nano` (Radiance) ↔ `mistral-5-nano-ud-q4_k_xl`
  (llama.cpp fallback, still live in the table). Full runbook + measurement table:
  **`docs/mistral5-nano-radiance.md`**.

## DeepSeek-V4.1-Flash-1017 lane (`deepseek.service` — LIVE 2026-12-02)

`hosts/zen3-nixos/ai/deepseek.nix` + `./strata-dsv41-package.nix`: id
`deepseek-v4.1-flash-1017` on `:8098`, **248.5 GiB** of weights on the fast
WD_BLACK root at `/models-nvme` — a plain directory since the 2026-12-06
single-partition migration, no longer a mount. Full backstory:
**`docs/deepseek-v41.md`**.

- **The engine is a retired, never-open-sourced Strata component** (`strata-dsv41`
  0.1.59 = Project Maya's `maya-ds4`, upstream's own comment says so). It has no
  CMake target and no source in any tree: the ONLY way to get it is the two
  **v0.2.13** release assets, pinned by that release's own `SHA256SUMS.txt`, and
  mirrored to GEN8 `/sas-24tb/ds-downloads/strata-dsv41-v0.2.13/` because nothing
  obliges upstream to keep serving them. Don't "upgrade" this lane to 0.2.23 —
  0.2.14+ *refuses* DeepSeek configs in the launcher, and reinstalling 0.2.13
  doesn't help (upstream #6048).
- **The control tarball is not optional**: the engine binary has no HTTP side at
  all, so `strata-server-dsv41` is the 0.1.59 Python serve, and serve/engine are
  protocol-paired (same rule as `execFor` in `strata.nix`).
- **Two version-number collisions to not confuse**: this engine's `0.1.59` is a
  different component from Flash-Next's `0.1.59.1` engine, and the `dsv41`
  `--arch deepseek41` route exists in **both** the 0.1.59 serve we run and the
  0.2.x one we don't.
- **It is a `swapEngines` entry like inkling/qwen27b**, so `gpu-mode` stops it
  for `sd`/`game`/`off`; it is NOT `wantedBy` anything. **Measured on this box
  (2026-12-02): ~13–15 tok/s decode steady state** (12.8–14.5 from `/metrics`;
  a 44-token sample right after a load reads 6.5 — that is warm-up, not the
  rate), **764 tok/s prefill, correct at 27.5K depth, and a swap in either
  direction takes ~40 s**. DSpark is declined by `auto` here **by design** (its
  verify rounds would read 3.3× a token's bytes from NVMe; `--dspark on` forces
  it), and the engine picks `--experts 5` ("faster mode" for one RDNA4 card).
- **It has a dashboard, inherited from its serve layer**: the Strata UI at
  `http://192.168.49.50:8080/` (or `https://strata.ai.chrisdell.info/`) while the
  lane is live — chat plus a **Monitor** tab fed by `/metrics`, with
  `/metrics/prometheus` for Grafana. No nginx work: the shim forwards every GET to
  the live engine. `/api-monitor` (prompts+answers in RAM) is off by default.
- **Live since 2026-12-02**: `deepseek-v4.1-flash-1017` appears in `/v1/models`
  on `:8080`; naming it swaps the card. `strata` then reads `failed` (the serve's
  BrokenPipeError on shutdown) — cosmetic, see the doc.
- **Never start a second `scripts/fetch-deepseek-v41.sh` while the first is
  running** — same `.part` files, overlapping `wget -c` writes = right size,
  wrong bytes. Use `--extras-only` for the drafter/packer.

## grafton-router has TWO tailscale connections (and only one is monitored)

`tailscale status` on grafton-router shows the **grafton** tailnet (our headscale at `tailscale.home.chrisdell.info`, `100.64.0.0/24`, magicDNS `grafton.tailscale`). The **leighhack** tailnet (theirs, `tailscale.leighhack.org`, `10.3.0.0/16`, `int.leighhack.org`) is a *different* connection: it runs inside the `grafton-hackspace-client` microVM and is reached via a hand-written `ip route 10.3.0.0/16 via 192.168.49.15`. **A perfectly healthy `tailscale status` says nothing about leighhack.** When leighhack is down, what actually breaks is DNS: `adguard.nix` forwards `[/int.leighhack.org/]10.3.1.1:53`, so the symptom is "a page won't load", not "a VPN is down".

Full write-up: **`docs/leighhack-tailscale.md`**. Diagnose with `sudo ~/nixos-config/scripts/check-hackspace-tailscale.sh`.

**Since 2026-12-01 `tailscale0` is in the router's `trustedIfaces`** (`hosts/grafton-router/networking/firewall.nix`): the tailnet is LAN-equal *at the router itself*, not just for transit to other hosts — which it always was for transit, via the approved `192.168.49.0/24` subnet route. Consequences accepted deliberately: **tailnet membership is the credential** for the router's own ports, headscale runs `policy.path = /dev/null` (allow-all) and has a **second user (`jack`)**, and Mosquitto on `:1883` is anonymous with `readwrite #`, so a tailnet member can drive house control including `switch.jk_bms_*`. Postgres stays shut (no `100.64.0.0/10` row in `pg_hba`). Tightening anything else is app-layer (auth or a loopback bind); **revocation happens in headscale, never in nftables**. Per-port dashboards that must not ride that trust go behind an allow-listed 443 nginx vhost instead (see `services/meter-relay.nix`, `services/hass-rs.nix`).

## Known gotchas on this host

- **`/nix/store` is bind-mounted read-only** for everything except `nix-daemon` — delete paths with `nix store delete <path>`, not `rm -rf`.
- **GPU pinning**: the mesa device-select layer reorders Vulkan devices so the boot-VGA (console) GPU comes first when `MESA_VK_DEVICE_SELECT` is unset. The R9700 drives no screens — the console lives on the iGPU — so `-dev Vulkan0` used to silently mean the Vega. Fix: the r9700 router wrapper sets `XDG_DATA_DIRS=/run/opengl-driver/share` and `MESA_VK_DEVICE_SELECT=1002:7551!` (trailing `!` exposes only that device).
- **CPU swap 2026-10-08 (5700G → 5950X): the PCIe bus re-enumerated, so BDFs and render minors are NOT stable.** Match GPUs by PCI id/UUID, never a BDF or a renderD minor.
- **The r9700 HIP fork is gone** (all llama.cpp forks removed 2026-09-26). The router runs upstream `llama-cpp` (Vulkan) only.
- **`sudo nginx -T`/`-t` is misleading *and* has a side effect** — it reads the package's stock `conf/nginx.conf` unless you pass the generated one, and a root-run nginx chowns every `*_temp_path` dir under `/var/cache/nginx` to `nobody` (65534), mode 0700, which locks the worker out. Recover with `sudo find /var/cache/nginx -mindepth 1 -maxdepth 1 -exec chown nginx:nginx {} +`.
- **The NixOS nginx unit runs `daemon off`** under systemd (foreground). Standalone nginx tests need patched `pid`/`error_log`/`access_log` paths, ports, and `setsid`/`nohup` to background.
- **The `llama-log-viewer` systemd service runs as root** because `/home/cjdell` is `700`.
- **`python3` is not on PATH**; use `nix shell nixpkgs#python3 --command …`.
- **Rust**: `cargo 1.95` is on PATH but `rustc` is broken; use `rustup run stable cargo build --release` with the gcc wrapper from the system if you must build the app outside Nix. Prefer `nixos-rebuild`.
- **The nginx `/logs` route strips its prefix** with an explicit rewrite (`rewrite ^/logs/?(.*)$ /$1 break;` + `proxy_pass http://127.0.0.1:8083;`).
- **Partition layout / NVMe naming** (rebuilt 2026-12-06, see `docs/storage-migration-2026-12-06.md`): the **WD_BLACK SN770** (fast) is p1 BIOS-boot + p2 ESP (548M) + one 931G root partition `cd3678c0…` holding the OS **and all models** (`/models`, `/models-nvme`, `/models/cjdell-Models`). The **Crucial P3** (slow) is one 931G `/home` partition `9d691584…`. There are two NVMe drives and their kernel names (`nvme0n1`/`nvme1n1`) **swap between boots** — always resolve by fs UUID, never by device path.
- **`resize-once.nix` is a disabled one-shot initrd resize** (completed 2026-08-14). Import commented out in `default.nix`; full write-up in `docs/resize-once.md`. ⚠️ The 2026-12-06 second run was aborted after deleting `/home`'s GPT entry; the filesystem was intact and restored as `nvme0n1p4`. Read `docs/resize-once-postmortem-2026-12-06.md` before re-arming.
- **The ESP fills up** as generations accumulate (each initrd ~65MB); prune the system profile to keep the 548M ESP bootable.

Full details: **`docs/zen3-gotchas.md`**.

## patchelf 0.19.2 breaks NVIDIA and CUDA binaries (current pin)

The pinned nixpkgs ships **patchelf 0.19.2**, which mangles NVIDIA's prebuilt binaries (NixOS/patchelf#674, NixOS/nixpkgs#576412). Two workarounds are carried locally — delete both once nixpkgs ships the patchelf fix.

- **`nvidia-smi` (and `nvidia-cuda-mps-*`, `nvidia-debugdump`, `nvidia-powerd`) segfaults.** Fix: re-patch from the pristine copies the builder keeps in `$bin/origBin/`, **rpath first, interpreter second** — carried in `hosts/asus-i7-6700-nixos/hardware-configuration.nix` and `hosts/kabylakeitx-nixos/hardware-configuration.nix`.
- **The merged CUDA set cannot be built at all** — `cudaPackages.cudatoolkit` trips the same bug inside `autoAddDriverRunpath`. `common/sunshine-nvidia.nix` therefore no longer puts `cudatoolkit` in `environment.systemPackages`.

Full details: **`docs/patchelf.md`**.

## nixpkgs `cudaPackages` compiles every CUDA arch (`all-major`) — pin `sm_75` on old cards

Building `github:ikawrakow/ik_llama.cpp#packages.x86_64-linux.cuda` (or any flake
llama.cpp with CUDA) resolves `-DCMAKE_CUDA_ARCHITECTURES=75;80;86;89;90;100;120` —
all 636 `mmq-instance-*`/`fattn-mma-*` TUs run `cicc` **7×** (3–4 GB spikes on the
`fattn-mma` ones). Consequences proven live 2026-12-15 on kabylakeitx-nixos: the
build OOM-killed on **zen3** (`exit 9` at `[182/636]` — Nix then retried remotely and
fell back to local, which is what the doubled `building … on ssh-ng://…` log lines
mean, not a misconfiguration), and the local fallback **hard-froze the box** because
that host had silently booted with **zero swap** (`hardware-configuration.nix`
`swapDevices` held only a commented-out, dead partition UUID — `swapon --show` is
the only reliable check; fixed in `e0ccee6` with `/swapfile`).

- **The flake scope cannot be overridden from the CLI** — `legacyPackages.x86_64-linux`
  does not expose `cudaPackages` (`? cudaPackages` → `false`), so `overrideScope`
  can't re-inject it. Fix: clone the pin, hardcode `[ "75" ]` in
  `.devops/nix/package.nix`, `git add` (staged or invisible), `git+file://`, and
  `--option builders ''` — ~7× faster, ~20 min on 4 cores.
- **Community context:** the "Qwen4-35B-A3B on an 8 GB 2060 SUPER, 50–70 tok/s,
  128K" posts are *real* (`--moe-cache-mib` hot experts + `-ctk q8_0 -ctv turbo4`;
  PolyStrata #616 measured 75.2 tok/s on exactly that card).

Full write-up + the working recipe: **`docs/ik-llama-cuda-build.md`**.

## Qwen4-35B-A3B on the kabylakeitx-nixos RTX 2060 — selectable in opencode as `rtx2060/qwen4-35b-a3b`

- The lane is lease-managed like zen3's engines: `llama-qwen4.service` has no
  `wantedBy`, `gpu-mode llm` claims the 6 GiB card (stopping `fah-client`) and
  `gpu-mode fah` hands it back. Neither loads at boot.
- **The run line has two load-bearing knobs** (measured 2026-12-21,
  `docs/ik-llama-cuda-build.md`): `-cuda offload-batch-size=16` — ik_llama only
  computes CPU-resident experts on the GPU when `ubatch * 8 >= N * 256`, and the
  default N=32 (1024 tokens) is never reached by our `-ub 512`, so prefill ran on
  the CPU at ~62 t/s; N=16 makes it ~450 t/s. And `--moe-cache-mib 1536
  --moe-cache-policy classlru` — the cache is what decode rides; 1792 MiB loads
  but OOMs at 5750 MiB on the first ubatch at 131K depth, and `-ub 1024` does not
  fit at depth either. Verify with `scripts/qwen4-cache-sweep.sh`.
- opencode offers it **even while the card is idle**: `users/cjdell/opencode/plugins/auto-context.ts`
  declares the model in the `SERVERS` entry's `staticModels` (a dead probe
  otherwise registers no provider at all), and the same entry's `wake` command
  (`ssh cjdell@192.168.49.55 'sudo gpu-mode llm'`) is awaited on that provider's
  **first model request**, deduplicated per provider, with a 60 s cooldown after a
  failure. Title calls never wake a lane; the first attempt usually times out on
  the load and OpenCode retries into the loaded model. The card stays claimed until
  `gpu-mode fah`.
- Mechanics, the ssh prerequisite, and the `Bun.spawn` trap: **`docs/ik-llama-cuda-build.md`**,
  "Selecting it from opencode".

## Web fetching (context safety)

`fetch` returns the **entire page** into the conversation with no size cap — a single large fetch can overflow the model's context window. Follow this order:

1. `fetch` is fine only for small, known endpoints (API/JSON, short pages).
2. For unknown or potentially large pages, download with the terminal and inspect surgically: `curl -sL <url> -o /tmp/page.html` → then `grep` or `read_file` for just the parts you need.
3. If content must appear inline, bound it: `curl -sL <url> | head -c 20000`.
4. Never return multi-megabyte content into the conversation.

## gpu-probe: the selective GPU stress ladder (`scripts/gpu-probe/`, `nix build .#gpu-probe`)

The tool for "the card dies under X but is flawless in Y" — on this fleet that has meant the Z240 heaters. Benchmarks that validate nothing are what make these faults look impossible (FurMark = a GL loop: never checks its output, never touches the CUDA compute engine), so the ladder varies **one axis per step** and lets the death name the axis.

- **No CUDA toolkit, no compiler**: the compute kernels are hand-written PTX that the *driver* JIT'es through `ctypes`, and the OpenCL programs are compiled at runtime by the vendor ICD — so it runs on any host, and the CUDA-only axes self-skip (`TOOLING-SKIP`) on the AMD boxes.
- **A kill is not recoverable without a reboot — and the ladder will not reboot your box.** It records the verdict, advances the step counter and **HALTS**; you reboot and re-run, and it resumes at the next step.
- It **re-asserts the operating point every boot and verifies it held** (`--power-limit`, `--link gen3|gen1`).
- Telemetry: `runs/NN-step.csv` every 2 s plus `NN-step.csv.transitions`. ⚠️ **Do NOT read `link-transitions` as a fault indicator** — a link that parks at 2.5 GT/s while the GPU is idle and climbs to 8.0 GT/s when work arrives is *correct* behaviour. The signal is **`under-load-drops`** = a downgrade **while utilization > 80 %**.
- Verdicts: `PASS` / `DIED` / `DIED-CARD-GONE` / `TIMEOUT-STALL` / `TIMEOUT-SLOW` / `SKIP-TOOL` / `TOOLING-SKIP` / `DRIVER-ERR`. `rc=124` alone is a budget, never evidence.

Full details (step tables, `gpu-probe-traditional`, `gpu-probe-envtest`, `gpu-probe-fahcore-repro`): **`scripts/gpu-probe/README.md`**.

## Workflow conventions

- **Everything stays in sync, always.** Any checkout touched by a session
  (`~/nixos-config` on zen3, the router, any host) must end at `origin/main`
  with a clean tree: publish your work, then in each touched checkout verify
  your commits are content-identical to origin (`git diff <chain> origin/main
  -- <your files>` empty) and `git reset --hard origin/main`. Verify the
  synced tree also *builds* the host's toplevel (`nix build --no-link
  .#nixosConfigurations.<host>.config.system.build.toplevel`); if its store
  path equals the running one, the host is synced down to the live system and
  nothing needs switching. Do not destroy pre-existing submodule dirt
  (`crates/home-assistant-rust`) in the process.
- **Complete sessions publish and deploy by default.** When a task reaches a
  conclusion and needs no further instruction, commit the changes, push
  `origin/main`, deploy to the intended host, and run `sudo nixos-confirm` on
  autoRollback hosts. Verify the host and generation before deploying; do not
  leave the work merely local.
- **Back external claims with a web search before asserting them.** Local docs and memory are snapshots; upstreams move daily. Before saying an engine "does/doesn't support X", a model "can't fit Y", or a card "can't do Z", search the upstream README/issues and recent community measurements — then label every number **measured** vs **estimated** and the source. (2026-12-20: "Strata on a 2060 is laughable" was wrong in kind — Strata's published floor is 12 GB VRAM + 32 GB RAM with a documented VRAM-hot / RAM-experts / SSD-ngram hybrid tier; the honest claim was *this* box's 5.75 GiB VRAM sits below that floor, not that the engine refuses small cards.) "Will it run" estimator sites are estimates, not measurements — prefer upstream docs and first-person benchmark posts.
- **Prefer helper scripts over inline one-liners** for repeated/complex operations (HA API calls, multi-step deploys, TFTP testing, …). Keep them in `scripts/` (committed) or `/tmp/` (scratch), make them idempotent, and give every network call a `timeout`.
- **Set timeouts on everything that talks to the network** (`timeout N cmd`); bare `ssh`/`curl`/`ping` to a flaky or dead host will stall the session. Never `pgrep -f`/`pkill -f` with a pattern that matches your own shell's command line.
- **Poll for long-running work with a bounded loop, never one long `sleep`.** Run the job in the background with output to a log, then loop a short sleep with a status line each iteration.
- **Budget expensive builds *before* launching — never "launch and pray".** For costly compiles (CUDA/Rust/link-heavy), read the real cost out of the derivation first (`nix derivation show <drv> | grep -ao 'CMAKE_CUDA_ARCHITECTURES=[^"]*'` — one `75;80;86;89;90;100;120` line means every TU runs `cicc` **7×**; see `docs/ik-llama-cuda-build.md`), then compare the plan against the *actual* host: physical cores (pass `--option cores <physical>` — a 4c/8t box at ninja `-j8` oversubscribes nvcc), `free -g`, and `swapon --show` (a zero-swap host **freezes** instead of OOM-failing cleanly). While it runs, sample the job's own artifacts (`sudo find /proc/<ninja-pid>/root/build -name '*.o' | wc -l` — the sandbox `/build` exists only in its mount namespace, so `/proc/PID/root` is the view) from a bounded watcher that logs progress + ETA + stall/failure markers, and correct the plan the moment a signature failure appears — remote `exit 9` is an OOM kill and Nix will silently retry remotely *then fall back to local* (the doubled `building … on ssh-ng://…` lines are that loop, not a misconfiguration).
- **Killing a `bash -c 'cmd | tee'` wrapper SIGTERMs `cmd`, but reparented sandbox children survive.** Re-check `ps -eo pid,args | grep -E '[n]inja|[c]icc|[n]ix build'` after every manual kill and reap the survivors.
- **Watchers must be kill-proof by construction: log marker, not `systemctl`.** Remote-state polling (`ssh host 'systemctl is-active X'`) is the unreliable half — under heavy NFS/disk load `systemctl` wedges on its dbus round-trip and the ssh probe times out, while plain file reads on the same host keep working. Key completion on the job's own log, written by the wrapper script itself, and `grep` for it via ssh.
- **Reaping a wedged background shell when the UI kill fails**: find the group and signal it — `ps -eo pid,pgid,etime,args | grep "[u]nique-watch-word"`, then `kill -KILL -<PGID>`.
- **Killing the parent does NOT kill a reparented child — and a bare `nohup … &` gets no harness completion notice, so nothing reaps it.** Killing a `cargo build`/`cargo test` chain by parent PID orphaned the spawned test binary (`target/debug/deps/meter_relay-*`) to `init` (ppid 1), where it spun at **120 % CPU for minutes** while its `timeout`/`nix shell`/`cargo` parents were already dead — invisible in a `| tail`-buffered log that showed nothing. After ANY manual kill of a build/test, run `ps -eo pid,ppid,pgid,etime,pcpu,args | grep -E "[c]argo|[r]ustc|[m]eter_relay|[n]ix shell" | grep -v cargotom` and `kill -KILL` every surviving child by PID *and* its still-live `-<PGID>`; confirm the scan is empty. Prefer the harness background mechanism (which reports completion) over `nohup … &` for long jobs precisely because the harness then owns the lifecycle; a `nohup` job is your responsibility to watch *and* to reap — a launched-but-unwatched background process that hangs for hours burning CPU is the failure mode this line exists to prevent. Watch the process tree, not just the log marker: `pcpu` and `etime` reveal a hung child a log line never will.
- **Never pipe a whole capture file through a byte-level tool.** Read a bounded window instead — `dd bs=1M count=2 iflag=skip_bytes skip=<offset> if=FILE | od -tx1` — and ask first whether the check is even needed.
- Do not run heavy builds unless the task requires it; the user applies Nix config themselves when they prefer.
- If you DO apply a config (with permission), always finish with `sudo nixos-confirm` on autoRollback hosts.
- The repo often has uncommitted/staged changes plus untracked scratch files. Leave them alone unless the task is about them.

Full details: **`docs/workflow-conventions.md`**.
