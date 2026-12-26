# Looped Qwen3.8-Flash-Next (`qwen38-looped` lane)

**Live 2026-12-03.** The lane that runs the *same* frozen `ud-iq4-xs-v31` pack
with a **recurrent-depth adapter** on top: layers 16–31 ("the core") are
applied T times per token instead of once, so T=2 gives a 64-effective-layer
forward through 48 layers of stored weights. This is "looped / latent
reasoning" — the model refines the hidden state instead of emitting a
26-thousand-token think chain to do the same job.

## Where this came from

- The idea lineage: Universal Transformer → Huginn (prelude/core/coda) →
  Ouro / Loopie → 2026 production adoptions (GLM-5.4, Inkling 2 Mini — which
  we already serve, `docs/inkling.md`).
- **`jasontitus/loopedqwen`** (MIT) retrofit recurrence onto frozen Qwen3.8
  checkpoints as a *graph change + tiny overlay*, not a retrained model.
- **`alesha-pro/Looped-Qwen3.8-Flash-Next`** (2026-12-01, MIT): a 268 MB FP32
  adapter (70.2M params = 0.056 % of the base) trained GSPO-RLVR on
  Flash-Next's core. Author's paired eval, 731 problems, H200/vLLM FP8,
  T=2 vs T=1: total pass 84.7→85.6 %, **total tokens −34.2 %**, wall-clock
  −2.1 %; LiveCodeBench v6 77.7→85.7 % with **−33.5 % thinking tokens** and
  64K truncations 30→11; GPQA-Diamond parity at −37 % tokens. The honest
  small print: **non-thinking direct drops 84.1→79.9 %** — T=1 (i.e. off) is
  the right setting for short direct calls, and the authors say so.
- **`sliderforthewin/Looped-Qwen3.8-Flash-Next`**: the merged v3.1 checkpoint
  (alesha's RLVR training + Titus's architecture work). Same ckpt format —
  the two are one-line-swappable at `--loop-adapter` — and it measured
  *faster* on the reference box, so it is the one we run.
- The Strix Halo field report (2026-12-03, r/unified-memory class hardware):
  this fork builds **HIP (gfx1151) unpatched**, runs our exact quant family
  (UD-IQ4_XS) + DFlash2 at T=2 at **47–51 tok/s**, merged adapter ~6 % ahead
  of the original. The skeptic's math (karminski): per-token decode −31 %,
  wall-clock only ~+4–5 % on long-think tasks, −4.3 pp direct. That is the
  whole deal — win conditional on long-think-heavy traffic, which is exactly
  what the opencode agents on this box generate. As of 2026-12-21 that is why
  it remains the **Strata primary/fallback** lane (`ai.strataModel =
  "qwen38-looped"`). Since 2026-12-26 the idle-card default is Radiance
  `breadchonk-nano` (`ai.defaultSwapEngine`), so `gpu-mode llm` and a cold
  `r9700-current` request load Breadchonk instead; this lane is still selectable
  by name, and the stock v31 unit remains a partner.

## What runs here

