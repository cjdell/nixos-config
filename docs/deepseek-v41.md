# DeepSeek-V4.1-Flash-1017 on zen3-nixos — the `deepseek` lane

Added 2026-12-01. A selectable `model` on the same `:8080` router as the
Flash-Next / q36 / Inkling / qwen27b lanes, running the 748 B-parameter
DeepSeek-V4.1-Flash-1017 at 248.5 GiB of quantised weights off a second NVMe.

| | |
| --- | --- |
| `model` id | `deepseek-v4.1-flash-1017` |
| engine | Strata `strata-dsv41` 0.1.59 (HIP, gfx1201), prebuilt |
| serve layer | the 0.2.13 `serve/` (Python), `strata-server-dsv41` |
| unit / port | `deepseek.service` → `127.0.0.1:8098` (router: `:8080`) |
| weights | `/models-nvme/deepseek-v41` (+ pack `maya-ds4/`, drafter `/models-nvme/dspark`) |
| nix | `hosts/zen3-nixos/ai/deepseek.nix`, `./strata-dsv41-package.nix` |
| scripts | `scripts/fetch-deepseek-v41.sh`, `scripts/pack-deepseek-v41.sh` |
| packer | Project Maya `tools/ds4/pack_gguf.py` (MIT), pinned |

## Why the engine is a prebuilt tarball and not a build

`strata-dsv41` **has never existed in the source tree**: grepping the pinned
0.2.23 checkout for `dsv41|deepseek41` hits only `docs/data/release.json` and
the Terminal's retirement stubs — no CMake target, no engine source. It ships
only as the signed feed's `dsv41` component, and upstream removed the family in
0.2.14. `strata_control/retired.py`, verbatim:

> Strata ran DeepSeek-V4.1-Flash up to 0.2.13 on an engine of its own
> (strata-dsv41). This version does not: a DeepSeek config is refused before
> anything starts and before any file of it is written, its model files are
> never touched, and the words name where they are and how large, so the person
> can decide.

The **binary was never withdrawn** — `v0.2.13` still carries
`strata-dsv41-0.1.59-linux-x86_64-hip-rx9070.tar.gz`, `BUILD.json` says
`"archs": ["gfx1200","gfx1201"]` and `"portable": true` — so the lane pins two
v0.2.13 release assets by the sha256 in that release's own `SHA256SUMS.txt`
(upstream-attested, not computed by us):

| asset | sha256 |
| --- | --- |
| `strata-dsv41-0.1.59-linux-x86_64-hip-rx9070.tar.gz` (350 MB) | `fcc7b94f8274887b532a40e10817b58adf62ef7f2c9c32bb4b6317e224aa58d0` |
| `strata-control-0.1.59-linux-x86_64.tar.gz` (95 MB) | `14a9fde3dbde5a16cd1a0d34fe04b3dca38c462114a534f8813a00fcabfc4f5d` |

**Why the control tarball is in the package at all:** the engine is not a
server. `strings` over it contains no HTTP literals at all; the OpenAI/Anthropic
endpoints are Strata's Python serve layer, which spawns `<exe> --serve` and
pipes `GEN <max_new> <ids>` / `T <id>` lines. Serve and engine are paired by
protocol version — the rule already written down in `strata.nix`'s `execFor`
("0.2.21 serve speaks 0.2.21 engine's protocol") — so a 0.1.59 engine needs the
0.1.59 serve, which is what `strata-control-0.1.59` ships. `postInstall` in the
package proves both halves (`--version`, `import serve.server`) on every build.

**Why no `./rocm10-runtime.nix`:** `"portable": true` — the tarball carries its
own ROCm 7 (`libamdhip64`, `rocblas`, `hipblaslt`, `hsa`, `hiprtc`) with
`Kernels.so-000-gfx1201.hsaco` beside the binary, which is why the package keeps
the tarball's layout instead of splitting `bin/` from `lib/`. Its
`SYSTEM-LIBS.txt` names exactly two outside needs: `libstdc++.so.6`,
`libatomic.so.1`.

