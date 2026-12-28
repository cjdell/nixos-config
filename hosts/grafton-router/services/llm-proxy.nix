{ config, pkgs, ... }:

let
  proxyScript = pkgs.writeText "llm-proxy.py" (builtins.readFile ./llm-proxy.py);
in
{
  # Shared public-facade key, encrypted in hosts/grafton-router/secrets. The
  # service receives it as a credential, not as a command-line argument or a
  # plaintext Nix setting. Rotate it if this endpoint becomes widely used.
  sops.secrets.llm_proxy_api_key = {
    sopsFile = ../secrets/llm-proxy.yaml;
    owner = "root";
    mode = "0400";
  };

  systemd.services.llm-proxy = {
    description = "Authenticated single-model facade for llm.ai.chrisdell.info";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${proxyScript}";
      LoadCredential = "llm_proxy_api_key:${config.sops.secrets.llm_proxy_api_key.path}";
      Restart = "always";
      RestartSec = 3;
      DynamicUser = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
    };
  };

  # The chrisdell.info certificate already includes *.chrisdell.info. DNS for
  # llm.chrisdell.info is maintained by the r53-ddns-llm-chrisdell unit in
  # ../http.nix; it points this name at the router, not at zen3.
  services.nginx.virtualHosts."llm.chrisdell.info" = {
    useACMEHost = "chrisdell.info";
    forceSSL = true;

    locations."/" = {
      proxyPass = "http://127.0.0.1:18080";
      recommendedProxySettings = true;

      extraConfig = ''
        # Chat completions are SSE streams; do not buffer them at the edge.
        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        client_max_body_size 32m;
      '';
    };
  };
}
