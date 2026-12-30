# qwen4-vk — the FASTEST Qwen4-35B-A3B lane on this box (:8102).
#
# The `harsha-gouru/qwen4-vk` engine (./qwen4-vk-package.nix) is a from-scratch
# C++17 + Vulkan 1.3 runtime measured on THIS card family (R9700 gfx1201):
# routed MoE packed to NVFP4 (16.88 GiB), dense + lm_head per-row FP8, the
# 20.5B Engram n-gram table CPU-mmapped (0 GiB VRAM), 262K context with
# lossless FP16 KV (5.42 GiB), and RadixArk's DFlash2 drafter — the engine's
# `--spec-k` default is 4, so with `dflash2_meta.json` present `auto` picks
# DFlash2 and the documented max speed is just the default run line (at
# `5300c0d`: 130.1 tok/s B=1, 173.9 tok/s DFlash2, 26.52 GiB, 2.71 s cold
# load). The pin also brings the FP8 E4M3 QSA KV cache (`d43a8fc`) which
# upstream says fits 512K on this card — we keep the benchmarked 262K budget.
#
# It is NOT a Strata engine, but it IS a :8080 swap entry (since 2026-12-11):
# server.py implements the r9700-model-hub contract (/health, /v1/models,
# /v1/chat/completions, /v1/completions, /slots/0) — no `/v1/status loaded:true`,
# so ./llm-router.py is taught a third readiness dialect, `kind = "vk"`:
# /health answering IS loaded (the HTTP side only opens after the engine
# subprocess prints READY), and since that engine has no in-flight endpoint the
# shim counts its own proxied streams for the drain rule. The model is therefore
# selectable by name on :8080 alongside ./strata.nix's
# `qwen4-35b-a3b-ud-q4_k_xl` lane, and everything that reads :8080's /v1/models
# (opencode's auto-context plugin, every other client) sees it with no config
# anywhere. Both share the card: the swap table also puts `qwen4-vk` in
# `ai.strataEngineUnits`, so `gpu-mode sd|game|off` stops it like every other
# llm-lease holder, and it has no `wantedBy` — a swap or `sudo systemctl start
# qwen4-vk` is what brings it up.
#
# Data (scripts/fetch-qwen4-vk.sh + scripts/pack-qwen4-vk.sh, all on
# /models-nvme — /home is 99 % full): the official Qwen FP8 safetensors
# (~57 GB source) packed into models/qwen4-nvfp4-bf16/ (moe_nvfp4.bin +
# dense_fp8.bin + engram_fp8.bin + embed_bf16.bin + mtp.bin + the three
# dflash2_*.bin/json files + tokenizer). A `ConditionPathExists` on the pack's
# meta.json keeps a not-yet-packed host's unit a clean inactive instead of a
# crash-loop.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  pkg = pkgs.callPackage ./qwen4-vk-package.nix { };
  # server.py imports `tokenizers` (HF fast tokenizer) at startup; the engine
  # itself is a subprocess and needs nothing else in the python env.
  py = pkgs.python3.withPackages (ps: [ ps.tokenizers ]);
  modelDir = "/models-nvme/qwen4-vk/models/qwen4-nvfp4-bf16";
  port = 8102; # hand-picked, see the roster comment in ./strata.nix
  maxCtx = 262144; # the benchmarked budget: FP16 KV + DFlash2 at 26.52 GiB
