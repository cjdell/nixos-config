# ik_llama.cpp CUDA build via Nix — the `all-major` trap (kabylakeitx-nixos, 2026-12-15)

**Goal:** reproduce the community "Qwen4-35B-A3B on a 2060-class card" claims on this
box's **6 GiB RTX 2060 (Turing, sm_75), i7-7700, 32 GiB DDR4-2400** — `llama.cpp`/
`ik_llama.cpp` with `-ctk q8_0 -ctv turbo4`, `--moe-cache-mib` hot-expert VRAM cache,
`-ncmoe`, 128K context. The claims are real and independently corroborated
(PolyStrata PR #616: **75.2 tok/s decode, 679 tok/s pp at 32K, 131K ctx on an
RTX 2060 SUPER + 32 GiB**; r/LowEndLocalAI: ~50 tok/s on a **4 GB** GPU). The
"1,288 hot experts" number is `--moe-cache-mib` (ik_llama.cpp PR 2644) doing exactly
what it says; the "1.04 GB KV at 128K" checks out arithmetically (only 10 QSA layers
have a growing cache: 2 KV heads × 256 dim × q8-K + turbo4-V ≈ 960 MiB).

**What it cost to get the binary: three stacked traps.**

## Trap 1 — nixpkgs `cudaPackages` defaults to `all-major`

`github:ikawrakow/ik_llama.cpp#packages.x86_64-linux.cuda` resolves through the
flake's `.devops/nix/scope.nix` → `.devops/nix/package.nix`, which does:

```nix
with cudaPackages.flags;
  "-DCMAKE_CUDA_ARCHITECTURES=${builtins.concatStringsSep ";" (map dropDot cudaCapabilities)}"
```

`cudaCapabilities` defaults to nixpkgs' `all-major` = **`75;80;86;89;90;100;120`**.
So every one of the 636 `mmq-instance-*` / `fattn-mma-f16-instance-*` TUs runs `cicc`
**seven times** (PTX + cubin per arch; visible in the `fatbinary` command line as
`sm=75 … sm=120`). That is ~7× the compile time and ~7× the peak RAM per TU
(3–4 GB `cicc` spikes on the `fattn-mma` instances) — for cubins an `sm_75` card can
never load. This is why the build "took this long".

## Trap 2 — the remote builder OOMs, and Nix retries in a loop

The build dispatched to **zen3** (fleet build server, `speedFactor 4`) and reached
`[182/636]` / `[198/636]` before the OOM killer hit `cicc` with SIGKILL:

```
nvcc error : '"$CICC_PATH/cicc"' died due to signal 9 (Kill signal)
error: build of '...llama-cpp-cuda-0.0.0.drv' on 'ssh-ng://root@192.168.49.50' failed:
       Cannot build '...'. Reason: builder failed with exit code 9.
```

Nix then *retried remotely and fell back to local* — the `building ... on ssh-ng://…`
×2 + plain `building ...` ×2 log lines are that retry/fallback sequence, not a
misconfiguration. `--option cores 6` did not help: the `fattn-mma-f16` TUs alone
blow the budget. This is the same lesson as `docs/workflow-conventions.md` —
a huge `-j N` CUDA compile is a poor fit for a shared builder's RAM.

## Trap 3 — kabylakeitx-nixos had **zero swap**, so local fallback froze the kernel

The local fallback on this box did not OOM-fail — it **hard-froze the machine**
(force-reboot required). The chain:

- `hardware-configuration.nix` declared `swapDevices = [ # { device =
  "/dev/disk/by-uuid/6f808fe4-…"; } ];` — the partition UUID died with the
  single-partition disk re-layout and the commented entry left `swapDevices = [ ]`
  in effect. The host had been silently booting with **no swap**.
- With no swap there is no overcommit cushion and (apparently) no journal-visible
  OOM kill — `journalctl -b -1 -k` has *no* `oom-kill`/`hung_task` lines; the kernel
  wedged before logging. The only reliable check: `swapon --show` → empty.