**Provenance:** the binary self-identifies as `maya-ds4` — the DeepSeek engine
of **Project Maya** (`mw00/project-maya`, MIT), from which Strata ported it.
Strata keeps that attribution in `engine/src/inkling2/ink_gguf_loader.h` ("Based
on Project Maya") even after dropping the DeepSeek line, and that same
Maya-derived loader is what our Inkling lane runs on. Maya is alive (3.6k stars,
pushed the day this lane was built) and documents the pack format, so the pack
below is built with **their** tooling rather than guessed from a dead product.

## Why upstream dropped it, in case that ever needs re-litigating

Nobody upstream ever said why. `retired.py` states the what and the when, not
the why, and in #6072 ("Why was deepseek removed without any warning?", closed)
the commenters are a bot and five users — the maintainer never replied. #6048 is
the practical complaint: the refusal lives in the **launcher**, so reinstalling
0.2.13 or downgrading the engine to 0.1.59 does not bring the models back. The
community account in #6072 is a roadmap dispute over non-target MoE (#310 →
Project Maya → Strata ports `maya-ds4` as `strata-dsv41` → support withdrawn);
#6048's alternative reading is simply the maintenance cost of tracking the Maya
import across backends. Neither is attributable. What is verifiable is the shape
of the dependency: **this lane runs on an orphaned, closed component**, so
`ConditionPathExists` gates keep it inert on any host that has not been given
the files, and both tarballs should be mirrored off-box (see *Mirror*).

## The files, and the size decision

Weights: `ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF`, IQ2_XS "2.00 bpw"
set, HF commit `65d53bc8be65123e255ff02f3ded958b6dbf54fd`. That exact file list
is what the published AMD numbers ran on (shard sizes match byte-for-byte).
Despite the `-of-00006` names the repo ships **five** IQ2_XS shards.

| file | bytes |
| --- | --- |
| 5 × `…-GSQ-RCO-IQ2_XS-0000N-of-00006.gguf` | 5 780 704; 39 581 533 600; 39 417 972 640; 39 079 187 648; 37 141 423 776 |
| `DeepSeek-V4.1-Flash-Engram-IQ4_NL.gguf` | 110 595 290 816 |
| `mmproj-DeepSeek-V4.1-Flash-1017-BF16.gguf` (downloaded, **not packed**) | 972 208 096 |

The Engram is the decision. It is DeepSeek's n-gram conditional-memory table,
read at RANDOM during prefill, and it is deliberately not a VRAM resident:
Maya's own docs put it at "189 GB at FP8 (94.5 GB for the half-precision table
set)" and say "a machine with less than about 128 GB of RAM uses the half set".
**IQ4_NL at 103 GiB is that size class**, so this set is the ~90 GB-RAM choice,
not a compromise.

The drafter and the packer come from Maya, both pinned by real content hashes
(unlike the ISTA set, which is Xet-hosted — see *Pins*):

| file | bytes | sha256 |
| --- | --- | --- |
| `dspark/dspark.bin` | 7 967 616 768 | `42df65159f980a9189d80597e42b30012c7b10e0dd385a47051f3b2fd659bb7b` |
| `dspark/dspark.json` | 96 965 | `639c3144bca8cfe4db59057047dca40411f0cc732796e2a9321feb98fee2295f` |
| `tools/ds4/pack_gguf.py` | 37 457 | `f45c5c16cbd59d5aa1ad5b22d07f082818d4d806cfa9254b66bc173d9a458859` |
| `tools/ds4/engram_hash.py` | 5 948 | `764106d9c4c48c0a16f2357903806872333775bda374690a21e08bb5430ecba4` |
| `tools/strata_tokenizer.py` | 28 002 | `c2ea4639846c43c0f6bb4efec3cee25d892fec4bceb46aedc084bf3240524f47` |

Maya commit `c9f5560142fca4cc6d97acf1a44bd89cd0727d3b`; Maya HF repo
`peasantsmith/DeepSeek-V4.1-Flash-1017-Maya-GGUF` @ `928ffcc3b0497f1d2f356d87ed17a1b8641bd382`.
Smaller drafters exist in that repo (`dspark-xs.bin` 3.40 GB, `dspark-xs2.bin`
4.25 GB, experts IQ2_XXS + dense Q8_0): if VRAM gets tight, fetch one and point
`deepseek.nix`'s `drafter` at its json — that is the whole change.

