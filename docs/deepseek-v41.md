# DeepSeek-V4.1-Flash-1017 (`deepseek.service`) — the retired-engine lane

> **2026-12-06 layout update:** the pack now lives on the **fast WD_BLACK root**
> at `/models-nvme` (a plain directory, no longer a mount) after the
> single-partition migration in `docs/storage-migration-2026-12-06.md`. The
> drive-role table below describes the pre-migration layout (the P3 is now
> `/home`); the engine/flag/register analysis is unchanged.

Added 2026-12-01/02, **staged but not yet switched**: the lane is in the swap
table and the toplevel builds, but the 248.5 GiB of weights was still
downloading when this was written, so `deepseek.service` stands down on
`ConditionPathExists`. Everything below that says "measured" was run here; the
one `PENDING` block is the end-to-end proof.

| | |
| --- | --- |
| `model` id | `deepseek-v4.1-flash-1017` |
| engine | Strata **`strata-dsv41` 0.1.59**, HIP, prebuilt (never open-sourced) |
| serve layer | the 0.2.13-era `serve/` (Python) → `strata-server-dsv41` |
| unit / port | `deepseek.service` → `127.0.0.1:8098`; select it on `:8080` |
| weights | `/models-nvme/deepseek-v41` (248.5 GiB) + pack `maya-ds4/` + `/models-nvme/dspark` |
| nix | `hosts/zen3-nixos/ai/deepseek.nix`, `./strata-dsv41-package.nix`, flake `.#strata-dsv41` |
| scripts | `scripts/fetch-deepseek-v41.sh`, `scripts/pack-deepseek-v41.sh` |
| mirror | GEN8 `cjdell@192.168.49.23:/sas-24tb/ds-downloads/strata-dsv41-v0.2.13/` |
| status | download in flight; **not live** — `gpu-mode`/swap treat it as any other engine |

## Why this runs on a component upstream retired

`strata-dsv41` **has no source**: grepping the pinned 0.2.23 checkout for
`dsv41|deepseek41` finds only `docs/data/release.json` (the distribution
manifest, which is how we know the file names) and the Terminal's retirement
stubs — no CMake target, no engine source. It ships only as the signed feed's
`dsv41` component, and Strata dropped the family in **0.2.14**. The retirement
text, `strata_control/retired.py`, verbatim:

> Strata ran DeepSeek-V4.1-Flash up to 0.2.13 on an engine of its own
> (strata-dsv41). This version does not: a DeepSeek config is refused before
> anything starts and before any file of it is written, its model files are
> never touched, and the words name where they are and how large, so the person
> can decide.

The **binary was never withdrawn**: `v0.2.13` still carries
`strata-dsv41-0.1.59-linux-x86_64-hip-rx9070.tar.gz`, and its `BUILD.json` says
`"archs": ["gfx1200","gfx1201"]`, `"backend": "hip"`, `"portable": true`. So the
lane pins two v0.2.13 release assets by the sha256 in that release's own
`SHA256SUMS.txt` (upstream-attested, not computed by us):

| asset | sha256 |
| --- | --- |
| `strata-dsv41-0.1.59-linux-x86-64-hip-rx9070.tar.gz` (350 MB) | `fcc7b94f8274887b532a40e10817b58adf62ef7f2c9c32bb4b6317e224aa58d0` |
| `strata-control-0.1.59-linux-x86_64.tar.gz` (95 MB) | `14a9fde3dbde5a16cd1a0d34fe04b3dca38c462114a534f8813a00fcabfc4f5d` |

**Why the control tarball is in the package at all: the engine is not a
server.** `strings` over `strata-dsv41` contains no HTTP literals — the
OpenAI/Anthropic endpoints are Strata's Python serve layer, which spawns
`<exe> --serve` and pipes `GEN <max_new> <ids>` / `T <id>` lines (see the
`strata-server` header in `./strata-package.nix`). Serve and engine are paired
by protocol version — the rule already written in `strata.nix`'s `execFor` ("0.2.21
serve speaks 0.2.21 engine's protocol") — so a 0.1.59 engine needs the 0.1.59
serve, which is what `strata-control-0.1.59` ships. Two facts close the loop,
both checked against the built package:

