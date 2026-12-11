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

Since 2026-12-04 this box runs **both** engines, sharing the R9700 lease:

| Lane | Engine | Endpoint | Measured ceiling (upstream, this card) |
| --- | --- | --- | --- |
| **`qwen4-vk` — the max-speed lane** | `harsha-gouru/qwen4-vk` (Vulkan 1.3, NVFP4 MoE + FP8 dense, DFlash2 K=4) | `127.0.0.1:8102`, `http://192.168.49.50/qwen4-vk/`, `https://qwen4-vk.ai.chrisdell.info` | **173.9 tok/s decode** (upstream at `5300c0d`; 130.1 without drafting), 26.52 GiB, 2.71 s cold load |
| `strata-qwen4-35b-a3b` — the :8080 swap lane | Strata PR #7774 (`q4_lite`, engine 0.1.73, MTP `--spec 4`) | name `qwen4-35b-a3b-ud-q4_k_xl` on `:8080` | ~100–104 tok/s (V100 reference; our box TBD) |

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
- **Why not a :8080 swap entry**: `server.py` implements the r9700-model-hub
  contract (`/health`, `/v1/models`, `/v1/chat/completions`,
  `/v1/completions`, `/slots/0` KV save/restore at 0.07 s) — no
  `/v1/status loaded:true`, which is what `./strata-swap.py` polls before it
  forwards a swap. So it keeps its own port + allow-listed
  `qwen4-vk.ai.chrisdell.info` vhost (lfm3 pattern), and `./strata.nix`
  keeps the `:8080` id on the Strata lane.
- **Lease**: `ai.strataEngineUnits` `mkAfter`-appends `qwen4-vk` — the
  `gpu-mode sd|game|off` stop list without touching strata.nix's roster —
  and the unit has no `wantedBy`, plus `ConditionPathExists` on the pack's
  `meta.json` so an unpacked host stays cleanly inactive. The `MESA_VK_DEVICE_SELECT=1002:7551!`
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

- **Engine**: `hosts/zen3-nixos/ai/strata-q4-package.nix` — PR #7774 head
  `ac85058cad20` on `main@781d7d55` (v0.2.25 tree, engine 0.1.73), built
  `-DSTRATA_GEOMETRY=q4_lite -DSTRATA_NATIVE_EXPERTS=ON`, HIP/gfx1201, with
  our two int8-KV fp16-overflow clamps and the serve retryable-guard carried
  verbatim from `./strata-package.nix`. `nix build .#strata-q4`.
- **Data** (`/models-nvme`, since `/home` is 99 % full):
  `scripts/fetch-strata-qwen4-35b-a3b.sh` pins revision `85a51187d937` +
  size + LFS sha256 for `UD-Q4_K_XL` shard 1 (24.7 GB), shard 2 (11.5 GB
  IQ4_NL engram) and the `mtp-Q8_0` sidecar (2.0 GB).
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

## Follow-ups / known unknowns

- **Re-tag when upstream ships**: #7774 is open as of 2026-12-04; when
  q4_lite lands in a release (0.2.26+), repoint `strata-q4-package.nix` at
  the tag and drop the PR-branch header block. Track #7773/#7774.
  `qwen4-vk` is likewise pinned to a days-old `main` — re-bump the pin +
  re-verify the benchmark numbers when the repo settles.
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
