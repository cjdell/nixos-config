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

## Measured results

*Pending — append after the `sm_75` build lands and `run-bench.sh all` completes.*