**Fixes applied:**
- Runtime: `fallocate -l 8G /swapfile && mkswap && swapon` (this boot).
- Declarative: commit `e0ccee6` — `swapDevices = [ { device = "/swapfile"; } ];`
  in `hosts/kabylakeitx-nixos/hardware-configuration.nix` with the backstory.

## Trap 4 — CUDA 13.4 + gcc 16 can't *link* the 636-TU `libggml.so` (relocation overflow)

After Traps 1–3 the compile itself reaches `[560/636] Linking CXX shared library
ggml/src/libggml.so` and dies:

```
/nix/store/…-glibc-…/lib/crti.o: in function `_init':
(.init+0xb): relocation truncated to fit: R_X86_64_REX_GOTPCRELX against undefined symbol `__gmon_start__'
ggml.c:(.text+0x1aaa): relocation truncated to fit: R_X86_64_PC32 against `.bss'
ggml/src/libggml.so: PC-relative offset overflow in PLT entry for `__printf_chk@@GLIBC_2.3.4'
collect2: error: ld returned 1 exit status
```

Why: on the fleet pin the CUDA packages resolve to **cuda13.4** (`cuda_nvcc-13.4.92`,
`libcudart_static` with a large `.bss`) under **gcc 16.2**; the 636
`mmq-*/fattn-*` template TUs plus CUDA 13's static runtime push the GOT/PLT and
`.bss` beyond the PC32 ±2 GiB reach when binutils separates code segments.
Proof it is the toolchain and not the source: the *working* binary
(`nix-store -q --deriver` → `nix log`) was built by **ik_llama.cpp's own flake
pin — CUDA 12.8** (`cuda12.8-cuda_nvcc-12.8.93`), which links fine.

Fix (in `hosts/kabylakeitx-nixos/sm75-arch.patch`): pass
`-DCMAKE_EXE_LINKER_FLAGS=-Wl,-z,noseparate-code` and
`-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,noseparate-code` — compacting the segment
layout brings the offsets back into range. (Do **not** "fix" this with
`-mcmodel=medium`: it is illegal in a shared object.)

⚠️ **A committed patch is not an applied patch** (2026-12-16, learned twice):
the first `llm.nix` committed `sm75-arch.patch` to the repo but never passed
it to `fetchFromGitHub`/`applyPatches` — the file was dead code, and both
switches dutifully built the bare all-major CUDA 13.4 tree. Tell-tales: the
**identical failed drv hash** across runs (inputs unchanged → same hash) and
no `-Wl,-z,noseparate-code` on the ninja link line. Wire-up:
`pkgs.applyPatches { src = ik-src; patches = [ ./sm75-arch.patch ]; }`.
Pre-launch proof, no build needed:
`nix eval …systemPackages --apply …` and grep `pkg.cmakeFlags` for
`CMAKE_CUDA_ARCHITECTURES=75` + `noseparate-code`.

## The working recipe

`--impure --expr` overrides of the flake's internal `llamaPackagesCuda` scope are a
dead end — `legacyPackages.x86_64-linux` does **not** expose `cudaPackages`
(`? cudaPackages` → `false`), so `overrideScope` can't re-inject it. The clean fix
is a local clone of the exact pin + one line:

```sh
git clone --depth 50 --branch main https://github.com/ikawrakow/ik_llama.cpp ik-src
# .devops/nix/package.nix:
#   -DCMAKE_CUDA_ARCHITECTURES=${concatStringsSep ";" (map dropDot cudaCapabilities)}
#   +DCMAKE_CUDA_ARCHITECTURES=${concatStringsSep ";" [ "75" ]}
git add .devops/nix/package.nix && git commit -m 'nix: pin sm_75'   # must be staged!
nix build 'git+file:///tmp/opencode/q4/ik-src#packages.x86_64-linux.cuda' \
  --no-link --print-out-paths --option builders ''
```

`--option builders ''` forces local (no zen3 round-trips); with `sm_75` only the
per-TU `cicc` peak and total work drop ~7× — ~15–25 min on 4 Kaby Lake cores,
safe even with modest swap.

## Operational notes

- **Watchers:** `nix log <drv>` only exists post-completion and the client hides
  ninja's stdout; measure live progress with
  `sudo ls /tmp/nix-build-llama-cpp-cuda-0.0.0.drv-*/build/**/template-instances/*.o | wc -l`
  or `ps | grep [c]icc`.
