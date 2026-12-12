# Qwen4-35B-A3B — the deep dive, and our `strata-qwen4-35b-a3b` lane

Research + deploy notes for running **Qwen4-35B-A3B** on zen3-nixos
(Radeon AI PRO R9700, 32 GiB, gfx1201). Written 2026-12-04, one day after the
weights went public.

## What the model actually is

Alibaba's Qwen team released **Qwen4-35B-A3B** on **2026-12-03** (HF public
Dec 3 Pacific / Dec 4 UTC, Apache-2.0, ModelScope mirror same day) — the
first mid-size open-weight tier of the Qwen4 series and the first public
model on the **`qwen4exp`** architecture at the **`q4_lite`** shape. It is
the small sibling of Qwen3.8-Flash-Next, i.e. *our* `qwen4exp` family:
the published GGUFs carry `general.architecture = "qwen4exp"` and the same
`qwen4exp.*` metadata keys Strata's Flash-Next engine already reads.

Headline specs (HF model card):

| | |
| --- | --- |
| Parameters | 35B main + **20.5B PLE** (per-layer n-gram "engram" embeddings) + 2B MTP ≈ 56B total; **~3.8B active** per token |
| Layers | 40 trunk: **10 × (3 × (Gated DeltaNet → MoE) → 1 × (Qwen Sparse Attention → MoE))** |
| Gated DeltaNet | linear attention, 32 V / 16 QK heads, head dim 128, fixed-size state |
| Qwen Sparse Attention | 16 Q / **2 KV** heads, head dim 256, RoPE dim 64; an MQA **indexer** (4 Q + 1 shared K, dim 128) groups tokens 4-at-a-time and selects **≤512 groups = 2,048 tokens** per query (+≤3 tail tokens) |
| MoE | **256 routed experts, top-8 + 1 shared**, expert intermediate 512 |
| Residuals | **hyper-connections**: 4 branches, bottleneck rank 256, per-branch learned gates |
| PLE / Engram | 10M bigram+trigram table at layer 2; each token reads **16 rows** (8 for the last 2 tokens + 8 for the last 3) |
| MTP | 1 layer, trained multi-step — a real drafter, in every quant file |
| Context | **1,048,576 native** |
| Modalities | text + **image + video** (vision encoder; mmproj 903 MB) |
| Sampling (Unsloth/official) | temp **1.0**, top-p 0.95, top-k 20, min-p 0; `reasoning_effort` ∈ xhigh / high (default) / low / off — the template **raises on anything else, medium included** |