## The disk

`/models-nvme` is the CT1000P3SSD8 (serial `2304E6A26DB6`) that was wiped and
formatted for this on 2026-12-01: one GPT partition, ext4 label `models-nvme`,
**UUID `5153337f-47f3-4351-87f5-8191d800c186`**, 916 G free. `deepseek.nix`
declares the mount (UUID + `nofail`), *not* `hardware-configuration.nix`: that
file is what `nixos-generate-config` rewrites, and this host's two NVMe kernel
names swap between boots, so anything naming `/dev/nvme1n1` is a bug waiting for
a reboot.

Measured here, the reason it is a separate disk: the boot WD_BLACK SN770 sustains
**1.1 GiB/s of 4K random reads** (4.1 GiB/s at 2 MiB) while also serving
`/nix/store`, and this model's prefill is a random-read pattern over 248 GiB.
System RAM is 96 GB of DDR4-3600 on 2 channels ≈ 51 GB/s, which is the ceiling
the CPU lane lives under — see below.

## What to expect for speed (published, same card)

Project Maya's own report table, the rows that matter for gfx1201:

| config | RAM | decode | ref |
| --- | --- | --- | --- |
| 1× R9700, Maya-S | 128 GB | 21.4 tok/s | #213 |
| 1× R9700, Maya-XS v2, 256K | 126 GB | 23.9 tok/s | #1010 |
| 2× RX 9070 16 GB, Maya-S24, 128K, tuned | 89 GB | 33.0 tok/s | #934 |
| 2× R9700, Maya-S24 | 64 GB | 44.1 tok/s | #395 |

zen3-nixos has **96 GB**, i.e. below every single-card row and one channel-pair
short of what those runs lean on, with half the cards of the two-card rows. So
the honest expectation is the **10–20 tok/s band**: a background/judge lane, not
the thing the console waits on. Two R9700s would double it; 128 GB of RAM would
buy the top single-card row.

Measured on this box (fill in after the first pack):

```
PENDING 2026-12-01 — strata-dsv41-smoke, then a 2K/32K decode run
```

## Building the pack

```sh
scripts/fetch-deepseek-v41.sh                      # the 248.5 GiB (hours, resumable)
scripts/fetch-deepseek-v41.sh --extras-only --tools --drafter
scripts/pack-deepseek-v41.sh                       # ~1 GB of index, no weights copied
engine=$(nix build --no-link --print-out-paths .#strata-dsv41)
$engine/bin/strata-dsv41 --pack /models-nvme/deepseek-v41/maya-ds4 --pack-info
$engine/bin/strata-dsv41-smoke --exe $engine/bin/strata-dsv41 --pack /models-nvme/deepseek-v41/maya-ds4
sudo systemctl start deepseek
```

The engine takes `--pack <dir>`, not a GGUF: `--pack-info` on a bare directory
answers `ds4.txt: not found`. Maya's `pack_gguf.py` (stdlib-only, pinned, hashes
re-verified by the script before it indexes anything) writes next to the GGUFs:
`ds4.txt` (geometry), `tensors.txt` (tensor → file/offset, which is why nothing
is duplicated), `engram.bin` (the hash tables) and `tokenizer/` — and serve
needs that tokenizer directory specifically: it tokenises prompts itself, pipes
ids to the engine, and reads the pack's `tokenizer.json` because, in its own
comment, "DeepSeek's differ".

**The mmproj is deliberately excluded** (`--without`): pictures need Maya's
`vision_pack.py` folder, not llama.cpp's mmproj, so the lane is text-only
(`--vision off`).

## Run line and the two knobs left unturned

`deepseek.nix`'s `args`: `--pack … --max-context 65536 --dspark auto --vision off`.

* **65536** is Maya's own rule: "the default 262144 where VRAM + RAM hold the
  model, else 65536". 248.5 GiB does not hold in 96 GB.