- **Reaping:** killing the `bash -c 'nix build … | tee'` wrapper leaves the real
  `nix build` client alive (use the child PID / `-<PGID>`, see
  `docs/workflow-conventions.md`).
- **Model data:** `~/models/qwen4/` — `unsloth/Qwen4-35B-A3B-GGUF` `UD-IQ2_XS`
  (12.95 + 11.52 GB shards; shard 2 is the 20B **engram** n-gram table) +
  `mmproj-F16.gguf` (0.9 GB). GGUF v3 magic verified.
- **Benchmark harness:** `/tmp/opencode/q4/run-bench.sh` (`bench` / `serve` / `chat`
  / `vision` / `tools` / `long` / `all`) — `llama-bench -ngl 99 -ncmoe 40 -ctk q8_0
  -ctv turbo4 --moe-cache-mib {512|1024} -fa 1` at 32K/131K, then `llama-server`
  with `--mmproj`, `--moe-cache-mib`, `--temp 0.6 --presence-penalty 1.0` (the
  post's compaction-loop mitigation). `NO_PINNED=1` sets `GGML_CUDA_NO_PINNED_WEIGHTS`
  if pinned CPU weights crowd the 32 GiB RAM.
- **Folding:** `sudo systemctl stop fah-client` before measuring (the GPU slot
  contends for VRAM); `start` afterwards.
- **Runtime trap — context-checkpoint resets (`-ctx-ckpt-i`):** the server logs
  `slot apply_checkp: … forcing full prompt re-processing due to lack of cache
  data` when every context checkpoint got invalidated. On this
  recurrent-hybrid (`qwen4exp`) path the checkpoint stamp
  (`llama_kv_cache_seq_pos_max`) lags the token cache, so at the default
  interval 512 the entries come out zero-width (`pos_min == pos_max`) and the
  validity rule (`pos_min < pos_next - n_swa`, `server-context.cpp:3972`)
  drops all of them near the prompt end — measured 28 resets in 20 min of
  live play, each re-prefilling the whole prompt at ~100 t/s (an 11.7K turn
  cost ~2 min of dead latency). Fix: `-ctx-ckpt-i 2048` — the surviving older
  checkpoint clears the threshold and restores in ~1 ms. Do **not** set `<=0`
  to "disable" it: `apply_checkpoint` is called unconditionally
  (`server-context.cpp:4475`) and an empty checkpoint list hits the *same*
  `do_reset` branch, re-prefilling every partial-cache reuse — strictly worse.

## Measured results (2026-12-16, `UD-IQ2_XS`, `-ngl 99 -ncmoe 40 -fa 1`)

Model auto-detected as `qwen4exp 35B.A3B IQ2_XS - 2.3125 bpw`, 22.33 GiB / 55.52 B params. Usable VRAM **5751 MiB** (not the nominal 6144). `NVFP4 W4A4 MMQ: unavailable` on Turing.

| Configuration | Metric | Result | Post's claim (2060 SUPER 8 GiB) |
| --- | --- | --- | --- |
| bench, 32K, `--moe-cache-mib 1024`, q8_0/q8_0 | pp512 / pp4096 / tg128 | 93.6 / 93.1 / **42.9 ± 0.5** | 580–830 pp / 50–70 tg |
| bench, 131K, `--moe-cache-mib 512`, q8_0/q8_0 | pp512 / pp1024 / tg128 | 94.3 / 87.3 / **35.1 ± 0.4** | — |
| server, 131K, text-only, cache 512 | sustained 600-token decode | **22.9 t/s** | 47–51 at 75–85K |
| server, 65K + `mmproj-F16`, cache 768 | sustained 600-token decode | **29.9 t/s** @ 5493/5751 MiB | — |
| server, 131K + `mmproj-F16` (once) | peak VRAM | **5401 MiB — loaded & served** | 128K zero-OOM (8 GiB) |
| cold turn TTFT | wall | ~1.0 s | — |
| tools (`--jinja`) | function call | ✅ `{"city":"London"}` | tool calling ✅ |
| vision turn (1×1 PNG, 40-token budget) | wall | ~2.4 s (incl. generation) | 3.1 s screenshot |
| needle recall @ ~8K depth, temp 0 | extraction | ✅ `zebra-lantern-741` | 32K needle ✅ |
| 8K-token prompt (server) | pp rate | ~88 t/s (91.5 s) | — |

**Verdict on the post's claims, from a 2 GiB-smaller card:** the shape reproduces — long-context 35B-A3B *serving* on a 6 GiB Turing card works (128K loads, vision loads, tools work, recall is correct), and warm decode lands at 55–75 % of the Super's range in proportion to the smaller hot-expert cache. The decode gap is mechanistic, not a mystery: the server log shows `unique_key_hit_rate=3.21%` at `ubatch <= 8` — at 512 MiB of expert cache a *sustained* 600-token turn streams nearly every token's top-8 experts over PCIe 3.0, while `llama-bench`'s `tg128` rides the pp-warmed LRU. Same cliff, one tier down.

**Prefill is where the post's numbers do NOT transfer: ~94 t/s vs 580–830.** With `-ncmoe N`, every prefill ubatch streams up to ~570 MiB/layer of IQ2 experts through the ~15.75 GB/s PCIe 3.0 x16 bus — the post's own "PCIe is the ceiling" observation, read from the other side: triple-digit prefill on this architecture belongs to the Strata/PolyStrata resident-budget path, not llama.cpp CPU-expert mode. On an old card, pick the engine by prefill, exactly as `docs/qwen4-35b.md` already advises for the fleet.

**`turbo4` lineage correction:** mainline `ikawrakow/ik_llama.cpp` has **no `turbo*` cache types** — its parser accepts only `f32/f16/bf16/q8_0/q4_0/q4_1/q5_0/q5_1/q6_0/iq4_nl` (`turbo4` → `Invalid cache type`, and the ggml type table's `tqk6/tqk7/tqp5..7` names are not accepted as cache types either). The `turbo*` naming belongs to the IceFog72/turboquant fork lineage. Reproduced as `-ctk q8_0 -ctv q4_0`, which matches the post's KV arithmetic: 131K measured `KV self size = 522 MiB` (K q8_0 341 + V q4_0 181) + 201 MiB f16 **indexer** cache (the QSA layers' separate K-cache — an unaccounted 200 MiB in the post's 1.04 GB figure).

**Gotchas hit during the run (each cost one pass):** `llama-server` logs **`HTTP server listening`**, not llama.cpp's `server is listening` — a correct 131K+vision server was SIGTERMed by its own readiness poller twice before the marker was fixed; tool calls need **`--jinja`** (else `500: tools param requires --jinja flag`); hand-typed base64 PNGs kept coming out corrupt (generate with stdlib `zlib` instead); a `[ -s file ] ||` guard resurrected the stale invalid PNG across one rerun. The 131K+vision combo sits at ~350 MiB of headroom on 5751 usable — it loaded once and transiently refused on a later run; treat 65K+vision / 131K-text as the reliable envelopes on 6 GiB.

Reproduce: `/tmp/opencode/q4/run-bench.sh {bench|chain}` (`NO_VISION=1` for text-only; `SERVER_WAIT` for cold-load ceilings; `RESULTS.md` beside it).

## Selecting it from opencode: the wake-on-request lane (2026-12-19)

`users/cjdell/opencode/plugins/auto-context.ts` registers every OpenAI-compatible
endpoint in its `SERVERS` list. The 2060 lane is lease-managed — nothing loads at
boot — so its entry carries two fields the others don't:

- **`staticModels`** — the inventory spelled out in the plugin (`qwen4-35b-a3b`,
  65536, text+image). A provider whose probe fails registers *nothing*, so without
  this the model would never appear in the picker when the card is idle. The live
  probe replaces the static entry the moment llama-server answers, and a later
  probe failure keeps the last known inventory.
- **`wake`** — a shell command run before that provider's **first** model request:
  `ssh -o BatchMode=yes cjdell@192.168.49.55 'sudo gpu-mode llm'`. `gpu-mode llm`
  stops `fah-client`, starts `llama-qwen4` and blocks until `/health` answers, so
  the 3–8 min cold load happens while the first request waits, instead of the
  request failing.

Mechanics: `ctx.session.hook("model.request", …, { providerID: "rtx2060" })` runs
before dispatch; it checks `/health`, and only if that fails does it run the wake.
The wake is deduplicated per provider in-process (`wakes` map), so five sessions
naming the lane on the same card trigger one load, not five. Title generations are
skipped — a title should not cost a cold load. The lane then **stays up**: nothing
hands the card back to folding@home except `gpu-mode fah` (or `gpu-mode off`).

In practice the first attempt of that blocked request hits the provider client's
own header timeout — you see `retrying (attempt 2): Timed out waiting for response
headers` — and OpenCode's retry lands on the freshly loaded model. So the cold load
costs one retried attempt, not a failed turn.

Two things to know before blaming the plugin:

- **ssh from the box running opencode must reach `.55`** (default `id_ed25519`
  key on this fleet; wheel sudo is passwordless there). A host that can't ssh gets
  a wake failure logged to the server log and the request goes out anyway, which
  shows up as `ECONNREFUSED`.
- The wake uses `node:child_process`, not `Bun.spawn`: the plugin runtime does not
  reliably expose Bun's spawn (the first version silently threw inside the try and
  every wake returned false).
- **`/health` answering is trusted as "the lease is live"** — correct only while
  `gpu-mode` is the sole writer of the card's state. The fleet-wide
  `fah-pause-window` timer (the 10:00–14:00 electricity window in
  `common/folding-at-home-native.nix`) starts `fah-client` at `pauseEnd` unless a
  lease unit is active, and its guard checked `llama-server.service` — a unit that
  exists only on zen3. On 2026-12-19 14:00:01 and 2026-12-20 14:00:05 the timer
  started folding *beside* a running `llama-qwen4`, and a later model pick waked
  nothing (health OK) — "selecting qwen4 on the 2060 did not stop folding@home".
  Fix: the guard reads the new `services.folding-at-home-native.leaseGuardUnits`,
  set to `llama-qwen4.service` in `hosts/kabylakeitx-nixos/folding.nix`. The
  recovery is always `gpu-mode llm` — it stops folding outright, re-asserting the
  lease regardless of who broke it.

## 131K text-only (2026-12-20): trading vision for the cache that matters

The service line dropped `--mmproj` and moved `-c 65536` → `131072`, keeping
`-ctk q4_0 -ctv q4_0 -fa 1 --moe-cache-mib 768`. Why it fits: the measured
131K envelope was 5401/5751 MiB *with* the ~0.9 GB vision encoder resident
and `q8_0` K-cache (`KV self size = 522 MiB` = K 341 + V 181); text-only +
q4_0 K (~170 MiB) leaves the load-bearing 768 MiB expert cache at 131K.
Why 768 is not negotiable — the **cliff, in numbers**: at 512 MiB the
server logs `unique_key_hit_rate=3.21 %`, i.e. a *sustained* turn streams
nearly every token's top-8 experts over PCIe 3.0 → **22.9 t/s** sustained
600-token decode (the `llama-bench` `tg128` 35.1 t/s at 131K/512 is a
pp-warmed-LRU burst); at 768 MiB the same sustained test measured
**29.9 t/s**. 896 MiB sits ~5621/5751 and is the size that OOM'd
mid-prefill with `q8_0` KV (`248a0e9`) — 768 is the validated floor.

**Prefill does not care about any of this: ~94 t/s flat** (pp512 94.3 /
pp1024 87.3 @ 131K; a real 8K prompt ~88 t/s) — `-ncmoe` streams ~570
MiB/layer of IQ2 experts through the ~15.75 GB/s PCIe 3.0 ceiling, so the
community's 580–830 t/s pp belongs to resident-expert engines, not this
one. Practical envelope of the 131K lane: **deep reuse of an already-
prefilled context** (`-ctx-ckpt-i 2048`), not bulk ingest — a cold full
131K prompt is ~23 min of prefill on this bus. The plugin's
`staticModels` (now `context: 131072`, `input: ["text"]`) mirrors the
run line; the live probe's `max_model_len` remains the SSOT while up.
**Superseded 2026-12-21:** the ~62-94 t/s ceiling was a CPU/GPU offload
*threshold*, not the bus — see "The expert-offload threshold" below; the
same line now prefills at ~450 t/s and a cold 131K ingest is ~5 min.

Verified 2026-12-19 (twice, from an idle card): the hook fires, `gpu-mode llm` stops
folding and loads the model, the retried request answers, and `rtx2060/qwen4-35b-a3b`
is selectable in the picker with the lane down. Note that in `opencode run -m …` the CLI can
resolve the model **before** the plugin's first registration lands (a ~100 ms
catalog-snapshot race); in the TUI, where the picker is read after startup, it is
there.