Why it matters on our card: the QSA layers keep only **2 KV heads**, so the
KV cache is tiny (the PR's full-1M run pinned **3.09 GiB** of K/V in int8),
and the 20B engram lives *outside* the hot path (shard 2, `--ple-gguf`,
read sparsely). That is the arithmetic that makes a 35B-class agentic model
decode at 60–150 tok/s on a single 32 GiB consumer card.

## What everyone is doing to run it (the 48-hour landscape)

### llama.cpp mainline (the baseline)

- **ggml-org/llama.cpp#33626 merged 2026-12-03** (b12973): no new model file —
  `Qwen4MoeForConditionalGeneration` maps onto the **existing `qwen4exp`
  converter** (`src/models/qwen4exp.cpp` adds `case 40: type = LLM_TYPE_35B_A3B`
  + a dense-FFN branch). `tokenizer.ggml.pre = qwen4` reuses
  `LLAMA_VOCAB_PRE_TYPE_QWEN35` with `ignore_merges = true`.
- The official run recipe (Unsloth docs):
  `--load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU` — shard 2
  (~11.5–21.8 GB of n-gram table, depending on quant) stays on CPU/SSD while
  everything else is GPU-resident. `--ple <engram file>` variants swap in a
  standalone Q8_0 table.
- ggml-org quant table (size / **resident RAM**): BF16 111.1/70.1 GB,
  Q8_0 59.4/37.6, Q6_K 51.0/29.2, **Q4_K_M 36.0/21.9** — `hc_*`,
  `ssm_beta`, `ssm_alpha`, `ple_conv1d` stay BF16 in all of them.
  `mtp-*.gguf` drafter 3.76 GB, mmproj-BF16 903 MB.

### Unsloth Dynamic v3.1 quants (the files we run)

`unsloth/Qwen4-35B-A3B-GGUF` (we pin revision `85a51187d937`): every UD quant
is **two shards** — shard 1 is the trunk, **shard 2 is the engram table and
is byte-identical across all UD quants** (LFS oid `419b9385…`, exactly the
Flash-Next shard-2 trick). Range: UD-IQ1_S 20.8 GB → **UD-Q4_K_XL 35.6 GB
(24.7 + 11.5)** → UD-Q8_K_XL 60.6 GB; `MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf`
2.0 GB; `engram/…-{BF16,Q8_0,Q5_1,IQ4_NL}.gguf_file` standalone tables for
the llama.cpp `-ot` path; `mmproj-{F32,F16,BF16}.gguf`. Their claim: 4-bit
scores 95.0 % on Unsloth's accuracy suite vs 95.3 % BF16; MTP is built into
every quant and works with any of them.

### Strata upstream (our stack) — the zero-day PR stack

- **#7773** filed within minutes of the HF upload; **#7774**
  (`saatvik-viniak:qwen4-35b-a3b`) is the working intake **this lane ships**:
  `-DSTRATA_GEOMETRY=q4_lite` (the shape already existed in
  `geometries/q4_lite.hpp`), the 41-block `nextn_predict_layers` guard fix,
  `tools/qwen4_split_gguf.py` (merged → split tensors + 40-block trunk view,
  byte-exact row slices), the `qwen4` pre-tokenizer, `qsa_pattn` compiled for
  G=8 (was pinned to 12), and `tools/mtp_qwen4_rt.py` (converts the
  published 41-block `nextn.hc_*` sidecar into the existing `core/mtp.cpp`
  runtime: eh_proj → fc_embedding/fc_hidden, hc down+inject split,
  hc_head → mixer). Measured on 3× V100-16GB: **100.6–104.3 tok/s chat
  decode, 2,550–2,626 tok/s @4K, 4,490–4,756 @16K, 1,035,830-token prompt
  answered its needle at 2,883 tok/s read, 3.09 GiB pinned K/V at the full
  1M**; MTP sidecar **40.3 % acceptance at --spec 4, +15 % chat / +27 %
  agent**. Multi-slot: 8 streams × 262K = 2M total KV on 48 GiB.
- The follow-ups (**#7782** serve: Qwen4 compact `<think>` template +
  `reasoning_effort`/`enable_thinking` normalization + XML `<tool_call>` +
  `pre = "qwen4"` mapping; **#7783** `make_profile.py --n-layer`; **#7784**
  intake geometry checks) are landing on main around the same base — our pin
  (781d7d55, the v0.2.25 tree) carries what the run line needs.
- **`zacharyblasczyk/Strata` fork stack** (independent, off the same
  `781d7d55a`): Unsloth UD-Q4_K_XL + mtp-Q8_0 on **one RTX 5090 32 GiB** —
  **all 10,240 experts resident in VRAM at 131K FP16 KV**, 344.5 tok/s
  decode over HTTP (368.9 direct greedy, medians 293/294 with MTP vs 232.9
  raw), **8,464 tok/s prefill @32K**. His `qwen4-native-gguf` branch
  (zero-copy merged-GGUF reading, skipping the ~23 GB trunk-view copy) is
  the obvious future rebase — held on the fork until #7774/#7779 settle.
- Community: RTX 4090 + UD-IQ3_XXS reports (#7778); ~70 tok/s UD-IQ4_NL on a
  4070 Super + DDR4 (≈7× Flash-Next's tok/s at similar bpw — the 35B shape
  is just much cheaper to read).
- **Not supporting it yet**: PolyStrata `v0.2.20-poly.9` refuses
  (`is a 'qwen4exp' model, which this engine does not run`); the older
  Maxritz/Strata-rocm port parked `qwen4exp` 35B ("loads but hangs prefill;
  ple_block is compiled for the 2560 shape" — upstream's q4_lite geometry
  is the fix, another reason our lane builds from the PR, not that fork).

### The fork to watch for *our exact card*: `qwen4-vk`

`harsha-gouru/qwen4-vk` (MIT) is a **from-scratch pure-Vulkan (zero ROCm)
engine measured on an R9700 gfx1201** — the same 32 GiB card, i.e. a direct
A/B candidate for a future lane:

| Engine (262,144 ctx, R9700) | VRAM | Cold load | code decode | 16K prefill / decode |
| --- | ---: | ---: | ---: | ---: |
| qwen4-vk NVFP4 MoE + FP8 dense + **DFlash2 K=4** | **26.52 GiB** | 2.71 s | **173.9 tok/s** (at `5300c0d`; 130.1 B=1 without drafting; `27a2d0dd` read 147.4) | 1,469 / 96.4 |
| qwen4-vk same + MTP K=3 | 26.98 GiB | 5.19 s | 98.4 | 1,475 / 88.7 |
| llama.cpp Vulkan Q4_K_M + MTP K=3 | 30.97 GiB | 6.77 s | 84.7 | 1,619 / 96.6 |
| llama.cpp Vulkan Q4_K_M | 29.33 GiB | 5.38 s | 85.4 | 3,784 / 83.2 |

The tricks: pack only the **routed MoE experts to NVFP4** (group 16,
E2M1 + E4M3 scales = 16.88 GiB — pure FP8 experts alone are 30 GiB, which
overflows the card before KV), large dense + lm_head per-row FP8, Engram +
codebooks **CPU-mmap'd**, and a hand-written grouped Wave64
`moe_nvfp4_batch` shader that halves B=8 verify time (14.27 → 7.17 ms) —
plus a from-scratch DFlash2 (all 5 causal layers incl. the dynamic 2-tap
grouped conv). It claims **200/200 lossless greedy parity** and 100 %
needle recall at 5.6k/16k QSA. It packs official `Qwen/Qwen4-35B-A3B-FP8` +
`RadixArk/Qwen4-35B-A3B-Dflash2` safetensors locally in ~60 s (no GGUF).
If DFlash2-on-Qwen4 is the priority on this card, this is the lane — and
**we run it since 2026-12-04**: `qwen4-vk.service` on `:8102` (see *Our
lanes* below). Our Strata lane runs MTP instead because drafting.py's
`_SUPPORTED_NAME` is still Qwen3.8-only (the PR's `"family": "qwen4"`
custom-pack DFlash2 route is documented but not wired).

### Measured on our GPU with stock llama.cpp (ROCm)

r/LocalLLM, Fedora 45 + ROCm 7.2.2, R9700 32 GB, UD-Q4_K_M + **Q8_0 Engram +
Q8_0 MTP**, all 42 layers GPU-offloaded:

| Context | Prefill | Decode | Peak VRAM |
| --- | ---: | ---: | ---: |
| 8K | 2,822 | 61.2 | 22.51 GiB |
| 32K | 2,360 | 55.3 | 23.08 GiB |
| 128K | 1,766 | 46.3 | 25.50 GiB |
| 262K | 1,279 | 37.1 | 28.75 GiB |

MTP depth 2: **+42 % decode on prose, +63 % on code**, 8–12 % end-to-end;
tools/thinking pass with and without. Caveats carried from the same threads:
greedy outputs differ between baseline and MTP (upstream still
investigating), a dual-W6800 ROCm run got only 42 tok/s at 120K (suspected
ROCm/Vulkan kernel gaps), the Qwen3.5/3.6-era gfx1201 ROCm notes (multi-slot
memory-access faults → `-np 1`; Vulkan's `pp2048 < pp512` anomaly) are the
stability context for this card family.

## Our lanes: two ways to run it, and which one is fastest

Since 2026-12-04 this box runs **both** engines, sharing the R9700 lease.
Since 2026-12-11 **both are selectable by name on `:8080`**: the shim learned a
third readiness dialect (`kind = "vk"` — `/health` answering is loaded, and the
drain rule counts the shim's own proxied streams because that engine reports no
in-flight count), so opencode's `auto-context` plugin sees `qwen4-35b-a3b` in
the picker with nothing hardcoded per client. Measured swaps on this box:
`qwen4-35b-a3b` ⇄ flash-next v31 in **14 s** and back in **40 s**.

| Lane | Engine | Endpoint | Measured ceiling (upstream, this card) |
| --- | --- | --- | --- |
| **`qwen4-vk` — the max-speed lane** | `harsha-gouru/qwen4-vk` (Vulkan 1.3, NVFP4 MoE + FP8 dense, DFlash2 K=4) | name `qwen4-35b-a3b` on `:8080`; also `127.0.0.1:8102`, `http://192.168.49.50/qwen4-vk/`, `https://qwen4-vk.ai.chrisdell.info` | **173.9 tok/s decode** (upstream at `5300c0d`; 130.1 without drafting), 26.52 GiB, 2.71 s cold load |
| `strata-qwen4-35b-a3b` — the :8080 swap lane | official Strata v0.2.29 (`q4_lite`, engine 0.1.77, MTP `--spec 4`) | name `qwen4-35b-a3b-ud-q4_k_xl` on `:8080` | **135–143 tok/s measured on our card** (2026-12-11, engine journal, 400-token greedy runs) |

### The max-speed lane: `qwen4-vk.service` (:8102)

`hosts/zen3-nixos/ai/qwen4-vk.nix` + `./qwen4-vk-package.nix` build the
from-scratch C++17 + Vulkan 1.3 engine (`make all` → 42 SPIR-V pipes + the
`qwen4_vk` binary; g++ + `glslc` + `vulkan-loader`, **no ROCm, no GGUF**) at
the pinned main commit `5300c0d` (Dec 5; the Dec-4 pin `27a2d0dd` was the
first benchmark). The Dec-5 commits are pure kernel wins on this card —
4-wave `gdn_step` (4.4×) + 4-wave `hc_post_norm` → 130.1/173.9, `s_lut2`
nibble-pair LUTs in the MoE shaders, a double-buffered record-ahead B=1
command buffer, GDN/PLE state checkpoints, and correctness fixes (MTP H/32,
readback barriers, draft-KV validity) — plus `d43a8fc`, an FP8 E4M3 QSA KV
cache that upstream says fits 512K on 32 GB. Run line = the upstream
benchmark's exact configuration, and the **max speed is the default**: the
binary's `--spec-k` defaults to **4**, and `--spec-type auto` picks DFlash2
over MTP whenever `dflash2_meta.json` sits in the model dir — so
`systemctl start qwen4-vk` gives the 173.9 tok/s DFlash2 K=4 path with no
flags:

- **Memory** (the fork's own budget table, `ctx=262144`): routed MoE NVFP4
  (group-16 E2M1 + E4M3 scales) 16.88 GiB + per-row FP8 dense/lm_head 2.21 +
  lossless **FP16** 256K KV 5.42 + DFlash2 drafter 0.77 = **26.52 / 31.86
  GiB** — the 20.5 GiB Engram + embed + DFlash2 codebooks are CPU-mmap'd at
  **0 GiB VRAM**. Pure FP8 experts alone are 33.5 GiB and would overflow the
  card before KV — the NVFP4 packing of *only* the routed experts is what
  fits 256K lossless FP16 KV on 32 GiB.
- **Why it took a third dialect to be a :8080 swap entry**: `server.py`
  implements the r9700-model-hub contract (`/health`, `/v1/models`,
  `/v1/chat/completions`, `/v1/completions`, `/slots/0` KV save/restore at
  0.07 s) — no `/v1/status loaded:true`, which is what `./strata-swap.py` polls
  before it forwards a swap. Since 2026-12-11 the shim knows `kind = "vk"`:
  an answering `/health` **is** loaded (server.py opens its HTTP side only
  after the engine subprocess prints `READY`), and because that engine reports
  no in-flight count anywhere (one subprocess, one lock), the drain rule uses
  the shim's own per-port proxy count. So `qwen4-35b-a3b` is selectable on
  :8080 by name exactly like the Strata lanes, and its `--max-ctx` is
  synthesized into `meta.n_ctx` for clients that read it (opencode's
  auto-context plugin).
- **Lease**: joining `ai.swapEngines` puts the unit in `ai.strataEngineUnits`
  (strata.nix builds that list as primary + partners + swapEngines), so
  `gpu-mode sd|game|off` stops it; `ExecStartPre` stops `sd-server` the same
  way Strata's `before_load` hook does. The unit has no `wantedBy`, plus
  `ConditionPathExists` on the pack's `meta.json` so an unpacked host stays
  cleanly inactive. The `MESA_VK_DEVICE_SELECT=1002:7551!`
  + `XDG_DATA_DIRS=/run/opengl-driver/share` pair is the standard R9700 pin
  (otherwise the console iGPU sorts first as Vulkan0).
- **Data** (`/models-nvme/qwen4-vk/`): `scripts/fetch-qwen4-vk.sh` pins
  size + LFS sha256 for all **33** `Qwen/Qwen4-35B-A3B-FP8` safetensors
  shards (~57 GB source), `model.safetensors.index.json`, `config.json`,
  `generation_config.json`, `encoding_qwen4.py`, `tokenizer-compat/*` and
  `RadixArk/Qwen4-35B-A3B-Dflash2` (`config.json` + 790 MB `model.safetensors`).
  `scripts/pack-qwen4-vk.sh` runs the four upstream steps (`.#qwen4-vk-python`
  = torch/safetensors/numpy/huggingface-hub/tokenizers): `pack_weights.py`
  (NVFP4 MoE + BF16 dense/engram/embed) → `repack_dense_fp8.py` (per-row FP8
  dense) → `pack_mtp.py` (the official 1-layer MTP head) → `pack_dflash2.py`
  (per-row FP8 projections + CPU-mmap selector codebooks) → `models/qwen4-nvfp4-bf16/`.
  The two upstream scripts without argparse hardcode `/home/sri/...`; the
  derivation `postPatch`es them to read `$QWEN4_VK_MODELS`.
- **Sampling defaults** match the card's recipe (`temp 0.0` greedy by
  default, `top_p 0.95`, `top_k 20`), and the server parses the official
  `encoding_qwen4.py` chat template (`reasoning_effort`, XML `<tool_call>`
  → normalized `tool_calls` deltas, `reasoning_content` split).

### The :8080 swap lane: `strata-qwen4-35b-a3b` (:8101)

- **Engine**: `hosts/zen3-nixos/ai/strata-q4-package.nix` — **official tag
  v0.2.29** (`3f72fa2`), rebased 2026-12-11 from the PR #7774 head
  `ac85058cad20` (v0.2.25 tree, engine 0.1.73). Built
  `-DSTRATA_GEOMETRY=q4_lite -DSTRATA_NATIVE_EXPERTS=ON`, HIP/gfx1201, with
  our int8-KV fp16-overflow clamps re-anchored (upstream now branches the KV
  scale divisor on `--kv fp8` but still never saturates the fp16 scale) and
  the serve retryable-guard carried verbatim. `nix build .#strata-q4`.
- **Data** (`/models-nvme`, since `/home` is 99 % full):
  `scripts/fetch-strata-qwen4-35b-a3b.sh` defaults to `REV=HEAD` with size +
  LFS sha256 as the integrity gate: `UD-Q4_K_XL` shard 1 (24.7 GB), shard 2
  (11.5 GB IQ4_NL engram) and the `mtp-Q8_0` sidecar (2.0 GB — re-pinned
  2026-12-11 after Qwen republished the draft layer on 2026-12-07; same size,
  new bytes, +7–10 % decode per upstream's R9700 table. **Caution:** a
  re-pinned same-size file defeats `wget -c` resume — move the old file aside
  before re-fetching).
  `scripts/repack-strata-qwen4-35b-a3b.sh` produces the four artifacts the
  run line reads, in order: **trunk view** (`qwen4_split_gguf.py`,
  ~23 GB, merged tensors split + blk.40 dropped), **pack** (`iq_pack.py
  --compat-bf16`), **profile** (`make_profile.py --no-base --n-layer 40
  --n-expert 256` — NOT the 48×512 Flash-Next file), **MTP runtime**
  (`mtp_qwen4_rt.py` from the sidecar — NOT the shared 48-layer
  `/home/cjdell/Strata/mtp/rt`).
- **Run line** (`models.qwen4-35b-a3b` in `./strata.nix`, the PR's measured
  line): `--pack … --native trunk40 --native-dense-gguf trunk40 --ple-gguf
  shard2 --expert-profile 40x256 --expert-cache auto --prefill auto --spec 4
  --spec-min-p 0.5 --mtp <q4 rt> --max-context 262144 --kv int8
  --kv-resident 32768 --conversation-cache-* --vram-reserve-mib 512`.
  `--native-dense-gguf` is load-bearing (without it the engine adds the
  `--ple-gguf` file to the dense list and refuses duplicate tensors).
- **Swap**: name `qwen4-35b-a3b-ud-q4_k_xl` on `:8080` (like every lane;
  `vram_min_mib` 30,000 — expert-cache auto wants the whole card). No
  `wantedBy`; `gpu-mode sd|game|off` stops it automatically via
  `ai.strataEngineUnits`. `dflash2 = false` → the literal `--spec 4 --mtp`
  run (the PR's +15 %/+27 % numbers).
- **Context 262144 first**: the PR proves 1M lives at `--kv int8
  --kv-resident 20480` (3.09 GiB pinned, no rope flags — the trained window
  IS 1M), so raising the entry's `context` is a one-line follow-up.
- **Vision**: ON since 2026-12-05 (`vision = true` + the lane's own
  `mmproj-BF16.gguf`, 903 MB — `--extra mmproj` in the fetch script, or the
  unit's ConditionPathExists fails it inactive). The Qwen4 mmproj is the same
  qwen4exp ViT family as Flash-Next's, so pictures come through the main
  lane's `strata-vision` via `visionPackage` — no third encoder build;
  `gpu = false` (CPU reader) keeps the expert cache untouched.

## Watching the lanes: what measures what

- **`GET :8080/swap/metrics`** (JSON) and **`/swap/metrics/prometheus`** — the
  shim's own counters, per lane: requests/errors, wall seconds, tokens in/out,
  first-token latency, inflight, swap count + last swap duration, and free VRAM
  from amd-smi (cached 10 s). Cumulative since the shim started. The shim is the
  right place for this: it is already in the path of every request to every
  engine, so one implementation covers the strata, llama and vk lanes. Note
  `tok_per_s` here is tokens_out / wall seconds *including prefill*, so it sits
  below an engine's decode-only figure by design.
- **`prefill_tok_s_approx`** (same two endpoints) is `tokens_in / first_token_seconds`
  — everything before the first token *is* the prefill, so this is the rate the
  caller actually experiences, prefix caches included. Two things it is not: a
  clean engine-side number (it carries framing and queueing), and a *cold* rate
  (a turn that reuses a cached prefix scores high). Use it to compare lanes at
  the same context, not to benchmark an engine.
- **qwen4-vk's own `timings` block** rides on every response: `prompt_per_second`,
  `predicted_per_second`, `cached_tokens` — plus `draft_n` / `draft_n_accepted`
  (the DFlash2 acceptance ratio) **only on non-streaming responses**: the SSE
  end-chunk carries the first three but not the draft counters. So the shim's
  `draft_*` numbers accumulate from non-stream calls only.
- **`POST :8102/v1/lab/profile`** `{"prompt":"...","steps":8}` — per-kernel
  profile of the decode loop: GPU µs/token vs wall, the breakdown
  (`moe_nvfp4_sh` 23.7 %, `gdn_projs` 19.7 %, `hc_mix` 17.9 %, `lm_head_argmax`
  13.1 %, `qsa_all` 9.0 % …) and the memory roofline (measured 468 of 640 GB/s,
  73 %). The engine's fastest lever is whichever op dominates that table.
- **gpu-panel** (`http://192.168.49.50/gpu/`, `gpu.ai.chrisdell.info`) — live
  VRAM/power/temperature/clock telemetry straight from sysfs, plus the fan and
  power-cap controls.
- **Grafana/Prometheus** on N100-NAS: the `zen3-llm` scrape job points at
  `192.168.49.50/swap/metrics/prometheus` every 15 s
  (`hosts/N100-NAS/monitoring.nix`).

⚠️ `bench_vs_llamacpp.py` ships in the qwen4-vk package but hardcodes
`/sys/class/drm/card1` for VRAM. On this box **card0 is the R9700** (the 5950X
CPU swap re-enumerated the bus) and card1 is a 4 GiB card, so its VRAM column is
nonsense here — and it spawns llama.cpp, which this host does not have.

## Thinking loops: the two caps (diagnosed 2026-12-11, deployed 2026-12-12)

Both Qwen4 lanes became unusable for agent work in the same way: a turn reasons
for minutes and then either runs out of tokens with no answer, or answers in
prose without calling a tool. Evidence, and the two fixes.

**What the loop is not.** It is not verbatim repetition. The heaviest turns in
the opencode session DB on these lanes (52,018 and 47,972 characters of
reasoning in single turns) have a **40-word-window repeat ratio of 0.000** — no
window ever reappears. What repeats is the *decision*: "let me / actually /
wait / no," 5-8 times per 1,000 characters. That is why upstream's
`reasoning_loop_recovery` (#728) is no help here: its detector
`reasoning_repeat_coverage` scores these blocks at 0.000-0.148 against a
`LOOP_COVERAGE = 0.25` threshold, so it never fires. Enabling it is harmless
but inert on this failure mode.

**Strata lane (`strata-qwen4-35b-a3b`).** serve has a native cap:
`reasoning_budget_tokens` in the run config (a request can override it; 0 turns
it off). Without it the only bound is serve's #123 `answer_room` rule —
`budget = max_tokens - min(max(ANSWER_RESERVE_MIN, max_tokens/4), max_tokens/2)`
= **24000 tokens** for the 32000-token requests the harnesses send — and that
ceiling is hit in practice: the unit's journal logged turns of 23,903 / 23,963 /
15,550 thinking tokens (250 s / 236 s / 171 s wall), and it says plainly

```
[strata] the reply reached max tokens while still thinking, so it has no answer:
         a thinking budget (reasoning_budget_tokens, in the request or in
         strata-<model>.json for every request) leaves room to answer
```

`thinkingBudget = 8000` on the model entry flows through `finalize` into the
lane's serve config; the engine confirms it at start with
`[strata] thinking budget: 8000 tokens (reasoning_budget_tokens; a request can
set its own)`. When the cap is reached serve closes the think block the way the
model would (a wrap-up, then `</think>`) and keeps generating from the prefix it
already holds. At ~85 tok/s thinking, 8000 tokens is ~90 s of real reasoning.
**Revert:** delete the `thinkingBudget = 8000;` line.

**`qwen4-vk` lane.** This engine has *no* thinking concept at all:
`max_new_tokens` bounds the whole turn, so a turn that keeps reasoning simply
never reaches the answer. The patch in `qwen4-vk-package.nix` adds it in the
serve layer: the first engine pass is cut at `QWEN4_VK_THINKING_BUDGET` tokens
(8000 in the unit's Environment), the model's own `</think>` is written into the
token stream, and a **second pass** runs with the prompt = original prompt +
everything generated + that close tag. That prompt is the engine's live state
plus one token, so `restore_best_checkpoint`'s "live state is already an exact
prefix" fast path (`qwen4_vk.cpp:1262`) makes it nearly free — no re-prefill,
no second HTTP turn for the client. It applies only when the generation prompt is
pre-opened inside `<think>` (thinking on); with thinking off there is nothing to
close, and injecting `</think>` would land in the middle of the answer.
**Revert:** `QWEN4_VK_THINKING_BUDGET=0` in `qwen4-vk.nix` restores upstream's
single uncapped pass.

Two things this patch deliberately does *not* do:

- It does not change sampling. The serve layer defaults to greedy
  (`temperature = 0.0`) while Qwen4's own thinking sampling is 1.0 / top_p 0.95 /
  top_k 20 (the same map Strata's `qwen4_dialect.SAMPLING_THINKING` uses). Greedy
  is off-spec, but it is **not** the loop driver: on the same agent history greedy
  produced 1,813 tokens with 446 reasoning characters and temp 1.0 produced 1,085
  with 3,639. Sampling changes the turn, not the ballooning.
- It does not touch `reasoning_effort` (the vk serve layer's default is "high").

⚠️ **Open item.** While probing on 2026-12-11 the vk *engine process* died
mid-generation (1,813 tokens streamed, then EOF on its stdout) on a tools-bearing
prompt. That is upstream of the patch — any serve layer reading that pipe gets
EOF. The patched wrapper now backfills the meta keys (`prefill_ms`, `gen_tps`,
`draft_n`, ...) so the serve layer answers instead of raising `KeyError` and
killing the request; whether the death itself is drafting-related is still
unproven, and the repro driver is `/tmp/opencode/vk-engine-crash.py`.

**Watching it.** The shim counts, per lane, `reasoning_chars` (summed over the
`"reasoning_content"` deltas of every proxied turn), `reasoning_chars_max` (the
worst single turn since the shim started — the number that trends down when a
cap is in force), and `turns_no_tool_call` (requests that DECLARED tools and
answered with prose: the turn that stalls an agent). All three are on
`/swap/metrics` and in the Prometheus text, and panels 10-12 of
`docs/grafana-zen3-llm-dashboard.json` plot them.

## Prefill: the `qwen4-vk` lane is 4× slower, and it is the engine (measured 2026-12-11)

The decode headline (173.9 tok/s upstream, ~115 here) is real, but prefill is
where this fork is far behind. Warm one lane, run every length on it, then swap
once and repeat — no swap cost inside a block:

| ctx | vk prefill (tok/s) | vk decode | Strata prefill | Strata decode | vk wall | Strata wall |
| --- | --- | --- | --- | --- | --- | --- |
| 7.7K | 1174 | 114.6 | 5297 | 84.2 | 8.6 s | 3.9 s |
| 30.7K | 1307 | 110.7 | 5264 | 70.8 | 25.3 s | 8.1 s |
| 61.4K | 2039\* | 106.5 | 5435 | 63.5 | 32.1 s | 15.0 s |
| 122.7K | 1889\* | 100.4 | 5131\* | 67.0 | 131.5 s | 42.7 s |
| 134.2K (direct `:8101`) | — | — | 5003 (30684 reused) | 64.9 | — | 22.7 s |

\* inflated: both engines reuse a cached prefix, so the headline rate is
`prompt_tokens / prefill_seconds` over a prompt that was partly free. The
**cold, new-token** rate is what matters: **vk 1.05–1.3K tok/s, Strata
5.0–5.4K tok/s**, flat with context length on both sides.

So the crossover is arithmetic, not taste. With vk at (P,D) = (1200,115) and
Strata at (5300,85), the vk lane wins only when

```
n/P_v + g/D_v < n/P_s + g/D_s   →   g/n > 0.21
```

i.e. **the answer must be longer than ~21 % of the prompt**. A 2K-prompt chat
turn that generates 500 tokens: yes, vk. An agent turn at 60K context that emits
500 tokens (g/n = 0.008): no — Strata is ~2× faster end to end, and the gap
widens with context. Name `qwen4-35b-a3b-ud-q4_k_xl` for long-context work;
name `qwen4-35b-a3b` for short-prompt, long-answer interactive use.

**Why it is slow — not bandwidth.** During a 57.5K-token prefill the card reads
`GFX 96–100 %` and `MEM 9–12 %` (amd-smi, sampled every 2 s): the CUs are
occupied, the memory bus is nearly idle, so prefill is serialized, not
roofline-limited. The structural facts, straight from `qwen4_vk.cpp` at
`5300c0d`:

- `static constexpr uint32_t MAX_BATCH = 256` — a prefill is a chain of
  256-token `forward_batch` calls; every scratch buffer is sized to it.
- 30 of the 40 layers are GDN (linear attention). `gdn_step.spv` dispatches
  `gdn_nv * (gdn_dv/64)` = 64 workgroups × 4 waves and the kernel body is
  `for (uint t = 0; t < pc.B; ++t) { … }` — a **serial fp32 recurrence over the
  batch** with no tensor cores. A delta-rule state update is inherently
  sequential in t; parallelising it needs a chunked/associative-scan rewrite.
- MoE: 256 experts, top-8 → at B=256 each expert sees ~8 tokens, which the
  engine handles with the matvec shaders (`moe_nvfp4_matvec.spv`,
  `matvec_fp8.spv`) rather than GEMMs. Decode-shaped kernels are used for
  prefill.
- DFlash2 in vk is gated by `prompt.size() <= df_W` (2048), so spec decoding
  never engages for long-context traffic — `draft=0/0` beyond 2048 tokens. Its
  decode is still ~100–115 tok/s there, i.e. the decode advantage survives
  without drafting.
- `/v1/lab/profile` profiles **decode** steps only (the prefill loop runs
  before `prof_active` is set), so there is no per-kernel prefill breakdown to
  chase from the endpoint.

**It is upstream's state of the art, not our configuration.** The fork's own
README benchmarks 1332 tok/s prefill at 5.6K and 1441 at 16K on this card — we
measure 1174 at 7.7K and 1307 at 30.7K. Every commit in its optimization ladder
(`4.4×` on `gdn_step`, `s_lut2` LUTs, the double-buffered B=1 command buffer) is
decode work; no open issue touches prefill. The fastest prefill ever measured on
this card is HRX Loom's 5.3–6.2K tok/s (see the watchlist), and stock
llama.cpp Vulkan does 3.7–3.8K. If prefill ever becomes the bottleneck here, the
fix is a chunked GDN prefill or a different engine, not a flag.

### One root cause, two symptoms: the batch dimension does not parallelise

`forward_batch(B)` costs roughly `B × forward_batch(1)`. Two independent
measurements pin this:

- **Prefill** gets only ~10× over single-token decode (1200 vs 117 tok/s) at
  B=256, not the ~100×+ a tensor-core GEMM pass would. The batch buys weight
  reuse in cache, not parallelism: 30 of 40 layers run `gdn_step`'s
  `for (uint t = 0; t < pc.B; ++t)` scalar recurrence, and the MoE path uses the
  `*_matvec` shaders because each of 256 experts only sees ~8 tokens.
- **DFlash2 spec decoding is therefore a net loss on this card.** The drafter
  engages when `prompt.size() <= df_W` (2048), so it is *on* for short-prompt
  traffic and off beyond it — and the measured decode rate flips:

  | prompt | drafting | acceptance | decode tok/s |
  | --- | --- | --- | --- |
  | 1906 (natural doc) | K=4 on | 236/655 (36 %) | **67.1** |
  | 1852 (filler) | K=4 on | 201/790 (25 %) | **56.2** |
  | 2230 (natural doc) | off | 0/0 | **117.1** |
  | 3300 (natural doc) | off | 0/0 | **117.8** |

  400 tokens at 655 draft attempts = 164 steps, each verifying 5 tokens. If each
  forward costs what a single token costs, that is 820 forwards for 400 tokens =
  2.05 forwards/token → 117/2.05 = 57 tok/s, which is what we measure. Upstream's
  130.1 → 173.9 tok/s DFlash2 headline needs acceptance far above the ~30 % this
  pack achieves here.
- The knob is unreachable per request: `server.py`'s generate payload never
  carries `spec_k`, so only the binary's `--spec-k` (default 4) applies —
  passing `"spec_k": 0` in the request body does nothing. Making `--spec-k 0`
  the unit default (postPatch `server.py`'s `cmd` list, or set it in the
  derivation) is the one-line lever, and it would raise short-prompt decode from
  ~67 to ~117 tok/s. Measure again before trusting it: the engram/PLE reads at
  B=1 are what put decode at 73 % of the memory roofline, so the crossover for
  drafting is purely a function of acceptance.

## Follow-ups / known unknowns

- **Rebase done 2026-12-11**: `strata-q4-package.nix` now points at official
  tag v0.2.29. `qwen4-vk` is pinned to `5300c0d` (Dec 5) — both repos move
  daily; re-bump pins and re-measure before trusting.
- **Watchlist (verified 2026-12-11, nothing deployed)**:
  - **Niko1221/Strata #9165/#9169** — open PRs adding Linux gfx12
    `STRATA_ROUTE_WIN`/`STRATA_Q8_PACKED` + a 9-switch `parallel_stack_table`
    batch stack (+12–18 % solo, +39–49 % at c=6) and DFlash2 gfx12 defaults
    (`--draft-cap 4 --draft-conf 0.10`, +40–65 % bit-exact). CyberZenSec's
    `Qwen4-35B-A3B-Strata-1x-R9700` recipe runs them on main@7db50583b
    (engine 0.1.78): 6×128K all-VRAM, 228 tok/s aggregate @ c=6, 4,216 tok/s
    prefill @ 120.5K, 10,240/10,240 experts resident. Golden rule: **never
    trade GPU experts for hot KV** (expert spill collapsed solo decode
    159.6 → 102.9). They also report `--draft mtp` page-faulting on gfx1201
    in that build — contradicts our official-0.1.77 run, which is fine.
  - **HRX Loom** (`ROCm/hrx-system`, `hrx-loom[hf]==0.3.0`, AMD official):
    R9700 card measured 149–164 tok/s decode and **5.3–6.2K tok/s prefill**
    (+89–140 % vs best llama.cpp) — the fastest prefill seen on this card.
    Greedy-first engine, 262K/request on 32 GB; open gfx1201 issues #3624
    (elastic pool backing) and #3627 (MTP hangs). Candidate for a future
    prefill-heavy lane; packaging a PyPI wheel + native libs is real work.
  - **llama.cpp RDNA kernel picks**: `stbraune/llama.cpp-qwen4-gfx1100` has
    RDNA sparse-tile FA for top-k masks (mainline GCN-only), row-wise K/V
    dequant (`dequantize_rows_f16`, biggest depth win), and qwen4exp graph
    fusions — +38–70 % decode at 100–200K on gfx1100; several look portable
    to gfx1201. Mainline follow-ups #33702 (MTP eh_proj single matmul) and
    #33778 (MTP norm over full hc width) ≈ +2 % decode.
  - **stew675/llama-cpp-rdna-boosts** r420+: claims ~145 t/s single-stream /
    2 slots × 262K + vision on one R9700. Recipes worth stealing even for
    stock llama.cpp: `--spec-draft-mtp-vocab 65536`, MTP n-max 2 (adaptive
    hurts), `--lazy-mode mlock` (PLE in page cache), `--fit off` with host
    experts, q8_0 KV. Known bug: `-sm tensor` + MTP corrupts multi-GPU
    output; workaround `LLAMA_FUSED_HC_MIX=0`.
  - **Unsloth repo now ships DFlash drafts** (`MTP/dflash-Qwen4-35B-A3B-Q4_K_M/Q8_0.gguf`)
    for llama.cpp — not read by our Strata lane (MTP sidecar only) or
    qwen4-vk (RadixArk safetensors pack).
  - **GSQ-RCO packs** (ISTA-DASLab, 13.4–16.6 GB IQ2_S/IQ3_XXS/IQ3_S):
    upstream's R9700 table puts them at 143–163 tok/s with the new MTP — the
    small-pack option if the UD-Q4_K_XL set ever needs trimming.
- **DFlash2 on the Strata lane**: the PR's custom-pack route
  (`"dflash2": {"pack": …, "family": "qwen4", "tap": "block-input"}`) would
  bring the K=4 win behind the `:8080` shim; today that speed lives on the
  `qwen4-vk` lane (`:8102`).
- **1M context entry**: the qwen4-vk engine accepts `--max-ctx 1048576`
  (the FP16-KV budget table is for 262K), and the PR proves 1M lives on
  Strata at `--kv int8 --kv-resident 20480` (3.09 GiB pinned, no rope flags
  — the trained window IS 1M); measure on our card before raising either
  lane's context.
- **MTP greedy parity**: baseline-vs-MTP greedy divergence is an open
  upstream question — qwen4-vk claims 200/200 lossless greedy parity for
  DFlash2 (K=0 vs K=4), a stronger guarantee than the MTP threads report.
- Our own tok/s / VRAM / swap-time numbers: recorded live on deploy day
  below.

## Measured on this box (2026-12-04)

(tbd — filled on first live run: cold decode, prefill, VRAM, swap time,
MTP acceptance)
