# Qwen4 TensorFold lane on zen3-nixos

`hosts/zen3-nixos/ai/qwen4-tensorfold.nix` adds `qwen4-35b-a3b-tensorfold` as an additional swap option on port 8106. It does not change `ai.strataModel`, `ai.defaultSwapEngine`, or any existing model entry.

The lane runs the public Apache-2.0 `jayleaton/Qwen4-35B-A3B-EXL3-4.36bpw-v3` checkpoint at revision `48f2070541a10df2c2b47be7cc8b78c3d24257c1`, using TensorFold `c05d9ff3b879b94d2c7c0d35967b5b1536eeb7e0` plus all 24 `r9700/patches/hip` patches and Zig 0.17.0.

Fetch and verify the approximately 59 GiB checkpoint with `scripts/fetch-qwen4-tensorfold.sh`. Its default destination is `/home/cjdell/Models/Qwen4-TensorFold`, which has enough free space on this box. The script checks every upstream size and SHA-256 pin, resumes partial downloads, and refuses to download when free space is insufficient. It does not delete or overwrite existing files.

Build the engine with `nix build .#qwen4-tensorfold`. The build applies the patches with `git am` and verifies the resulting tree is `a04755176f35371bf22c25f0299e3623fc6d7665`. It uses the reference ROCm 10.2 compiler toolchain from `rocm10-toolchain.nix`; the service continues to use the existing ROCm 10.0 runtime from `rocm10-runtime.nix`.

After the checkpoint is present, start the lane with `sudo systemctl start qwen4-tensorfold`, or request model `qwen4-35b-a3b-tensorfold` through `http://127.0.0.1:8080/v1/chat/completions`. The unit has no `wantedBy`; it joins the existing R9700 lease stop list automatically. LAN scripts can also use the nginx prefixes `http://192.168.49.50/qwen4-tensorfold/v1/chat/completions` and `https://ai.chrisdell.info/qwen4-tensorfold/v1/chat/completions`.

The nginx vhost must send `Host: 127.0.0.1` to the engine: TensorFold's DNS-rebinding guard refuses any Host header that is not loopback or an `--allowed-host` name, and it counts Host headers, so the vhost spells out the recommended proxy headers instead of using `recommendedProxySettings` — whose include re-sets `Host $host` and would put two Host lines on the wire. The same trap, verified against a second guarded backend, is documented in `hosts/zen3-nixos/ai/recallium.nix`.

The unit's loader path must carry two things the ROCm 10 layer does not: the store gcc lib dir, because `libamdhip64.so` needs `libstdc++.so.6` and `libgcc_s.so.1` and its `dlopen` failure surfaces as the misleading "HIP device 0 is not a GPU this engine supports", and the libjpeg-turbo/libwebp lib dirs that `--vision` loads for image inputs. The engine pins libturbojpeg to exactly 3.1.4.1 while the pinned nixpkgs ships 3.2.1, so JPEG inputs stay refused; libwebp 1.6.0 matches and WebP works. PDF inputs additionally want PDFium, which NixOS does not package outside chromium, so that input type stays unavailable on this lane.

The service reuses `/models-nvme/qwen4-vk/models/Qwen4-35B-A3B-Dflash2` for DFlash2 drafting. Upstream declares no license for that drafter, so do not redistribute it; use TensorFold's `--mtp-drafts 3` path instead if you want the license-free alternative. The checkpoint itself is Apache-2.0.

The upstream recipe reports 421.8 tok/s code and 774.2 tok/s edit decode on one stock R9700 with DFlash2, and 13,925 tok/s cold 8K prefill. Those remain upstream measurements; measured here on 2026-12-31, the store-built engine reached READY in 115 s on a cold load against the deployed ROCm 10.0 runtime, and a :8080 swap request from the default lane completed in 49 s with the EXL3 weights already in page cache. Throughput on this box is not yet measured.