## 2026-12-21: the expert-offload threshold — prefill 62 → 450 t/s

The "PCIe is the ceiling" reading of the 62 t/s prefill was wrong. ik_llama.cpp
(PR 520, discussion #1812) decides per matmul whether to compute a
**CPU-resident** MoE expert block on the GPU by

```
ubatch * active_experts  >=  N * total_experts        (N = -cuda offload-batch-size)
```

with `N = 32` by default. For Qwen4-35B-A3B (256 experts, 8 routed per token)
that threshold is **1024 tokens**, and this lane runs the default `-ub 512`, so
*every* prefill batch took the CPU path: an i7-7700 whose governor caps at 2.4
GHz doing 8 expert matmuls per token. `-cuda offload-batch-size=16` moves the
threshold to exactly 512 and the experts are streamed to the card instead —
prefill goes from ~62 t/s to **~450 t/s** on a 122K-token prompt, ~7×, with peak
VRAM changed by ~4 MiB (the upload rides the compute buffers, not a new
allocation).

ikawrakow's own derivation of the optimum is `q × F_cpu / S_pcie`; for IQ2_XS
(`q ≈ 0.29` bytes/weight), ~0.3 TFLOPS of CPU and 15.75 GB/s of PCIe 3.0 that is
**6–16**, which is why the default 32 is simply the wrong number for this box —
it is calibrated for a fast CPU and a slow link. Decode is untouched by the
threshold (a 1-token batch never crosses it), so the decode number is entirely a
function of the expert cache.

Measured on the card, all with `-ngl 99 -ncmoe 40 -c 131072 -ctk q4_0 -ctv q4_0
-fa 1` (peak = max `nvidia-smi` used sampled every 1 s; llama's usable ceiling is
**5751 MiB**, and the 131K KV self size is 721 MiB):

| cache | extra flags | depth | peak MiB | prefill t/s | sustained decode t/s |
| --- | --- | --- | --- | --- | --- |
| 768 (deployed) | — | 11.5K | 4524 | 61.6 | 31.94 |
| 1024 | — | 11.5K | 4780 | 62.5 | 33.29 |
| 1280 | — | 11.5K | 5036 | 62.9 | 35.79 |
| 1536 | — | 11.5K | 5292 | 62.8 | 37.40 |
| 1792 | — | 11.5K | 5596 | 60.7 | 38.60 |
| 2048 / 2304 | — | — | — | **does not load** (`cudaMalloc` 493 MiB → OOM) | — |
| 1536 | `-cuda offload-batch-size=16` | 122K | 5516 | 449.3 | 30.96 |
| 1536 | same + `--moe-cache-policy classlru` | 122K | 5516 | 451.3 | **33.26** |
| 1664 | same + classlru | 122K | 5644 | 453.4 | 32.90 |
| 1792 | same + classlru | 122K | **5750** | — | OOM on the first ubatch |
| 1280 | same + `-b 2048 -ub 1024` | 122K | **5750** | — | OOM |
| 1280 | same + `-b 2048 -ub 1024` | 30K | 5646 | 596.7 | 34.52 |

Readings:

- **Cache size never moved prefill** (61.6 → 62.9 t/s across 768–1280) because
  the experts were on the CPU either way. It moves decode: the cache is what
  decode rides. 1792 MiB is the largest that *loads*, and 2048 MiB is the load
  cliff.
- **Depth is the VRAM wall, not load.** 1792 MiB cache loads fine and dies on the
  first ubatch at 5750 MiB; 1536 MiB peaks at 5516 MiB at 122K and leaves the
  ~250 MiB the sparse-FA scratch needs. Same for `-ub 1024`: at 30K tokens it is
  30 % faster prefill, at 122K it OOMs, because the attention compute buffers
  double. So the deployed line keeps `-ub 512` and takes the 450 t/s that the
  threshold alone gives.
- **`classlru` (ik PR 2861) is free decode**: identical VRAM, +7 % sustained
  decode at 122K depth (33.26 vs 30.96). It is the deployed policy.
- RSS peaks at 24.4 GiB (unit `MemoryMax = "30G"`), so the pinned host experts are
  the RAM limit, not the card.
- `llama-bench` with the deployed flags and a 768 MiB cache reproduces the doc's
  "94 t/s" only as a burst: pp512 68.1, pp4096 74.4, pp16384 70.0 — the earlier
  94.3 was pp512 with `q8_0` KV, and sustained prefill was never that high.

Harness: `scripts/qwen4-cache-sweep.sh <cache...>` stops the lane, runs each
candidate as an ad-hoc `llama-server` with the deployed flags plus `EXTRA_FLAGS`,
samples VRAM every second, and reports prefill/decode from llama's own per-request
`prompt eval time` / `eval time` lines. Big prompts are posted from a file — a
122K-token payload is ~400 KB of JSON and curl rejects it as argv.

## 2026-12-21: conversation parking — host-RAM conversation state, and why upstream's `lcp` eviction does not reproduce here

The Qwen4 lane has **one slot** (`-np 1`): a second slot would need its own share of the 721 MiB KV pool at 131K and the card has no room. So when the main agent and a subagent alternate, the single slot is handed over and the previous conversation's state is thrown away — the next turn re-reads the whole prompt. That is the journal line `prompt eval time = 78263 ms / 32615 tokens`: **78 s of prefill for one turn**. Over 12 h of live traffic before this change: 42 requests, **112,275 prompt tokens prefilled in 409 s**, worst single turn 32,615 tokens / 78.3 s, and 34 `dropping invalid context checkpoint` lines against only 3 checkpoint restores.

ik_llama.cpp has two mechanisms that fix this without touching VRAM; both keep their state in **host RAM**:

- **the parked-conversation cache** (`-cram`, `-crs`, `-cram-n-min`). When the slot is about to lose a conversation (`f_keep < -crs`, i.e. more than half of the cached prompt would be discarded), `prompt_save()` calls `llama_state_seq_get_data()` and copies the *entire* sequence state — KV cells **and** the Gated DeltaNet conv/recurrent state, which cannot be rewound — into a RAM cache. A later request that matches a parked entry is hot-swapped back with `llama_state_seq_set_data` instead of being prefilled. Measured: a parked 41,333-token conversation costs **898 MiB**.
- **context checkpoints** (`-ctx-ckpt`, `-ctx-ckpt-i`). A snapshot of the state at a position, so a continuation re-prefills only from the deepest *valid* checkpoint (valid = `pos_min < pos_next - n_swa` — the reason the zero-width checkpoints at the default interval 512 were useless on this hybrid).

Upstream shipped a new eviction strategy the same day: **PR 3215** (`--ctx-checkpoints-eviction lcp`, merged 2026-12-21, opt-in; `variance` stays the default). Its claim, on Qwen4-35B-A3B with OpenCode subagents: **127.3 s** of shared-prefix re-evaluation → **6.92 ms** checkpoint restore + 195 ms of new tokens, with `--ctx-checkpoints 4 --ctx-checkpoints-interval 0`.

### Measured here: `lcp` is a regression on this box

Harness: `scripts/qwen4-park-replay.sh` replays the shape agent traffic has on one slot — a conversation that grows turn by turn, a subagent fork off the **same** prefix, a return to the long conversation, a deep parked conversation, then a return again — and reads the tokens the engine really prefilled from its own API echo (`"prompt_n":N,"prompt_ms":M`). `scripts/qwen4-park-ab.sh` runs the same replay against ad-hoc servers so **only the parking flags differ** (each case is a cold model load). Tokens are counted per request; "5 tokens" means a full parked restore.

Short replay (prefix ~3.9K tokens, 5 turns, conversation 13.2K):

| config | tokens re-prefilled | prefill s | peak RSS | fork (B1) | return (A-back) |
| --- | --- | --- | --- | --- | --- |
| old pin, `variance`, ckpt 32, `-cram 8192` | 47,218 | 144.1 | 24,500 MiB | 1,883 | 5 |
| new pin, `variance`, ckpt 8, `-cram 3072` | 47,218 | 141.8 | 23,009 MiB | 1,883 | 5 |
| new pin, **`lcp`**, ckpt 4, interval 2048 | 62,879 | 195.8 | 23,145 MiB | 3,931 | 4,632 |
| new pin, **`lcp`**, ckpt 4, interval 0 | 64,927 | 199.7 | 23,368 MiB | 3,931 | 4,632 |
| new pin, **`lcp`**, ckpt 8, interval 2048 | 47,218 | 158.9 | 23,854 MiB | 1,883 | 5 |

Deep replay (prefix ~3.9K tokens, 12 turns, conversation 41,333 tokens, deep park 60K) — the depth where eviction actually bites:

| config | tokens re-prefilled | prefill s | peak RSS | parked checkpoints |
| --- | --- | --- | --- | --- |
| `variance`, ckpt **8**, `-cram 3072` | **76,467** | 246.9 | 24,022 MiB | 8 × 63 MiB = 898 MiB |
| `variance`, ckpt **16**, `-cram 3072` | 76,467 | 246.8 | **26,071 MiB** | 16 × 63 MiB = 1,404 MiB |
| `lcp`, ckpt **8**, `-cram 3072` | **148,531** | 431.6 | 24,531 MiB | 898 MiB |

Why `lcp` fails here: it pins the checkpoint slots on the longest-common-prefix root and then updates **only that root**, so the tail stops advancing. From turn 9 on every turn re-reads from 24,324 (6,798 → 10,199 → 13,600 → 17,001 tokens growing each turn), and the parked-conversation full restore that `variance` gets (5 tokens) never fires — returning to the conversation re-prefills 17,001 tokens. At cap 4, upstream's own recommendation, it is worse still: the pinned roots consume the slots, the 2,048 interval checkpoint is gone, and a fork re-reads its entire 3,931-token prefix.

`variance` at cap 8 keeps **both**: the root checkpoint at 2,048 is still there at 41K depth (the fork restores there, 1,883 of 3,941 tokens prefilled) *and* a rolling tail that advances every turn (17,521 → 41,320), so each turn only pays for what is new.

### Deployed

```
-ctx-ckpt 8 -ctx-ckpt-i 2048 -cram 3072 -cram-n-min 2048
```

- `-ctx-ckpt-i 2048` (default 512) is load-bearing: at 512 the checkpoints come out zero-width on this Gated DeltaNet path and the validity rule drops them near the prompt end (28 `forcing full prompt re-processing` resets in 20 min of live play). Do **not** set it `<=0` — `apply_checkpoint` is called unconditionally, an empty checkpoint list hits the same `do_reset` branch, and every partial reuse re-prefills.
- `-ctx-ckpt 8`: cap 16 re-prefills the identical tokens but costs 1.4 GiB of park RAM and 2 GiB of peak RSS on a 31 GiB box; 8 is where more snapshots stop buying anything.
- `-cram 3072`: the wall is RAM, not the card — 24.5 GiB of the model is mmap'd page cache the CPU-resident experts read on every prefill, and an unbounded park evicts it. 3072 MiB holds ~3 conversations at 41K tokens.
- `-cram-n-min 2048`: a title/probe one-shot must not evict a real parked conversation.
- The pin bump to `cd09dcac…` is kept (it carries the park/checkpoint code and `sm75-arch.patch` still applies), **but `-ctx-ckpt-e lcp` is not used**. Re-test it if a future release changes the eviction code.

Peak VRAM across every case: 5,338–5,360 MiB — parking never touches the card, which is the whole point on a 6 GiB GPU.
