# Qwen4-35B-A3B on N100-NAS's iGPU — experiment report (2026-12-22)

The claim that circulated ("Qwen4 now gets usable perf even on N100 iGPU") was
verified by actually running it on **N100-NAS** (192.168.49.22). Short version:
**the claim does not hold for stock llama.cpp or any public fork — decode is
~3 tok/s.** The 8.5–12.2 tok/s figures come from a private custom engine, not
from anything reproducible here.

## Hardware under test

| Component | Detail | Why it matters |
| --- | --- | --- |
| CPU | Intel N100 (Alder Lake-N), 4× Gracemont, max 3.4 GHz | AVX-VNNI present (what the custom engine uses) |
| iGPU | UHD Graphics (ADL-N), **24 EU, no matrix cores** (`int dot: 1` only) | Vulkan path works; compute is weak |
| RAM | 32 GiB DDR5-4800, **single DIMM = single channel** (~38 GB/s peak) | hard ceiling for weight streaming |
| Swap | none until 2026-12-22 (now `/swapfile`, 8 GiB — see below) | a 20 GiB mmap load is an OOM risk without it |
| Disk | 233 GiB NVMe root (ext4), models live in `/srv/llm-models` | mmap/lazy-mode needs fast random reads |

Services already running on this box (Jellyfin, Immich, Grafana, qBittorrent,
Postgres) consume ~13 GiB, leaving ~17 GiB for experiments.

## The claim, sourced

- **Marcin (XDA comments, 2026-12-15)**: Qwen4-35B-A3B at **8.5–12.2 tok/s** on
  a $150 N100 mini PC (16 GB DDR4). This is a **custom C++ engine** — not
  llama.cpp — with hugepage expert pinning, NVMe cold-expert streaming, a
  zero-RAM 20.5B engram table, and MTP drafting at **87.2 %/78.3 % acceptance**.
  Not open-sourced as far as found.
- **QM584165 (same thread)**: stock llama.cpp on N100 → **~3–4 t/s**, "not
  really usable". This is what we reproduce.
- Reference points from stronger iGPUs (reported, not measured here): stock
  llama.cpp Iris Xe ~7.5–7.9 tok/s tg128 (ggml-org/llama.cpp#34069); nbald's
  fork on Meteor Lake: IQ2_XXS tg128 sustained **3.64 stock → 7.15 forked**
  tok/s; llm-bench.io "Intel Graphics" Q4_K_M ~9.7 tok/s.

## What we measured (all on this box, `llama-bench`, `-r 1`)

Model: `unsloth/Qwen4-35B-A3B-GGUF` — 56.38 B total params (35B core +
20.5B per-layer N-gram/PLE "engram" table, which is the bulk of every file).
Engine: llama.cpp master `3f463db` built with `#vulkan` (dispatched to
zen3-nixos), plus nbald's fork `df636cd` + 6 commits.

| Engine | Quant | pp512 | tg128 | Notes |
| --- | --- | ---: | ---: | --- |
| stock master | IQ2_XXS | 20.5 t/s | **2.69 t/s** | `-ngl 99 -fa on -lm mmap -lzm on -ot per_layer_token_embd=CPU` |
| stock master | IQ1_S | 23.3 t/s | **3.05 t/s** | same flags; engram placement made no difference (3.05 vs 3.06 with/without `-ot`) |
| stock + MTP spec-decode | IQ1_S | — | **1.5 t/s** | `-md mtp-Q4_K.gguf --spec-draft-n-max 4`; acceptance only 68/231 = 29 % → draft passes cost more than they save |
| stock, CPU-only | IQ1_S | 20.1 t/s | **1.73 t/s** | `-ngl 0` — Vulkan is the right path even on this iGPU |
| nbald fork | IQ2_XXS | 11.7 t/s | **2.99 t/s** | +11 % decode, −43 % prefill vs stock; fork base is ~3 weeks older than master and its kernel tuning targets Xe-LPG (Meteor Lake), not ADL-N |

The MTP test used `llama-server` + the `/v1/chat/completions` timings field
(128-token generations, two requests: 1.43 and 1.53 t/s).

## Why ~3 tok/s is the ceiling here

1. **GDN sequential recurrence.** Qwen4-35B-A3B's 40 layers are mostly Gated
   DeltaNet — a serial scalar recurrence per layer, not a matmul. On a 24 EU
   iGPU with no matrix cores this is latency-bound, not bandwidth-bound. That
   is why the N100 lands within ~25 % of Meteor Lake's *stock* number despite
   ~5× fewer EUs, and why kernel-fork optimizations (tuned for Xe-LPG's
   dispatch characteristics) bought only +11 %.
2. **Single-channel DDR5-4800** caps weight streaming regardless.
3. **MTP backfires at low acceptance.** The unsloth MTP draft got 29 %
   acceptance here (the custom engine claims 87 % with its own draft design);
   at 29 % the extra draft forwards make decode ~2× *slower*.
4. **Prefill is fine** (20–23 tok/s) — it's specifically decode that hurts,
   which matches the "usable for batch/background, not interactive" reality.

## Quant choice: 2-bit over 1-bit (owner's call, 2026-12-22)

IQ1_S is ~13 % faster to decode than IQ2_XXS here, but quality drop at 1.56
bpw is significant and the fork's own 172-prompt quality matrix doesn't even
evaluate IQ1_S. **IQ2_XXS is the recommended config**: the fork rates it
"best overall" (GSM8K 95.3 % vs an 87.5 % FP16 reference, ARC-MC 96 %,
ARC-Gen 89 %, zero loops). **IQ2_XS** (22.8 GiB) is the quality-first option
in the same speed class (ARC-Gen 92 %, ~12 % slower decode on the fork's
hardware; needs `-ub 256` on Mesa ANV per the fork's README).

## What lives on this box now

- `/srv/llm-models/UD-IQ2_XXS/` (22 GiB) + `UD-IQ1_S/` (20 GiB) +
  `MTP-mtp-Q4_K.gguf` (1.5 GiB) — kept for future experiments. Shard 2 of
  every Unsloth quant is the **byte-identical 11.5 GiB engram table**
  (verified by hash across quants), so storing one quant's shards costs ~11
  GiB, not ~23.
- `/swapfile` — 8 GiB, declared in `hosts/N100-NAS/hardware-configuration.nix`
  (`{ device = "/swapfile"; }`, same pattern as kabylakeitx-nixos `e0ccee6`).
  Created at runtime with fallocate/mkswap/chmod 600; NixOS swapon's it at
  boot. It was never actually consumed during the experiments (no OOM), but a
  zero-swap box running a 20 GiB mmap workload on shared iGPU memory is an
  OOM-kill waiting to happen.
- Nothing was added to the flake, no services changed, no autoRollback
  interaction beyond the usual `nixos-confirm` after the config switch.

## Verdict

- **For interactive use**: this N100 is a ~3 tok/s box for Qwen4-35B-A3B at
  best — background chatbot territory, matching the "not really usable"
  commenter. The 8.5–12.2 tok/s claim requires Marcin's private engine.
- **If you want real Qwen4 speeds on this fleet**: zen3's R9700 lanes already
  do 130–150 tok/s (Strata `q4_lite`, qwen4-vk) — see `docs/qwen4-35b.md`.
- **Worth revisiting if**: upstream lands ADL-N-aware Vulkan GDN kernels
  (the nbald fork's aligned-MMVQ/DP4a work is the right direction, just tuned
  for the wrong Intel part), or a stronger iGPU/dGPU appears in the fleet.