* its `--help` accepts exactly the flags the unit passes
  (`--engine strata --config … --host … --port …`);
* its `/v1/status` carries the two fields `./strata-swap.py` reads
  (`"loaded"`, `"activity": {"in_flight": …}`), so the shim drains and waits on
  this lane with **no new shim code** (`kind = "strata"`).

**No `./rocm10-runtime.nix`** is involved (`"portable": true`, and its own
ROCm): the tarball carries
`libamdhip64`, `rocblas`, `hipblaslt`, `librocmkvsa`, `hiprtc`, `tensilelib`
**including `Kernels.so-000-gfx1201.hsaco`**, which is
the whole reason the package installs the layout intact under `lib/` instead of
splitting `bin/` from `lib/`. Its `SYSTEM-LIBS.txt` asks the host for exactly
two things: `libstdc++.so.6`, `libatomic.so.1`.

⚠️ **Don't confuse two unrelated "0.1.59"s**: this `dsv41` *component* is version
0.1.59, and Flash-Next's *engine* is also pinned at 0.1.59.1 — Strata versions
each component separately. Same for `--arch deepseek41`, which exists in both
the 0.1.59 serve we run here and the 0.2.x serve we don't.

**Provenance**: the binary self-identifies as `maya-ds4` — the DeepSeek engine
of **Project Maya** (`mw00/project-maya`, MIT), from which Strata ported it.
Strata keeps that attribution in `engine/src/inkling2/ink_gguf_loader.h` ("Based
on Project Maya") even after dropping the DeepSeek line, and that Maya-derived
loader is what our Inkling lane runs on. Maya is alive (3.6k stars, pushed the
day this lane was built), documents the pack format, publishes a DSpark drafter
for this exact checkpoint, and has a working Discord — hence the rule adopted
here: **run the community's tooling, not a reconstruction.**

## Why upstream dropped it (in case that ever needs re-litigating)

Nobody upstream ever said. `retired.py` states the *what* and the *when*, not
the *why*, and #6072 ("Why was deepseek removed without any warning?", closed)
has a bot and five users and **no maintainer comment**. #6048 is the practical
complaint: the refusal lives in the **launcher**, so reinstalling 0.2.13 or
downgrading the engine to 0.1.59 does not bring the models back. The community
account in #6072 is a roadmap dispute over non-target MoE (#310 refused →
Project Maya → Strata ports `maya-ds4` as `strata-dsv41` → support withdrawn);
#6048's alternative reading is the maintenance cost of tracking the Maya import
across backends. Neither is attributable, so this lane treats the dependency as
**an orphaned closed binary**: `ConditionPathExists` gates make it inert on any
host without the files, and both tarballs are mirrored off-box.

## The files, and why the Engram quant is the decision

`ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF`, IQ2_XS ("2.00 bpw") set,
HF commit `65d53bc8be65123e255ff02f3ded958b6dbf54fd`. That file list is what the
published gfx1201 numbers ran on (shard sizes match byte-for-byte). Despite the
`-of-00006` names the repo ships **five** IQ2_XS shards.

| file | bytes |
| --- | --- |
| 5 × `DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XS-0000N-of-00006.gguf` | 5 780 704 · 39 581 533 600 · 39 417 972 640 · 39 079 187 648 · 37 141 423 776 |
| `DeepSeek-V4.1-Flash-Engram-IQ4_NL.gguf` | 110 595 290 816 (103 GiB) |
| `mmproj-DeepSeek-V4.1-Flash-1017-BF16.gguf` (downloaded, **not packed**) | 972 208 096 |

The Engram is DeepSeek's n-gram conditional-memory table, read at **random**
offsets during prefill and deliberately not VRAM-resident. Maya's own docs:
"the Engram adds 189 GB at FP8 (94.5 GB for the half-precision table set)" and
"a machine with less than about 128 GB of RAM uses the half set". **IQ4_NL at
103 GiB *is* that size class** — so this set is the ~90 GB-RAM choice Maya
prescribes, not a compromise. The drafter and packer are Maya's, pinned with
real content hashes (the ISTA set is Xet-hosted and publishes no LFS oids, so
those files are pinned by exact byte count only):

