{
  llamaCppPkgs,
  ...
}:

# Marlin-4B on the RX 580 — the box's second, small LLM lane.
#
# The RX 580 (Ellesmere, PCI 1002:67df) is the CONSOLE GPU and is not part of
# the R9700 gpu-mode lease. The trailing ! in MESA_VK_DEVICE_SELECT exposes
# only this card, so this process cannot allocate on the R9700. It uses the
# same upstream Vulkan llama.cpp build as lfm3.nix; gfx803 is not supported by
# the ROCm/HIP path.
#
# Marlin-4B is SimeronAI's Qwen3.5-4B fine-tune with recurrent KV memory
# (Apache-2.0). The Q4_K_M GGUF is 2.55 GiB. A 64K context with q8_0 KV and
# Flash Attention fits on the 4 GiB card after LFM3 is stopped; LFM3's 131K
# context and Marlin cannot coexist, so marlin is the boot-time RX 580 lane
# and lfm3 remains a manual fallback. The R9700/Strata lease is untouched.
#
# The reasoning flags follow the model card: a concise system prompt can be
# supplied by clients, while the server caps thinking at 512 tokens and uses
# ngram speculative drafting. No server-side tools are enabled.

let
  models = "/home/cjdell/Models";
  marlinId = "marlin-4b";
  marlinContext = 65536;
  marlinLocation = {
    proxyPass = "http://127.0.0.1:8088";
    recommendedProxySettings = true;
    extraConfig = ''
      proxy_read_timeout 600s;
      proxy_send_timeout 600s;
      proxy_buffering off;
      client_max_body_size 16m;
    '';
  };
in
{
  # A second-card lane, not an R9700 swap target: llm-router routes this id
  # directly to :8088 and never stops it during an R9700 lease switch.
  ai.swapEngines = [
    {
      id = marlinId;
      unit = "marlin";
      port = 8088;
      vramMinMiB = 0;
      kind = "llama";
      maxCtx = marlinContext;
      always = true;
    }
  ];

  systemd.services.marlin = {
    description = "llama.cpp Vulkan server (Marlin-4B) on the RX 580 (console GPU)";
    documentation = [ "https://huggingface.co/SimeronAI/Marlin-4B" ];
    after = [ "network.target" ];
    wantedBy = [ "multi-user.target" ];

    environment = {
      XDG_DATA_DIRS = "/run/opengl-driver/share";
      MESA_VK_DEVICE_SELECT = "1002:67df!";
    };

    unitConfig.ConditionPathExists = [ "${models}/Marlin-4B-Q4_K_M.gguf" ];

    serviceConfig = {
      ExecStart = ''
        ${llamaCppPkgs.vulkan}/bin/llama-server \
          --model ${models}/Marlin-4B-Q4_K_M.gguf \
          --device Vulkan0 \
          --n-gpu-layers 99 --ctx-size ${toString marlinContext} \
          -fa on -ctk q8_0 -ctv q8_0 \
          --reasoning-format deepseek --reasoning-budget 512 \
          --spec-type ngram-simple --temp 0 --parallel 1 \
          --host 127.0.0.1 --port 8088 --alias ${marlinId}
      '';
      TimeoutStartSec = "5min";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  services.nginx.virtualHosts = {
    "192.168.49.50".locations."/marlin/" = {
      proxyPass = "http://127.0.0.1:8088";
      recommendedProxySettings = true;
      extraConfig = ''
        rewrite ^/marlin/?(.*)$ /$1 break;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        proxy_buffering off;
        client_max_body_size 16m;
      '';
    };

    # Keep the agent API off the anonymous internet; the LAN/tailnet allowlist
    # matches the other llama.cpp lanes.
    "marlin.ai.chrisdell.info" = {
      useACMEHost = "ai.chrisdell.info";
      forceSSL = true;
      locations."/" = marlinLocation;
      extraConfig = ''
        allow 127.0.0.1;
        allow ::1;
        allow 192.168.49.0/24;
        allow 192.168.10.0/24;
        allow 10.47.0.0/16;
        allow 100.64.0.0/10;
        allow 2a02:8010:6680:49::/64;
        allow 2001:8b0:1d14::/48;
        deny all;
      '';
    };
  };
}