* `--vram-experts` stays at its default 1 (as many experts as fit), and
  `vramMinMiB = 30000` in the swap table exists *because* of that default: a
  card that is only partly released does not fail, it silently runs a smaller
  cache — the "works but slow and nobody can tell why" failure.
* The knobs, when this needs to go faster, in the order worth trying:
  `--ssd-cache auto` (a RAM store of whole experts read `O_DIRECT` past the page
  cache — the docs' scenario is "a 64 GB PC beside a 120-270 GB GGUF", which is
  this box), `--ssd-policy lfu`, and `--mmap-experts off`. `--experts N` and
  `MAYA_DS4_CPU_LANE_CPUS` (docs/DS4_CPU_LANE_ORDER.md, +9.8 % decode on an EPYC
  by spreading workers across L3 groups) are the next tier; read that doc before
  using it — masking the whole process made things worse there.

## Swapping

```sh
curl -s http://127.0.0.1:8080/v1/chat/completions -d '{"model":"deepseek-v4.1-flash-1017",
  "messages":[{"role":"user","content":"What is the capital of France?"}]}'
```

The shim drains the live engine, stops it, waits for 30 GiB free, starts this
unit, polls `/v1/status loaded:true` and forwards — so the first request pays
the load, and it is **minutes each way**: this lane wants tens of GB of RAM the
Flash-Next engine holds (~94 GB), and switching back re-reads that 94 GB GGUF.
`kind` is the default `strata`, so `/v1/status` and the drain logic are the same
dialect as the main lane — no new shim code.

Watch: `journalctl -u deepseek -f`, the engine log
`/var/lib/deepseek/deepseek.log`, and `ds4-slots/` beside it (the engine parks a
set-aside conversation there, capped at `STRATA_DS4_SLOT_GB` = 2, so agent turns
do not re-read their prompts).

## Gotchas, all of them paid for

* **`/lib64` is not a NixOS thing.** The engine's `PT_INTERP` is
  `/lib64/ld-linux-x86-64.so.2`. This host happens to have a `/lib64`, which is
  exactly the accident that makes a lane look portable. The package does **not**
  patchelf it (that would falsify the feed's per-file manifest) — the wrapper
  invokes Nix's own loader with `--library-path`.
* **Nix indented strings keep backslashes literal**, and an unquoted heredoc in
  a builder expands `$@` to the *builder's* arguments: the first version of that
  wrapper produced `strata-dsv41 installPhase`, answered with "unknown option
  installPhase". `\$@` in the `''…''` string is the correct spelling.
* **stdenv runs `checkPhase` before `installPhase`**, so the two build checks
  live in `postInstall` (an `$out` path does not exist yet in `checkPhase`).
* **`fetchurl` in this pin has no `unpack` argument** and `stdenv` rejects a set
  for `srcs` — sources are a list and the unpack phase selects them by store
  name (`*-strata-dsv41-*`, `*-strata-control-*`) so a reorder cannot swap the
  engine and the serve layer.
* **Pins**: the ISTA repo is Xet-hosted, so the HF API publishes no LFS oid and
  those files are pinned by exact byte count only (run
  `scripts/fetch-deepseek-v41.sh --sha256` once complete to record what we have).
  The Maya files DO have content hashes and are pinned as such.
* **Never run two copies of the model set at once.** Both resume into the same
  `.part` files and `wget -c` from two processes writes the file at overlapping
  offsets — right size, wrong bytes, invisible to a byte-count pin. This cost a
  13 GB Engram partial on day one; `--extras-only` exists so the small sets can
  run beside a long pull.
* **The lane looks simply "unavailable" when its files are missing** — that is
  `ConditionPathExists`, on purpose (a swap that starts an engine which dies
  mid-request is worse). `systemctl cat deepseek` then `systemctl start deepseek`
  to see which condition failed.
* **An engine can outlive its unit** (the inkling lesson): `ExecStopPost` pkills
  the deployed argv, model path included, so it cannot match an operator's own
  `pgrep` line.

## Mirror

Nothing obliges the feed to keep serving a retired asset. Copy both tarballs
somewhere durable (GEN8 `/ds-downloads` is the obvious target) — with them plus
the pinned HF files, the lane rebuilds even if upstream deletes the release.