in
{
  # llm-router routing entry (consumed in ./strata.nix's swapConfig). `id` must
  # equal what server.py's /v1/models reports, i.e. the unit's --model-name.
  # vramMinMiB: the loaded engine measured 26.52 GiB (NVFP4 MoE 16.88 + dense
  # FP8 + 262K FP16 KV 5.42 + DFlash2 codebooks), so the shim waits for
  # ~27 GiB free after stopping the Strata unit it is replacing.
  ai.swapEngines = [
    {
      id = "qwen4-35b-a3b";
      unit = "qwen4-vk";
      port = port;
      vramMinMiB = 27500;
      kind = "vk";
      maxCtx = maxCtx;
    }
  ];

  systemd.services.qwen4-vk = {
    description = "qwen4-vk (Qwen4-35B-A3B, NVFP4 MoE + FP8 dense + DFlash2 K=4 — the fastest Qwen4 lane on the R9700)";
    documentation = [ "https://github.com/harsha-gouru/qwen4-vk" ];

    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # Packed weights present (scripts/pack-qwen4-vk.sh) or stay inactive.
    # unitConfig, not serviceConfig: Conditions belong in [Unit].
    unitConfig.ConditionPathExists = "${modelDir}/meta.json";
    # No wantedBy: the R9700 is a lease (./gpu-mode.nix). Only `gpu-mode`-aware
    # manual starts bring it up; `gpu-mode sd|game|off` stops it via
    # ai.strataEngineUnits (mkAfter below).
    wantedBy = [ ];

    serviceConfig = {
      Type = "simple";
      # Lease rule, mirroring Strata's `before_load` hook (./strata.nix): an
      # engine that wants 26.5 GiB of the card never starts next to sd-server.
      # In the normal llm mode (and at boot) sd-server is already stopped, so
      # this is a no-op there.
      ExecStartPre = [ "${pkgs.systemd}/bin/systemctl stop sd-server" ];
      ExecStart = "${py}/bin/python3 ${pkg}/share/qwen4-vk/server.py --model-dir ${modelDir} --shader-dir ${pkg}/share/qwen4-vk/shaders --max-ctx ${toString maxCtx} --host 127.0.0.1 --port ${toString port} --model-name qwen4-35b-a3b";
      Restart = "on-failure";
      RestartSec = "10s";

      # The same GPU-pin rule as the r9700 router wrapper and ./lfm3.nix:
      # without MESA_VK_DEVICE_SELECT the boot-VGA console iGPU sorts first as
      # Vulkan0, and the XDG_DATA_DIRS line is what makes the R9700's ICD
      # visible at all. Trailing `!` exposes ONLY the R9700 (1002:7551).
      Environment = [
        "XDG_DATA_DIRS=/run/opengl-driver/share"
        "MESA_VK_DEVICE_SELECT=1002:7551!"
        # The thinking cap this repo patches into the serve layer
        # (./qwen4-vk-package.nix): the engine has no thinking budget of its own,
        # `max_new_tokens` bounds the whole turn, and on agent traffic this model
        # uses all of it thinking. 0 = upstream's single, uncapped pass.
        "QWEN4_VK_THINKING_BUDGET=8000"
      ];

      # The engine mmaps the 20.5 GiB Engram + embed + DFlash2 codebooks
      # (MADV_RANDOM) and the server keeps slot files under /dev/shm — no
      # MemoryDenyWriteExecute-style sandbox: the shaders are loaded from
      # disk and the engine needs /dev/shm writes.
      NoNewPrivileges = true;
      # KV slot restore from SSD is documented at 0.07 s; give a cold load
      # (2.7 s measured) ample headroom under disk pressure.
      TimeoutStartSec = "5min";
    };
  };

  # NOTE: this unit is already in `ai.strataEngineUnits` — ./strata.nix builds
  # that list from the swap table (`[strata] ++ partners ++ ai.swapEngines`), so
  # the entry above is what makes `gpu-mode sd|game|off` stop it; naming it here
  # too would put the unit in the lease list twice.

  services.nginx.virtualHosts = {
    # ---- IP vhost (192.168.49.50): API-only prefix, like /lfm3/. ----
    # Scripts on the LAN: http://192.168.49.50/qwen4-vk/v1/chat/completions
    "192.168.49.50".locations = {
      "/qwen4-vk/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        recommendedProxySettings = true;
        extraConfig = ''
          rewrite ^/qwen4-vk/?(.*)$ /$1 break;
          proxy_read_timeout 600s;
          proxy_send_timeout 600s;
          proxy_buffering off;
          client_max_body_size 32m;
        '';
      };
    };

    # ---- Public subdomain: OpenAI API at the root, SSE unbuffered. ----
    # Allow-listed (lfm3/hass-rs pattern): LAN/VLAN10/WG/tailnet/hackspace-IPv6
    # only, then deny all — never remove the allow-list.
    "qwen4-vk.ai.chrisdell.info" = {
      useACMEHost = "ai.chrisdell.info";
      forceSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        recommendedProxySettings = true;
        extraConfig = ''
          proxy_read_timeout 600s;
          proxy_send_timeout 600s;
          proxy_buffering off;
          client_max_body_size 32m;
        '';
      };
      extraConfig = ''
        allow 127.0.0.1;
        allow ::1;
        allow 192.168.49.0/24;    # LAN
        allow 192.168.10.0/24;    # VLAN10
        allow 10.47.0.0/16;       # WireGuard
        allow 100.64.0.0/10;      # tailnet (headscale CGNAT range)
        allow 2a02:8010:6680:49::/64; # LAN's /64 — inside Zen's delegated /48,
                                       # a self-expiring row: if the delegation
                                       # ever really changes (verify first!), sweep
                                       # with hosts/grafton-router/networking/constants.nix
        allow 2001:8b0:1d14::/48; # leighhack's IPv6 /48 (HACKSPACE_IPV6_SUBNET)
        deny all;
      '';
    };
  };
}
