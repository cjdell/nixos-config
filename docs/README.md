# docs/

Per-topic backstory. `AGENTS.md` is the index of the load-bearing docs; this file lists everything.

## Hosts & fleet

- hosts.md — per-host backstory (what each runs, deploy notes, gotchas)
- alderlake-alvr.md — alderlake-thinkpad ALVR status and remaining quality/frame-rate issues
- win11-iot-alvr.md — win11-iot physical display, disk expansion, and ALVR-over-USB notes
- win11-iot-recovery.md — win11-iot disk recovery, backup verification, VFIO, and Looking Glass lessons
- precision-alvr.md — precision-nixos ALVR/NVENC setup and Quest test notes
- precision-win11-gpu-looking-glass.md — precision-nixos Windows clone, Quadro PCIe passthrough, ROM/ACPI troubleshooting, and Looking Glass bring-up
- zen3-nixos.md — zen3-nixos AI stack
- zen3-gotchas.md — zen3-nixos known gotchas
- zen3-random-crashes.md — zen3-nixos crash history
- kernel-rcu-wedge.md — RCU wedge investigation
- resize-once.md — disabled one-shot initrd resize
- resize-once-postmortem-2026-12-06.md — postmortem for the aborted resize
- recovery-2026-12-06-session.md — recovery notes from the storage migration session
- storage-migration-2026-12-06.md — partition layout and storage migration notes
- pi5-netboot.md — Pi 5 netboot (currently off)
- leighhack-tailscale.md — leighhack tailnet via microVM
- patchelf.md — patchelf 0.19.2 NVIDIA/CUDA breakage
- workflow-conventions.md — workflow conventions

## AI / inference

- strata.md — Strata (Qwen3.8-Flash-Next) — canonical
- strata-batching.md — Strata batching analysis
- strata-degeneration.md — Strata degeneration investigation
- strata-expert-helper.md — Strata expert-helper notes
- strata-hang.md — Strata hang investigation
- strata-maintainer-report.md — Strata maintainer report
- strata-prefill-stall-2026-11-20.md — 2026-11-20 prefill stall evidence
- avalon.md — Avalon (disabled 2026-11-04)
- deepseek-v41.md — DeepSeek-V4.1-Flash-1017 lane
- qwen3.8-flash-next.md — Qwen3.8-Flash-Next model notes
- inkling.md — Inkling-2-Mini on llama.cpp
- inkling-depth-wedge-2026-11-24.md — Inkling depth-wedge investigation
- inkling-7096-test-plan.md — upstream Inkling #7096 test plan and results
- lfm3.md — LFM3-1.7B on RX 580
- looped-flash-next.md — looped Flash-Next lane
- mistral5-nano-radiance.md — Mistral 5 Nano on Radiance
- qwen36-256k-vram.md — Qwen3.6 256K VRAM notes
- qwen4-35b.md — Qwen4-35B-A3B lanes and measurements
- qwen4-tensorfold.md — TensorFold EXL3 + DFlash2 lane on the R9700
- qwen4-n100-igpu.md — Qwen4 on the N100 iGPU
- kabylakex-model-benchmarks.md — Kabylake X model benchmarks
- ik-llama-cuda-build.md — ik_llama CUDA build notes
- sd-server.md — stable-diffusion-cpp + sd-server + gpu-mode
- recallium.md — Recallium memory server
- opencode-supervisor.md — opencode supervisor plugin
- litellm.md — LiteLLM notes
- multi-gpu-inference.md — multi-GPU inference notes
- billion-context.md — billion-context notes
- gtt-vram.md — GTT VRAM notes
- rx580-usefulness.md — RX 580 usefulness notes
- r9700-smu-hangs.md — R9700 SMU hangs

## Services & infra

- hass-rs.md — hass-rs shadow hub
- meter-relay.md — meter-relay-rs
- klipper-3d-printer.md — 3d-printer-server (Klipper)
- thread-border-router.md — Thread border router / Matter over Thread
- jellyfin-tvdb-rematch.md — Jellyfin TVDB rematch
- circadian-lighting-ha-2026.10.md — circadian lighting HA
- small-bedroom-light-desync.md — small-bedroom light desync
- gen8-drive.md — GEN8-NAS's failing SAS drive, and why Prometheus never alerted on it

## PCTV / reverse engineering

- pctv-320cx.md — PCTV 320cx
- pctv-analog-capture.md — PCTV analog capture