| file | bytes | sha256 |
| --- | --- | --- |
| `dspark/dspark.bin` | 7 967 616 768 | `42df65159f980a9189d80597e42b30012c7b10e0dd385a47051f3b2fd659bb7b` |
| `dspark/dspark.json` | 96 965 | `639c3144bca8cfe4db59057047dca40411f0cc732796e2a9321feb98fee2295f` |
| `tools/ds4/pack_gguf.py` | 37 457 | `f45c5c16cbd59d5aa1ad5b22d07f082818d4d806cfa9254b66bc173d9a458859` |
| `tools/ds4/engram_hash.py` | 5 948 | `764106d9c4c48c0a16f2357903806872333775bda374690a21e08bb5430ecba4` |
| `tools/strata_tokenizer.py` | 28 002 | `c2ea4639846c43c0f6bb4efec3cee25d892fec4bceb46aedc084bf3240524f47` |

Maya @ `c9f5560142fca4cc6d97acf1a44bd89cd0727d3b`; Maya HF
`peasantsmith/DeepSeek-V4.1-Flash-1017-Maya-GGUF` @ `928ffcc3b0497f1d2f356d87ed17a1b8641bd382`.
**Smaller drafters exist there** (`dspark-xs.bin` 3.40 GB, `dspark-xs2.bin`
4.25 GB, experts IQ2_XXS + dense Q8_0): if VRAM gets tight, fetch one and point
`deepseek.nix`'s `drafter` at its json — that is the whole change.

## The disk, and what actually limits this

`/models-nvme` is the CT1000P3SSD8 (serial `2304E6A26DB6`) wiped and formatted
for this on 2026-12-01: one GPT partition, ext4 label `models-nvme`, **UUID
`5153337f-47f3-4351-87f5-8191d800c186`**, 916 G free. `deepseek.nix` declares
the mount (**UUID + `nofail`**), deliberately not in `hardware-configuration.nix`
— that file is what `nixos-generate-config` rewrites, and this host's two NVMe
kernel names swap between boots, so anything naming `/dev/nvme1n1` is a bug
waiting for one reboot. `nofail` because a dead data disk should cost this lane,
not the build server's boot.

Measured here, and the reason it is a second disk at all:

| | |
| --- | --- |
| boot WD_BLACK SN770 (also serves `/nix/store`) | **1.1 GiB/s 4K random** (302k IOPS), 4.1 GiB/s at 2 MiB |
| RAM | 96 GB DDR4-3600, 4 DIMMs = **2 channels** → ~57 GB/s theoretical |
| GPU | RX 9700, **gfx1201** — the same RDNA4 ISA family as the RX 9070/XT in the rows below |

Decode traffic is the expert set + KV, which live in RAM once loaded (Maya
docs: "decode traffic runs from RAM, at full speed"), so decode is bandwidth
bound and prefill is what touches disk — as random reads. That is what the
second NVMe is for.

## What to expect for speed (published, same card family)

Project Maya's report table, the gfx1201 rows:

| ref | quant | GPU | RAM | decode |
| --- | --- | --- | --- | --- |
| #213 | Maya-S | 1× RX 9070 XT | 128 GB | 21.4 tok/s |
| #1010 | Maya-XS v2, 256K | 1× RX 9070 XT | 126 GB | 23.9 tok/s |
| #756 | Maya-S24, 262K | 1× RX 9070 | 63 GB | 18.4 tok/s |
| #934 | Maya-S24, 128K, tuned | 2× RX 9070 | 89 GB | 33.0 tok/s |
| #395 | Maya-S24 | 2× RX 9070 XT | — | 44.1 tok/s |

