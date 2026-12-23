{ pkgs, ... }:

# kabylakeitx-nixos — NVIDIA Nemotron Dory2.0-4B on the 6 GiB RTX 2060.
#
# The Q4_K_M DMix checkpoint is served by the locally patched llama.cpp build
# in /home/cjdell/llama.cpp-dory. The launcher sets LD_LIBRARY_PATH with the
# NVIDIA OpenGL driver directory first (required for CUDA to find the real
# driver rather than a stub), and runs with a 131072-token context and a
# 256 MiB fit margin. This lane is lease-managed like llama-qwen4: no wantedBy,
# so only `gpu-mode dory` starts it.
#
# The launcher is the single source of truth for the model and runtime flags;
# keep it and this unit in sync when changing the context or KV settings.
# Measured 131K coding and throughput results: docs/kabylakex-model-benchmarks.md.
{
  systemd.services.dory2 = {
    description = "NVIDIA Nemotron Dory2.0-4B (DMix Q4_K_M, 131K context) on the RTX 2060";
    serviceConfig = {
      User = "cjdell";
      Group = "users";
      ExecStart = "${pkgs.bash}/bin/bash /home/cjdell/models/dory2/start-dory2-q4.sh";
      Restart = "on-failure";
      TimeoutStartSec = 1200;
    };
  };
}
