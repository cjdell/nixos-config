# precision-nixos ALVR notes

- 2026-12-28: Ported the ALVR 20.14.1, SteamVR, and ADB integration from alderlake-thinkpad to precision-nixos.
- The Precision has an Intel iGPU and a Quadro M1200. ALVR selects NVENC when SteamVR uses the NVIDIA Vulkan device; the ThinkPad's Intel-only VAAPI patches are intentionally not carried over.
- The shared IPC, pose, SteamVR compositor, ADB, and build fixes are included. ALVR and Steam are installed system-wide, and `~/.local/bin/adb` points at the Nix ADB.
- To test, activate this host's configuration, start SteamVR, then launch ALVR and connect the Quest over the LAN. Check ALVR's encoder log for `Using NvEnc encoder`.
- The compositor wrapper now selects the NVIDIA ICD and disables Mesa device selection for SteamVR only. This avoids the ALVR/Mesa/NVIDIA Vulkan layer-chain crash without changing the desktop GPU policy.
- The `/bin/bash` tmpfiles rule is required by SteamVR's shell launchers on NixOS.
- For layer-only iteration, run `nix develop .#alvr` and then `./scripts/build-alvr-layer.sh`. The script copies ALVR's source to `/tmp/opencode/alvr-layer-build`, applies the layer-related patches, and builds only `alvr_vulkan_layer` offline. Set `ALVR_SCRATCH_DIR` to use another scratch location; the named `alvr` shell leaves the flake's default development shell unchanged.
