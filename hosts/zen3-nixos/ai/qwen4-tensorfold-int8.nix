# Qwen4-35B-A3B INT8 lane: the same TensorFold engine on the faster
# EXL3-INT8 checkpoint. An additional swap option next to
# ./qwen4-tensorfold.nix (4.36 bpw, with vision); the default model and
# every existing lane stay exactly as they were.
#
# Text-only, deliberately: the INT8 repo's shards carry the vision tower
# as f16 (vision_bits 6 quantization) and the engine's HIP tower loader
# requires bf16 (qwen_cuda_weights.zig, ck.expect .bf16 — f16 fails with
# UnexpectedTensor); the repo ships no bf16 vision sidecar and its index
# maps the f16 tensors into the shards, so --vision cannot load without a
# shard repack. Image inputs stay on the 4.36 lane. Text decode is the
# point of this lane anyway: measured here 2026-12-31, 257.9 tok/s code /
# 277.0 edit with DFlash2 vs 234.4 / 236.6 on the 4.36 lane (+10% / +17%),
# greedy-SHA stable across all runs and identical with drafting off.
#
# Checkpoint: kusuriya-labs/Qwen4-35B-A3B-EXL3-INT8-4bpw @ d1dd450e
# (Apache-2.0). Fetch with scripts/fetch-qwen4-tensorfold.sh --int8: the
# repo ships neither the PLE ngram table nor a root chat template, both of
# which the engine requires, so that mode hard-links the ngram table from
# the 4.36 lane (identical PLE geometry between the two checkpoints, and
# the table is unquantized source data — zero extra disk) and copies the
# root template from the repo's own tokenizer-compat/ directory.
#
# Swap-only (no wantedBy): llm-router starts it on a model mismatch, and
# ai.strataEngineUnits adds it to the gpu-mode lease stop list. kind =
# "tensorfold" uses the router's health-only readiness/drain dialect.
# Port 8107: roster 8091 strata .. 8106 tensorfold, 8107 here.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  pkg = pkgs.callPackage ./qwen4-tensorfold-package.nix { };
  rocm10 = pkgs.callPackage ./rocm10-runtime.nix { };
  port = 8107;
  modelDir = "/home/cjdell/Models/Qwen4-TensorFold-INT8";
  drafterDir = "/models-nvme/qwen4-vk/models/Qwen4-35B-A3B-Dflash2";
  maxCtx = 262144;
in
{
  ai.swapEngines = [
    {
      id = "qwen4-35b-a3b-tensorfold-int8";
      unit = "qwen4-tensorfold-int8";
      port = port;
      # The INT8 weights plus prompt cache want essentially the whole card.
      # Wait for the previous engine to release it.
      vramMinMiB = 30000;
      kind = "tensorfold";
      maxCtx = maxCtx;
    }
  ];

  systemd.services.qwen4-tensorfold-int8 = {
    description = "Qwen4-35B-A3B EXL3-INT8 + DFlash2 on the R9700 (TensorFold fast text-only lane)";
    documentation = [ "https://github.com/jayleaton/qwen4-35b-a3b-tensorfold" ];
    unitConfig.ConditionPathExists = [
      "${modelDir}/config.json"
      "${modelDir}/model-00001-of-00003.safetensors"
      "${modelDir}/model-00002-of-00003.safetensors"
      "${modelDir}/model-00003-of-00003.safetensors"
      "${modelDir}/ngram_embedding.safetensors"
      "${modelDir}/model.safetensors.index.json"
      "${modelDir}/tokenizer.json"
      "${modelDir}/tokenizer_config.json"
      "${modelDir}/chat_template.jinja"
      "${drafterDir}/model.safetensors"
    ];

    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ ];

    serviceConfig = {
      Type = "simple";
      ExecStartPre = [ "${pkgs.systemd}/bin/systemctl stop sd-server" ];
      # No --vision: see the header. Everything else mirrors the 4.36 lane
      # exactly (same policy, same drafter, same context).
      ExecStart = "${pkg}/bin/tensorfold-native serve ${modelDir} --name qwen4-35b-a3b-tensorfold-int8 --host 127.0.0.1 --port ${toString port} --no-update-check --context ${toString maxCtx} --parallel 1 --policy exl3_int8=on,hc_i8=on,head_screen=on --prompt-cache-gib 4 --drafter ${drafterDir} --drafter-bits 4";
      Restart = "on-failure";
      RestartSec = "10s";

      # Same loader-path story as ./qwen4-tensorfold.nix: the gcc lib dir is
      # load-bearing (libamdhip64.so needs libstdc++/libgcc_s, and the
      # dlopen failure surfaces as "HIP device 0 is not a GPU this engine
      # supports"); the libjpeg-turbo/libwebp dirs are only what --vision
      # would dlopen, kept so a future bf16 vision fix needs no unit change.
      Environment = [
        "HIP_VISIBLE_DEVICES=0"
        "TENSORFOLD_HIP=${rocm10}/lib/libamdhip64.so"
        "LD_LIBRARY_PATH=${rocm10}/lib:${pkgs.stdenv.cc.cc.lib}/lib:${lib.getLib pkgs.libjpeg_turbo}/lib:${pkgs.libwebp}/lib"
      ];
      LimitMEMLOCK = "infinity";

      # The checkpoint is fetched by scripts/fetch-qwen4-tensorfold.sh --int8.
      # The drafter already exists from the qwen4-vk lane; no second copy.
      TimeoutStartSec = "30min";
      TimeoutStopSec = "120s";
    };
  };

  services.nginx.virtualHosts."192.168.49.50".locations."/qwen4-tensorfold-int8/" = {
    proxyPass = "http://127.0.0.1:${toString port}";
    extraConfig = ''
      rewrite ^/qwen4-tensorfold-int8/?(.*)$ /$1 break;
      # Same DNS-rebinding-guard trap as ./qwen4-tensorfold.nix: spell out the
      # proxy headers, never recommendedProxySettings (its include re-sets
      # Host $host and the guard 403s anything but exactly one loopback
      # Host header). The apex vhost references this vhost's locations, so
      # https://ai.chrisdell.info/qwen4-tensorfold-int8/ arrives for free.
      proxy_set_header Host 127.0.0.1;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_read_timeout 3600s;
      proxy_send_timeout 3600s;
      proxy_buffering off;
      client_max_body_size 32m;
    '';
    recommendedProxySettings = false;
  };
}