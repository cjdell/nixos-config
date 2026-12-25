# Mistral 5 Nano on the R9700 — the Radiance lane

**Host:** zen3-nixos (192.168.49.50). **Module:** `hosts/zen3-nixos/ai/radiance-nano.nix`
(unit `radiance-nano`, loopback `:8104`). **Data:** `/models-nvme/Mistral-5-Nano-Radiance/`
(pinned by `scripts/fetch-radiance-nano.sh`). **Fallback lane:** `hosts/zen3-nixos/ai/mistral5-nano.nix`
(llama.cpp HIP, `:8103`) — still in the swap table, still selectable.

Model: **NemoChonk-Nano-95B-A7B-Preview** (Mistral 5 Nano, released 2026-12-17, Mistral
Ecosystem Open-Weight licence, jointly pretrained with NVIDIA). 95.2 B total / 6.7 B
active, 512 routed experts (top-10 + 1 shared) released natively in MXFP4, 40 blocks of
GDP linear attention mixed with DSA sparse attention (one 256-dim KV head, top-2048
positions), 1M native context, text + Pixtral vision, MTP head.

## Why Radiance, and by how much

Radiance (codeberg.org/StillDeadcode/radiance, docs at radiance.stilldeadco.de) is an
AMD-native engine: raw AQL kernel dispatch instead of HIP graphs, its own quant format
(IQ*R trellis, FWHT128 rotation), native FP8 KV for the `mistrallarge5` architecture, and
DFlash2 block drafting. `mistrallarge5` support landed in **v2.11.0** (2026-12-19);
**v2.12.0** (2026-12-21) added DFlash2 drafting and `expert-split: width`. Radiance is
delivered as a container image (`docker.io/stilldeadcode/radiance:2.13.0`),
which the unit pulls into root's podman store on first start. **v2.13.0** (2026-12-23)
added scheduler/prefix-cache fixes and the Mistral DFlash2 support used by this lane.