zen3-nixos sits **below every single-card row** on RAM (96 GB) and has half the
cards of the two-card rows, on 2 memory channels. Honest expectation: the
**10–20 tok/s band** — a background/heavy-context/judge lane, not the thing the
console waits on. Two R9700s would double it; 128 GB would buy the top row.

Measured on this box (2026-12-02, `scripts/deepseek-probe.sh` — frees the lease,
smokes, serves the shipped config, restores):

| measurement | result |
| --- | --- |
| `strata-dsv41-smoke` (pack sanity) | **"The capital of France is Paris."** — coherent, ~8 s incl. engine start |
| decode, **steady state** | **12.8–14.5 tok/s** (`/metrics`' own `decode_tok_s`: 14.5 over an 885-token answer, 12.8 over a short one) |
| decode, first 44 tokens after a load | 6.5 tok/s — warm-up, **not** the lane's rate (see below) |
| decode, 27.5K-token prompt | 5.9 tok/s at first, and the answer is Line 1207 verbatim from the middle of the fill |
| prefill | 27 524 tokens in 36 s ≈ **764 tok/s** |
| VRAM after `gpu-mode free` | 32 546 MiB of 32 624 free (the whole card) |
| swap, both directions, answer included | **39 s in, 38 s back** — the shim's measured cost |

**Read the first-message number with care** (a mistake made here, then corrected
from the dashboard): 6.5 and 9.1 tok/s came from 44- and 120-token samples taken
immediately after a load, where the first tokens pay expert-cache warm-up and
the RAM store's fill. Sustained rate is **~13–15 tok/s** — the low end of Maya's
published 21.4/23.9 rows, which is where 2 memory channels and an IQ2_XXS-heavy
GSQ set should land. Prefill is healthy at ~760 tok/s because experts stream
from the NVMe.

What the engine decided for itself at start (`/var/lib/deepseek/deepseek.log`
and `/metrics` — it is worth reading before tuning anything):

```
ds4: experts per word: 5 (faster mode: one RDNA4 card, the CPU lane does most of
     the experts; full quality: --experts 6)
ds4: CUDA0 layers [0, 39] + head: weights 5.86 GB, experts 25.22 GB
     (2554 of 15360 in VRAM), 574 MiB free
ds4: 12806 routed experts on the CPU lane (124.6 GB, in place in the model's files)
ds4: RAM store: up to 6537 slots of 11.4 MB (74.4 GB), 8 reader threads,
     unbuffered reads; 6537 hottest read in (59.8 GB) in 19.1 s
ds4: DSpark not loaded: the routed experts (149 GB) are far more than the GPU
     holds (33 GB), where its verify rounds read 3.3x a token's bytes and gain
     nothing (--dspark on loads it anyway)
```

So `--dspark auto` is **declining the drafter by design here**, and that is the
right call: verification would read 3.3× a token's bytes from the NVMe for a
drafter whose wins come from VRAM-resident experts. `--dspark on` forces it if
that ever needs to be tested; `/metrics` reports `"drafting": "off"` and every
request shows `drafts_offered: 0`. Also note `--experts 5` is the engine's own
"faster mode" pick for one RDNA4 card — `--experts 6` is the full-quality
setting, slower here.

## Building the pack

```sh
scripts/fetch-deepseek-v41.sh                          # 248.5 GiB, resumable, hours
scripts/fetch-deepseek-v41.sh --extras-only --tools --drafter
scripts/pack-deepseek-v41.sh                           # ~1 GB of index; copies no weights
engine=$(nix build --no-link --print-out-paths .#strata-dsv41)
$engine/bin/strata-dsv41 --pack /models-nvme/deepseek-v41/maya-ds4 --pack-info
$engine/bin/strata-dsv41-smoke --exe $engine/bin/strata-dsv41 --pack /models-nvme/deepseek-v41/maya-ds4
sudo systemctl start deepseek
```

The engine takes `--pack <dir>`, **not a GGUF** (`--pack-info` on a bare
directory answers `ds4.txt: not found`). Maya's `pack_gguf.py` (stdlib-only,
"no weights are copied", hashed by the script before it indexes anything) writes
next to the GGUFs: `ds4.txt` (geometry), `tensors.txt` (tensor → file/offset —
why nothing is duplicated), `engram.bin` (the hash tables) and `tokenizer/`.
Serve needs that **tokenizer directory** specifically: it tokenises prompts
itself and pipes ids to the engine, reading the pack's `tokenizer.json` because,
in its own comment, "DeepSeek's differ". A `tokenizer: {}` config makes it die
with "the model's tokenizer is missing".

