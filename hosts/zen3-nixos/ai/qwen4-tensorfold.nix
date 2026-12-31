# Qwen4-35B-A3B through TensorFold's HIP server, the maximum-throughput
# single-R9700 lane. This is an additional swap option; every existing model
# and the current default stay exactly as they were.
#
# Upstream recipe: jayleaton/qwen4-35b-a3b-tensorfold @ d2c71fae, TensorFold
# c05d9ff3b8 + r9700/patches/hip 0001-0024 (tree a04755176f35), Zig 0.17.0.
# The public checkpoint is jayleaton/Qwen4-35B-A3B-EXL3-4.36bpw-v3 @ 48f20705
# (Apache-2.0). The DFlash2 drafter is reused from the existing qwen4-vk data
# directory; upstream declares no licence for that drafter, so do not
# redistribute it. Use --mtp-drafts 3 instead if you want the license-free path.
#
# The unit is swap-only (no wantedBy): llm-router starts it on a model mismatch,
# and ai.strataEngineUnits adds it to the gpu-mode lease stop list. kind =
# "tensorfold" uses the router's health-only readiness/drain dialect after the
# server has loaded the model. Port 8106 is the next free hand-picked slot.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  pkg = pkgs.callPackage ./qwen4-tensorfold-package.nix { };
  rocm10 = pkgs.callPackage ./rocm10-runtime.nix { };
  port = 8106;
  modelDir = "/home/cjdell/Models/Qwen4-TensorFold";
  drafterDir = "/models-nvme/qwen4-vk/models/Qwen4-35B-A3B-Dflash2";
  maxCtx = 131072;
in
{
  ai.swapEngines = [
    {
      id = "qwen4-35b-a3b-tensorfold";
      unit = "qwen4-tensorfold";
      port = port;
      # TensorFold wants essentially the whole card for the EXL3 weights and
      # prompt cache. Wait for the previous engine to release it.
      vramMinMiB = 30000;
      kind = "tensorfold";
      maxCtx = maxCtx;
    }
  ];

  systemd.services.qwen4-tensorfold = {
    description = "Qwen4-35B-A3B EXL3 + DFlash2 on the R9700 (TensorFold maximum-throughput lane)";
    documentation = [ "https://github.com/jayleaton/qwen4-35b-a3b-tensorfold" ];
    unitConfig.ConditionPathExists = [
      "${modelDir}/config.json"
      "${modelDir}/model-00001-of-00003.safetensors"
      "${modelDir}/model-00002-of-00003.safetensors"
      "${modelDir}/model-00003-of-00003.safetensors"
      "${modelDir}/model-vision.safetensors"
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
      ExecStart = "${pkg}/bin/tensorfold-native serve ${modelDir} --name qwen4-35b-a3b-tensorfold --host 127.0.0.1 --port ${toString port} --no-update-check --context ${toString maxCtx} --parallel 1 --policy exl3_int8=on,hc_i8=on,head_screen=on --vision --prompt-cache-gib 4 --drafter ${drafterDir} --drafter-bits 4";
      Restart = "on-failure";
      RestartSec = "10s";

      # ROCm 10's libamdhip64.so carries NEEDED libstdc++.so.6 and
      # libgcc_s.so.1, which the rocm10 layer does not ship (the Ubuntu base
      # image does) and NixOS does not have in its default dirs. Without the
      # gcc lib dir the engine's dlopen fails and it refuses with the
      # misleading "HIP device 0 is not a GPU this engine supports". The two
      # decoder libs are what --vision dlopens for image inputs. The engine
      # pins libturbojpeg to exactly 3.1.4.1 and the pinned nixpkgs ships
      # 3.2.1, so JPEG inputs stay refused (the dir is kept so a future nixpkgs
      # that carries 3.1.4.1 starts working with no change); libwebp 1.6.0
      # matches and WebP works. PDF inputs additionally want PDFium, which
      # NixOS does not package outside chromium; that input type stays
      # unavailable on this lane.
      Environment = [
        "HIP_VISIBLE_DEVICES=0"
        "TENSORFOLD_HIP=${rocm10}/lib/libamdhip64.so"
        "LD_LIBRARY_PATH=${rocm10}/lib:${pkgs.stdenv.cc.cc.lib}/lib:${lib.getLib pkgs.libjpeg_turbo}/lib:${pkgs.libwebp}/lib"
      ];
      LimitMEMLOCK = "infinity";

      # The checkpoint is fetched by scripts/fetch-qwen4-tensorfold.sh. The
      # drafter already exists from the qwen4-vk lane; no second copy is made.
      TimeoutStartSec = "30min";
      TimeoutStopSec = "120s";
    };
  };

  services.nginx.virtualHosts."192.168.49.50".locations."/qwen4-tensorfold/" = {
    proxyPass = "http://127.0.0.1:${toString port}";
    extraConfig = ''
      rewrite ^/qwen4-tensorfold/?(.*)$ /$1 break;
      # TensorFold's DNS-rebinding guard refuses any Host that is not loopback
      # or an --allowed-host name (the router's own proxy sends 127.0.0.1 and
      # passes). The upstream IS loopback, so name it — and NOT via
      # recommendedProxySettings for the rest: its include re-sets
      # `proxy_set_header Host $host`, nginx then sends TWO Host lines, and
      # the guard counts Host headers and 403s anything but exactly one
      # loopback one (same trap, documented in ./recallium.nix).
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