Measured **on this card** on 2026-12-22 with `scripts/bench-radiance.sh` (greedy,
temperature 0, one stream, cold prefix cache; the engine's own `timings` block, which is
the same quantity upstream's BetterBench tables report). Head-to-head against the
llama.cpp lane on identical prompts (`scripts/bench-llama-lane.sh`):

| what | Radiance TP1 (IQ2R-XL + DFlash2) | llama.cpp HIP (UD-Q4_K_XL) | ratio |
|---|---:|---:|---:|
| decode, short prompt | **141.4 tok/s** | 17.6 tok/s | 8.0x |
| prefill, 19,626 tokens | **7,088 tok/s** | 1,050 tok/s | 6.7x |
| prefill, 200,000 tokens | **6,363 tok/s** | 733.7 tok/s | 8.7x |
| decode at 200K depth | **97.0 tok/s** | 16.0 tok/s | 6.1x |
| 2 concurrent streams | 259.9 tok/s aggregate | — | — |

Radiance's load takes 9.3 s (34.3 GiB read from NVMe at 4.9 GB/s) and it settles at
31.24 GiB held on the card. A swap in either direction is a stop + a ~10 s load.

## The config, and the four load-bearing knobs

`radiance-nano.nix` writes the YAML the container reads (`/etc/radiance/radiance.yaml`);
the performance values below were tested here; the host-parking values are sized from the live
memory ledger.

1. **`placement: expert_tiered` + `host-pool-mib: 8192`, not `all_vram`.** At `all_vram`
   the weights take 28.68 GiB and the KV pool is capped at 1.21 GiB = 148,560 tokens, so a
   262,144-token window refuses to load: *"all_vram needs 28.68 GiB of weights against a
   weights pool of 27.99 GiB: 708.88 MiB short"*. Tiering moves 3.17 GiB of experts into
   pinned host RAM and gives the cache 3.78 GiB (524,400 tokens, 2 sessions at 262144).
   On this card the spill costs nothing: **141.4 tok/s tiered vs 141.4 tok/s all-VRAM**.
   Nano's KV is cheap because it has ONE 256-dim head: 7.19 KiB/token at `kv-cache-dtype: fp8`.
2. **`num-speculative-tokens: 3`.** Measured here: 3 → 141.4 tok/s, 7 → 129.5, 0 → 90.0.
   DFlash2 drafting is worth **+57 %** over no drafting; deeper drafts verify worse on
   gfx1201, exactly as upstream reports. `draft-window: fixed` is kept because it is
   deterministic at temp 0 and costs 0.5 %.
3. **`RADIANCE_CPU_TAIL` is OFF.** It computes host-pool experts on the CPU (AVX-512 VNNI,
   AVX-VNNI or plain AVX2). On a 5950X (AVX2 only, no VNNI) with 3.17 GiB of tiered
   experts it changed nothing measurable (141.5 vs 141.4), and the watchdog path exists
   precisely for machines where it is a loss.
4. **The 240 W power cap is not the limit.** Raising it to the card's 300 W default moved
   decode from 141.4 to 141.6 tok/s. Decode is bound by the expert plane sitting in VRAM,
   not by clocks — do not "fix performance" by touching `power1_cap`.

## Host parking (2026-12-25)

The lane keeps **2 live sequences** and parks additional finished conversations in host RAM:
`prefix-cache-mib: 32768` (32 GiB), `prefix-cache-ttl: 0` (retain until memory is wanted), and
`checkpoint-slots: 48`. The 3.78 GiB VRAM KV pool still backs two full 262,144-token sessions;
the host tier is what lets additional finished conversations resume without recomputing their
attention blocks. Linear-state snapshots live in the checkpoint store, not in `prefix-cache-mib`.
On this pack a slot is 31,653,888 bytes (~30.2 MiB), so 48 slots are ~1.45 GiB. The 32 GiB tier
is about 4.7M tokens, or roughly 18 maximum-length Nano conversations at 7.19 KiB/token.
`kv-resident` is deliberately not set: upstream's capability gate names qwen4exp/glm5next, not
mistrallarge5, and the live engine reported `kv_streaming:false`.

## Default lane (2026-12-25)

`ai.defaultSwapEngine = "mistral-5-nano"` makes Radiance the idle-card default. `gpu-mode llm`
starts `radiance-nano` (and stops the other LLM units), while a cold `r9700-current` request wakes
the same model. The swap table also advertises `mistral-5-nano` as its default. OpenCode's local
catalog default is `mistral-5-nano`; the looped Flash-Next lane remains the Strata primary/fallback
and is still selectable by name.

The pack is the maintainer's **single-card TP1 build**: IQ2R-XL calibrated routed experts
(23 of the 28 routed layers at u2), IQ8R dense trunk, bundled DFlash2 drafter, full BF16
Pixtral vision tower. Upstream KLD against the untouched native checkpoint: **0.0494**
(PPL 8.6287 vs 8.3130 native, +3.8 %; top-1 agreement 90.0 %). That is the honest quality
cost of fitting the model on one card: the better packs (`iq3r-s` 0.0148 KLD, 45.18 GiB;
`iq3r-l` 0.0111, 49.31 GiB) are **TP2 builds** — their `Verified VRAM` figures are per
card on two cards, so on one R9700 they can only run tiered, and `/models-nvme` has no
headroom for a second 40 GiB pack. If a quality-critical Nano run is ever wanted, the
path is a second card, not a fiddlier config.

## Running it

```sh
scripts/fetch-radiance-nano.sh --check          # pack present + sha correct?
sudo systemctl start radiance-nano              # or name it on :8080 and let strata-swap do it
curl -s http://127.0.0.1:8080/v1/models        # "mistral-5-nano" is in the roster
bash scripts/bench-radiance.sh --port 8104     # decode + prefill probe
```

Select it by name on the swap shim (no manual systemctl):

```sh
curl -s http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model": "mistral-5-nano", "messages": [{"role":"user","content":"hi"}]}'
```

The shim's drain/ready dialect for this lane is `kind = "radiance"`: Radiance logs
`model ...: ready` **before** it opens its HTTP side, so an answering `/health` means the
weights are resident (no "serve up but loading" window, like the `vk` lane), and
`GET /stats` reports `in_flight` for the drain rule. `gpu-mode sd|game|off` stops the unit
through `ai.strataEngineUnits`, exactly like every other lease holder.

## The dashboard (web UI)

Radiance ships a self-contained dashboard SPA (699 KB, inline JS, no assets to fetch) at
its root, plus `GET /stats`, `/metrics` (Prometheus, vLLM-compatible metric names),
`/graph`, `/sessions`, `/history`, `/diagnostics`. Live VRAM, throughput, draft
acceptance, queue depth and KV utilisation are on it.

- **`https://radiance.ai.chrisdell.info/`** — the dashboard and the API at the root,
  allow-listed (LAN/VLAN10/WG/tailnet/hackspace-IPv6, then `deny all`). Radiance's admin
  routes are loopback-only; nginx connects from `127.0.0.1`, so they work without an API
  key. **Do not remove the allow-list.**
- **`http://192.168.49.50/radiance-nano/v1/chat/completions`** — the API prefix on the IP
  vhost for LAN scripts. The SPA's relative fetches resolve against its base URL, so the
  UI also works under that prefix.
- `/metrics` is Prometheus-shaped (`vllm:num_requests_running`, `vllm:num_requests_waiting`,
  …) and is scrapeable by the Grafana on N100-NAS; upstream also ships a ready-made
  Grafana dashboard in the repo's `deploy/grafana/`.

The dashboard is only reachable while the unit is running. When the card is on the `sd`
or `game` lease the unit is stopped, so the UI is down by design.

## Gotchas

- **Rootful vs rootless podman.** The systemd unit runs as root, so the image lives in
  root's container store. An ad-hoc `podman run` as `cjdell` uses the user store and needs
  the fully-qualified `docker.io/stilldeadcode/radiance:2.13.0` name (this fleet defines no
  unqualified-search registries).
- **`LimitMEMLOCK=infinity` is required.** Without it Radiance warns *"the pinned range …
  could not be locked against swap (RLIMIT_MEMLOCK is 8.00 MiB)"* and the host expert pool
  stays swappable. The unit sets it; a bare `podman run --ulimit memlock=-1` from a
  rootless shell cannot raise the hard limit.
- **Radiance refuses to load if the card is busy.** Starting it while `mistral5-nano` (or
  Strata) still holds VRAM exits with `startup stopped: out of memory` — that is the engine
  protecting itself, not a broken config. The shim's `vramMinMiB = 30000` gate exists for
  this.
- **`reasoning_effort`.** The Mistral v15 template accepts only `low`/`high`/`max`;
  `medium` (opencode, litellm) is a 400 unless mapped. The module ships
  `reasoning-effort-map: { medium: high, auto: high, xhigh: max, minimal: low, none: low }`
  and the startup log confirms it (`mapped: auto -> high, medium -> high, …`).
- **Thinking runaway** is the model's own preview-era failure mode (it can spend the whole
  `max_tokens` budget reasoning and answer with an empty string, `finish_reason: "length"`)
  — the same shape the Qwen4 thinking cap and the Recallium shim defend against. Radiance
  exposes `[THINK]`/`[/THINK]` as `reasoning_content`, so a client can at least see it.