**The mmproj is excluded**: pictures need Maya's `vision_pack.py` *folder*, not
llama.cpp's mmproj, so the lane is text-only (`--vision off`). Excluding it is a
`--shards` job, **not** `--without`: paid for live, `--without` means "this shard
of the split holds only its Engram tables, take them from `--engram`" and refuses
to run without `--engram`. Naming the model's own six `*.gguf` files with
`--shards` leaves the foreign one out of the index, which is what
"a folder may hold an earlier layout" is for.

What a **good** pack looks like here (the engine's own reading of the one this
script produced — check these four numbers against it before trusting any
future re-pack):

```
pack-info /models-nvme/deepseek-v41/maya-ds4
  model_dir /models-nvme/deepseek-v41   format gguf   40 layers x 384 experts, 6 used;
  dim 5120, ff 2304, vocab 129280
  # pack_gguf.py itself: "deepseek-v41: 48529 tensors in 7 files (... Engram 2 layers
  # x 24 hash columns, the DSpark drafter -> .../maya-ds4)"
  # DSpark geometry is NOT in the GGUF: the packer takes it from DeepSeek's own values
  # (dspark_block_size 5, noise token 128799, markov_rank 256, 128 routed experts,
  #  3 per token, target layers [37,38,39]) — which is why the drafter json must be
  #  the pinned Maya one and not a guess.
```

## Run line, and the knobs left unturned

`deepseek.nix` → `runConfig.args`: `--pack … --max-context 65536 --dspark auto
--vision off`.

* **65536** is Maya's own rule: "the default 262144 where VRAM + RAM hold the
  model, else 65536". 248.5 GiB does not hold in 96 GB.
* `--vram-experts` stays at its default **1** (as many experts as fit) and
  `vramMinMiB = 30000` in the swap table exists *because* of that default: a
  card only partly released does not fail, it silently runs a smaller cache —
  the "works but slow and nobody can tell why" failure.
* In the order worth trying when this needs to be faster: **`--ssd-cache auto`**
  (a RAM store of whole experts read `O_DIRECT` past the page cache — the
  documented scenario is "a 64 GB PC beside a 120–270 GB GGUF", i.e. this box),
  `--ssd-policy lfu`, `--mmap-experts off`. Then `--experts N` (sparsification)
  and `MAYA_DS4_CPU_LANE_CPUS` (`docs/DS4_CPU_LANE_ORDER.md`: +9.8 % decode on
  an EPYC by spreading workers across L3 groups — read it first, masking the
  whole process made things *worse* there).

## Swapping, and what it costs

```sh
curl -s http://127.0.0.1:8080/v1/chat/completions -d '{"model":"deepseek-v4.1-flash-1017",
  "messages":[{"role":"user","content":"What is the capital of France?"}]}'
```

The shim (root, unlike the DynamicUser engine units — its job is `systemctl
start/stop`) drains the live engine, stops it, waits for 30 GiB free, starts
this unit, polls `loaded:true` and forwards. **Measured both directions on the
deployed stack: 39 s in, 38 s back out**, answer included — not the "minutes each
way" this first guessed. The reason is that the engine mmaps the shards and
streams only the experts it touches (`--mmap-experts auto`), so a load is not a
250 GB read; the page cache and `expert-profile.bin` warm it further.
`journalctl -u deepseek -f`, the engine log `/var/lib/deepseek/deepseek.log`, and
`ds4-slots/` beside it (the engine parks one set-aside conversation, capped by
`STRATA_DS4_SLOT_GB` = 2, so agent turns do not re-read their prompts).

## Dashboard