- **Engine**: `hosts/zen3-nixos/ai/strata-looped-package.nix` —
  `alesha-pro/Strata@feat/looped-qwen4exp(d16b9bb, 2026-12-07)`, i.e. upstream
  **main 8db8753d + six loop commits + the four 12-07 fixes**. main is ahead of
  our v0.2.23 pin but those commits are inkling2/CUDA-only; **the qwen engine
  is 0.1.70 on both**, so the looped lane and the primary lane run the same
  engine version and the same two fp16-overflow clamps, and the serve layer
  comes from the fork because that is where
  `--loop-adapter/--loop-passes/--loop-cd-omega` are whitelisted
  (`user_args.py`). The two 12-07 fixes that change *answers*, not speed:
  **PR #16** uploads the GDN LoRAs in the GGUF's **tiled value-head order** —
  the HF order paired value head `v` with the wrong key head, so **46 of 48
  value heads in every looped GDN layer carried another head's weights** (the
  load line now reads `vheads=tiled`; `STRATA_LOOP_VHEAD_ORDER=asis` A/Bs the
  old order, `tools/loop_vhead_check.py` proves the permutation) — and
  **32e7cef** passes `ssm_conv_channels` as the `kGdnQkv` LoRA row stride in
  `Prefill::run_impl` (a local chunk `C` shadowed the file-scope `constexpr`,
  so `cublasSgemm` got a bad `lda`, returned `INVALID_VALUE` — unchecked then —
  and the GDN qkv LoRA delta was silently skipped on the prompt path; the nine
  SGEMMs now go through `ck_sgemm` and report themselves). Also merged: PR #9's
  `--lookup-max-t` clamp to 8 with `--loop-adapter` and PR #5's
  `_mtp_hidden_buffer` capture (**1.4 % → 64.4 % MTP acceptance — but in the
  vLLM plugin's python only**, so it says nothing about our DFlash2 engine lane).
- **Why still a fork**: PR **Niko1221/Strata#7673** merged into main on
  **2026-12-04** and first shipped in **v0.2.26** — with per-request
  `loop_passes` overrides, `--loop-direct-t1` (a T=1 bypass graph bank so one
  unit can serve both modes), `<think>`-gated LoopCD-Hidden **and official
  AMD builds**. The retirement path is therefore *open* but not yet takeable:
  the 12-07 vhead-order and prefill-stride fixes are **not upstream** (verified
  against v0.2.30 — no `vhead_reorder`/`ck_sgemm` in its `loop_adapter.cu`, and
  `prefill.cpp:5720` still passes the shadowed `(int) C` to `loop_lora_add`).
  Retiring to `./strata.nix` + three flags today would reintroduce both — wait
  for the fork→upstream back-merge.
- **Run line** (`hosts/zen3-nixos/ai/strata.nix`, `models.qwen38-looped`):
  the family-one Flash-Next line verbatim — same pack, same tokenizer, same
  expert profile, `--resident-budget-gib 56`, `--kv int8`, conversation
  cache, vision — plus

  ```
  --loop-adapter /models-nvme/looped-flash-next/sliderforthewin/ckpt_final.safetensors
  --loop-passes 2
  ```

  `--loop-cd-omega` deliberately **unset** (default 0.0): LoopCD-Hidden's
  hidden-state extrapolation (ω≈0.15) is what upstream's T=3 configurations
  pair with (their `default_t3` export); the T=2 evals — including the merged
  adapter's own paired scorecard — ran ω=0. One entry per T: `--loop-passes
  3` is a config edit + restart (2..8 are supported; 3 is the next thing to
  try, ω=0.15 with it).
- **Memory model** (per-pass state is the only new footprint): the extra core
  passes reuse the quantized weights, the GPU expert cache and the RAM expert
  arena — the adapter itself is **~268 MiB VRAM** at T=2 (FP32 pre-folded
  LoRAs/gates), and each extra pass adds 12 GDN + 4 QSA isolated state slots
  to a session. Nothing structural about our budget changes.
- **Adapter files**: `scripts/fetch-looped-flash-next.sh` →
  `/models-nvme/looped-flash-next/{sliderforthewin,alesha-pro}/` (the second
  NVMe — `/home` is 99 % full). Both repos pinned by HF **commit**;
  sliderforthewin's sizes+shas come from the repo's own `SHA256SUMS`,
  alesha-pro's from our first commit-resolved fetch (2026-12-03).

## Serving / A-B

The shim treats it like every other selectable model:

```sh
curl -s 192.168.49.50:8080/v1/models                     # advertises both
# swap TO the looped run (first request pays the ~2 min load):
curl -s 192.168.49.50/v1/chat/completions -d '{"model":"qwen3.8-flash-next-unsloth-ud-iq4-xs-v31-looped", ...}'
# swap BACK to stock: name the primary
curl -s 192.168.49.50/v1/chat/completions -d '{"model":"qwen3.8-flash-next-unsloth-ud-iq4-xs-v31", ...}'
```

Name-blind traffic follows whatever is live. The STOCK unit stays the Strata
primary/fallback, while Radiance is the idle-card default; Recallium (whose
shim forces `enable_thinking=false` — precisely the traffic the −4.2 pp
regression would hit) should therefore be checked against the live lane rather
than assumed to stay on looped. Adapters A/B: point `--loop-adapter` at
`../alesha-pro/ckpt_final.safetensors` and restart the unit.

Unit-level facts: `strata-qwen38-looped.service`, loopback :8100,
`/var/lib/strata-qwen38-looped/strata.log`, no `wantedBy` (swap-started
only), and it joins `ai.strataEngineUnits`, so `gpu-mode sd|game|off` stops
it like every other engine. **`noBatch = true`**: the fork refuses `--batch`
with `--loop-adapter` ("--batch stops at start", the fork's
`docs/LOOPED_ADAPTER.md`), so this unit's `strata-batch` alternative pins
`parallel=1` — a global batch toggle cannot crash-loop it.

## Measured on this box (2026-12-03, T=2, DFlash2 on, ω=0)

- **Adapter fingerprint** (first lines of `/var/lib/strata-qwen38-looped/strata.log`) —
  the proof the flag engaged; a silently ignored one would read like stock-minus-speed:
  `loop adapter loaded (T=2 core=[16,32) coda=8 hooks=210 mode=gated_workspace cd_omega=0.000)`
- **Decode: 48.4 tok/s** (`done: 400 tokens in 9 s (48.4 tok/s)`, expert cache
  91.1 % hit; per-second lines 43.9–53.7 tok/s). Stock v31 on this box decodes
  62–68 — that is the predicted −30 %, and it lands exactly on the Strix Halo
  report's 47–51 band, which is the reassuring part: the loop cost is per-core-pass
  compute, not a quirk of their hardware.
- **Swap: 38 s stock→looped, 33 s looped→stock** (94 GB pack already in page
  cache; cold-cache load measured ~2 min 40 s earlier the same day). Mem peak
  33.9 G, 72.2 G read — the adapter adds nothing measurable to the footprint
  (the ~268 MiB VRAM estimate stands).
- **Still thinks like stock at T=2**: a "keep it brief" coding prompt spent all
  400 of a small `max_tokens` budget on reasoning with an empty answer — the
  −33.5 % thinking-token claim is task-level efficiency over full answers, not a
  shorter budget per call. Requests on this lane want the same generous
  `max_tokens` as on stock (Strata even logs its own hint: use a thinking
  budget).
- **The unit reads `failed` after every stop** — `BrokenPipeError` in the serve
  shutdown, identical to the deepseek lane's cosmetic `strata: failed`. Not a
  crash; the next swap starts it fine.
- **A named request swaps the lane back mid-test, by design**: our smoke answer
  finished at 13:45:29 and the *same second* the shim swapped back to stock —
  this box has constant named traffic for the primary id (the agents themselves
  name it in every turn). Consequence for A-B work: while a partner unit is
  live, only explicitly-named requests stay on it; anything naming the stock id
  (the default in most client configs) reverts the card within seconds. For a
  real comparison session, point that client at the looped id.

## Revert / retirement

`git revert` the config commit: the entry, the package, the flake alias and
the shim table entry all vanish together; the adapters are 560 MB on
`/models-nvme`, deletable with the script's dirs. Upstream #7673 merged
2026-12-04 (v0.2.26) and makes this whole lane a flag on the pinned build —
that remains the intended retirement path, **pending the 12-07 fork fixes
landing upstream** (see *Why still a fork*).