- **Disk.** `/models-nvme` is the only place this fits: 34.34 GiB pack on the WD_BLACK root
  (47 GiB free after it). Do not add another pack without checking `df`.
- **Stopping.** `systemctl stop radiance-nano` sends SIGTERM to `podman run`, which
  forwards it to the engine; Radiance drains in-flight requests before exiting (up to
  ~10 s). `TimeoutStopSec = 120s` covers it.

## Rollback

`sudo systemctl stop radiance-nano` and name `mistral-5-nano-ud-q4_k_xl` on `:8080` — the
llama.cpp lane is untouched and still works. To remove the Radiance lane entirely, drop
`./radiance-nano.nix` from `hosts/zen3-nixos/ai/default.nix`'s import list; nothing else
depends on it.

## Upstream references

- Engine: https://codeberg.org/StillDeadcode/radiance · docs https://radiance.stilldeadco.de
  (`docs/ARCHITECTURES.md` § Mistral NemoChonk-Nano, `docs/CPU-TAIL.md`)
- Packs: https://huggingface.co/danielcherubini/NemoChonk-Nano-95B-A7B-Preview-Radiance
  (rev `39c12055e0246efc04e750addbe64639ae3bcecf`, 2026-12-22, `SHA256SUMS` pins every file)
- Model: https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview
- Drafter: https://huggingface.co/TensorFold/NemoChonk-Nano-95B-A7B-DFlash2