It has one, and it is the same Strata UI as the main lane — the 0.1.59 serve
ships `serve/web/index.html` (chat) with **Monitor / Images / About** tabs.

| what | where |
| --- | --- |
| chat + Monitor/Images/About UI | `http://127.0.0.1:8098/` on zen3; **`http://192.168.49.50:8080/`** or `https://strata.ai.chrisdell.info/` while this lane is live |
| live metrics (JSON) | `/metrics` — tok/s + mean, prefill rate, GPU util/mem/temp/power/PCIe, RAM, disk read, per-request `decode_tok_s`, expert placement |
| Grafana/Prometheus | `/metrics/prometheus` |
| status / slots / telemetry / props | `/status`, `/slots`, `/v1/telemetry`, `/props` |
| per-request inspector (prompt + answer) | **off** — needs `--api-monitor`, which keeps the last 100 requests' prompts and answers in RAM; opt in deliberately (it is conversation content in memory, and changing the run line means the next switch restarts the unit) |

**The shim is why `:8080/` works for this lane at all**: `strata-swap.py` forwards
every GET it does not answer itself to whichever engine is live, so the existing
vhosts serve this UI with no new nginx config — the URL shows Flash-Next's UI or
DeepSeek's depending on which engine holds the card. Verified 2026-12-02 with the
lane live: `/`, `/metrics`, `/metrics/prometheus`, `/status`, `/v1/telemetry`,
`/props`, `/slots` all 200 through `:8080`; `/api-monitor` 404.

This is where the corrected tok/s number came from: the Monitor view's
`decode_tok_s` (12.8 and 14.5 on real requests) versus the 6.5 of a 44-token
sample taken straight after a load.

## Could the second NVMe help? (asked 2026-12-02 — measured, not guessed)

**Short answer: modestly, and only for prefill. The RAM store is the lever that
matters, and it is already spent.**

The two drives are not equal, which is the whole story:

| drive | link | holds | free | role here |
| --- | --- | --- | --- | --- |
| WD_BLACK SN770 1 TB (`nvme0n1`, 01:00.0) | **PCIe 4.0 x4** (16 GT/s, x4) — ~5 GB/s seq | `/`, `/nix/store`, `/home` | 81 G on `/`, 11 G on `/home` | the build server's OS + home |
| Crucial P3 1 TB (`nvme1n1`, 05:00.0) | **PCIe 3.0 x4** (8 GT/s, x4) — ~3.5 GB/s seq | the model (265.6 GB) | 660 G | the weights |

What the engine's own counters show while it works (`/metrics` sampled during a
real run):

* prefill (`state: reading`): **2.5–2.7 GB/s** from the P3 — ~77 % of that link's
  practical ceiling, so prefill **is** bandwidth-limited there;
* decode: 0.3–2.0 GB/s, with per-request decode between **4.0 and 21.9 tok/s**
  (~20K-token prompts both) — so the slow requests are not simply "the drive is
  saturated", they are stalls, and the engine's per-request `file_mb` /
  `file_blobs` / `hit_rate` counters are **null on 0.1.59**, which is why this
  cannot be attributed from outside without a controlled A/B.

Ways to actually use the faster link, cheapest first:

1. **One 39 GB shard on `/` via a symlink into the model dir** (the pack resolves
   files by name, so a symlink is transparent). ~15 % of the weights then read
   from a ~2× faster link, in parallel with the P3 → single-digit percent on
   prefill, and it spends half the root filesystem's free space on the fleet's
   build server. Cheap, unexciting, reversible.
2. **Move the Engram to the fast drive** — the structurally right split. The
   `Engram-IQ4_NL.gguf` (110.6 GB) is the file read at **random** offsets
   (`engram_lookups`, 2 layers × 24 hash columns), i.e. the latency-bound one;
   expert streaming is the sequential one. It does not fit in 81 G, so it means
   moving ~110 GB of `/home` bulk onto `/models-nvme` first (660 G free) and
   then symlinking the Engram from `/home`. Real gain on prefill and on the
   stall-prone decode, real effort, and it is a `/home` reorganisation — the
   owner's call, not an agent's.
3. **Stripe the model across both drives (LVM/RAID0)** — the only version that
   uses both links for *all* the weights. It needs both drives wiped, and the
   boot drive cannot participate: no.

What is **not** the lever: buying bandwidth. At 2.7 GB/s of a ~3.4 GB/s link the
drive is not saturated; perfect striping bounds prefill at ~+25 % and decode at
less, because the 74.4 GB RAM store (`6537 slots`, filled in 19 s at start) and
the 2554 VRAM-resident experts already absorb almost all hot traffic. The cheap
experiments that beat a disk change here are `--ssd-policy lfu` (the log shows
`policy 0` by default) and `MAYA_DS4_CPU_LANE_CPUS` (Maya's own doc measured
+9.8 % decode on an EPYC by spreading workers across L3 groups) — both are one
line, both need the unit restarted, so both belong in a queue after the current
task.

## Gotchas, each one paid for

* **`/lib64` is not a NixOS thing.** The engine's `PT_INTERP` is
  `/lib64/ld-linux-x86-64.so.2`; this host happens to have a `/lib64`, exactly
  the accident that makes a lane look portable. The package does **not**
  patchelf it — the feed's `engine-component.json` carries a sha256 per shipped
  file and a patchelf would falsify that manifest against the archive. The
  wrapper invokes Nix's own loader with `--library-path`.
* **Nix indented strings keep backslashes literal, and an unquoted heredoc in a
  builder expands `$@` to the *builder's* arguments.** The first wrapper
  produced `strata-dsv41 installPhase`, answered with "unknown option
  installPhase". `"\$@"` inside `''…''` is the correct spelling (and no `$` in
  that generated comment).
* **stdenv runs `checkPhase` before `installPhase`**, so the two build-time
  checks live in `postInstall` — an `$out` path does not exist yet in
  `checkPhase`.
* **`fetchurl` in this pin has no `unpack` argument** and `srcs` must be a list,
  not a set; the unpack phase selects sources by store **name**
  (`*-strata-dsv41-*`, `*-strata-control-*`) so a reorder cannot swap the engine
  and the serve layer.
* **Never run two copies of the model set at once.** Both resume into the same
  `.part` files and `wget -c` from two processes writes at overlapping offsets —
  right size, wrong bytes, invisible to a byte-count pin. This cost a 13 GB
  Engram partial on day one; `--extras-only` exists so the drafter/packer can
  run beside a long pull.
* **A missing file makes the lane "unavailable", not broken** — that is
  `ConditionPathExists` on the pack, the shards and the drafter, on purpose (a
  swap that starts an engine which dies mid-request is worse than one that
  refuses). `systemctl start deepseek` then `systemctl status deepseek` names
  the failed condition.
* **An engine can outlive its unit** (the inkling lesson): `ExecStopPost`
  pkills the deployed argv, model path included, so it cannot match an
  operator's own `pgrep` line.
* **`strata.service` reads `failed` after any swap-out** — the *serve* layer
  raises `BrokenPipeError` closing the engine pipe during shutdown and exits 1
  (same in 0.2.23 for Flash-Next; nothing to do with this lane). It is cosmetic:
  systemd does not restart a unit that was stopped on request, `gpu-mode llm` and
  the swap both start it normally, and the next `/v1/status` is `loaded:true`.
  Do not "repair" it with `systemctl reset-failed` mid-swap.
* **The engine writes `expert-profile.bin` into the pack directory** on first
  real use (root-owned if serve ran as root). That is its learned expert ranking
  — keep it, it is what makes the second load quicker. It is not part of the
  pack the indexer produced; deleting it only costs a re-learn.

## Removing it

Disable the import in `hosts/zen3-nixos/ai/default.nix` (or just the
`swapEngines` entry) and rebuild; `gpu-mode`'s lease list is derived from
`ai.strataEngineUnits`, so it drops out of the lease at the same time. The disk
is independent: unmount, `wipefs`, and the lane's `ConditionPathExists` does the
rest. Nothing else on the host depends on any of this.
