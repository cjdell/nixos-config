{
  config,
  lib,
  pkgs,
  ...
}:

# Recallium: memory server for AI agents (MCP + web UI + Postgres), rootful
# podman container. LLM processing runs on the Strata engine
# (Qwen3.8-Flash-Next on the R9700) via the /recallium-llm nginx proxy, i.e.
# the same backend https://strata.ai.chrisdell.info/ serves - see ./strata.nix
# and docs/recallium.md.
#
# nginx: owns the Recallium locations on the IP vhost (/recallium,
# /recallium-llm, /api/ catch-all, /recallium-mcp with CORS) plus the public
# recallium.ai.chrisdell.info (UI + REST at the root, no sub_filter needed)
# and recallium-mcp.ai.chrisdell.info subdomains.

let
  # The Recallium UI is an Express app that redirects its root to a *relative*
  # /ui path. Under the IP vhost's /recallium/ prefix those relative Locations
  # must be rewritten back under the prefix, and the app's HTML/JS emit
  # *absolute* /ui/... references (asset tags, chunk URLs, images, the router
  # basename) that proxy_redirect does NOT touch (headers only) — hence the
  # sub_filter body rewrites. On recallium.ai.chrisdell.info none of this is
  # needed: the app runs at the root where /ui/... resolves natively.
  recalliumUiLocation = {
    proxyPass = "http://127.0.0.1:9001";
    extraConfig = ''
      rewrite ^/recallium/?(.*)$ /$1 break;
      # Rewrite relative /ui Locations back under the /recallium prefix,
      # otherwise the browser follows the first hop to /ui and lands on
      # llama-swap (nginx's "/" location).
      proxy_redirect / /recallium/;
      # Rewrite absolute /ui/... references in the response body back under
      # /recallium, else the browser requests /ui/... and hits llama-swap's
      # UI instead.
      sub_filter_once off;
      sub_filter_types text/html text/css application/javascript;
      sub_filter /ui/ /recallium/ui/;
      sub_filter '"/ui"' '"/recallium/ui"';
      # LLM-backed UI requests can take minutes.
      proxy_read_timeout 600s;
      proxy_send_timeout 600s;
    '';
    recommendedProxySettings = true;
    proxyWebsockets = true;
  };

  # CORS for the MCP endpoint is handled by nginx, not the app: answer
  # OPTIONS preflights locally (the app 400s preflights from origins outside
  # its fixed CORS_ORIGINS) and stamp CORS headers on every response, echoing
  # the request origin so credentialed requests work too. The upstream's own
  # CORS headers are hidden to avoid duplicates. Shared by the IP vhost's
  # /recallium-mcp and the recallium-mcp.ai.chrisdell.info root.
  recalliumMcpLocation = {
    proxyPass = "http://127.0.0.1:8001/mcp";
    recommendedProxySettings = true;
    proxyWebsockets = true;
    extraConfig = ''
      proxy_hide_header Access-Control-Allow-Origin;
      proxy_hide_header Access-Control-Allow-Credentials;
      proxy_hide_header Access-Control-Allow-Methods;
      proxy_hide_header Access-Control-Allow-Headers;
      proxy_hide_header Access-Control-Expose-Headers;
      proxy_hide_header Access-Control-Max-Age;

      add_header Access-Control-Allow-Origin $cors_origin always;
      add_header Access-Control-Allow-Credentials true always;
      add_header Access-Control-Allow-Methods "GET, POST, OPTIONS, DELETE" always;
      add_header Access-Control-Allow-Headers $cors_request_headers always;
      add_header Access-Control-Expose-Headers "mcp-session-id" always;
      add_header Access-Control-Max-Age 600 always;

      if ($request_method = OPTIONS) {
        return 204;
      }

      # MCP tool calls run the local LLM; memory ops can exceed the 60s
      # default, and Streamable HTTP responses are SSE and must not be
      # buffered (else clients wait on the first event).
      proxy_read_timeout 600s;
      proxy_send_timeout 600s;
      proxy_buffering off;
    '';
  };

  # The public MCP vhost is mounted at `/`. Keeping `/mcp` in proxy_pass
  # there would make `/foo` become `/mcpfoo`; rewrite explicitly instead and
  # leave proxy_pass without a URI so nginx cannot normalize it ambiguously.
  recalliumMcpPublicLocation = recalliumMcpLocation // {
    proxyPass = "http://127.0.0.1:8001";
    extraConfig = recalliumMcpLocation.extraConfig + ''
      rewrite ^/$ /mcp break;
      rewrite ^/(.*)$ /mcp/$1 break;
    '';
  };
in
{
  # Self-heal the Recallium MCP endpoint. The app's MCP server intermittently
  # stops responding to /mcp (upstream bug, no fixed image yet), which clients
  # see as a "context server request timeout". POST an `initialize`; if two
  # consecutive checks fail, restart the container (volumes persist).
  #
  # The probe must never leave this unit failed: it is a oneshot triggered by a
  # timer whose OnBootSec has long passed, so it fires the instant it is started
  # — including during `switch-to-configuration`, alongside podman-recallium
  # itself. A curl exit 7 (nothing listening yet, the container is still booting)
  # used to kill the script under `set -e`, and a failed unit makes the whole
  # activation report `status 4` even though everything was applied.
  # ---- Recallium LLM shim: force chat_template_kwargs.enable_thinking=false --
  #
  # Recallium asks for max_tokens=2000 on every insight/enrichment call.
  # Strata's answer_room splits that into 1488 thinking + ~512 answer, so the
  # JSON answer is cut mid-object (finish_reason=length) and Recallium stores
  # the json_repair-patched result. Measured on the 2026-11-17 nightly run:
  # 25 of 25 truncated calls needed repair, ~87 s each, ~50 min of GPU time.
  #
  # The 2000 is compiled into the image (analysis_executor.cpython-313-*.so,
  # PROTECTED_BUILD=true; /api/config merely *displays* prompt_max_tokens), so
  # the request body is the only lever. With thinking off the whole budget
  # goes to the answer: complete JSON, no repair, a fraction of the decode.
  #
  # Transparent proxy: rewrites POST .../chat/completions bodies, streams
  # everything else (SSE included) through untouched.
  systemd.services.recallium-llm-shim = {
    description = "Recallium LLM shim (forces enable_thinking=false)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network.target" ];
    after = [ "network.target" ];
    environment.SHIM_LISTEN_PORT = "8090";
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${./recallium-llm-shim.py}";
      DynamicUser = true;
      Restart = "always";
      RestartSec = 2;
    };
  };

  systemd.services.recallium-healthcheck = {
    description = "Restart Recallium container if its MCP endpoint stops responding";
    serviceConfig = {
      Type = "oneshot";
    };
    path = [
      pkgs.curl
      pkgs.podman
    ];
    script = ''
      # A container that is down or still coming up is not a wedged MCP server:
      # start it and leave it alone. Recallium's entrypoint brings up Postgres
      # and runs migrations before /mcp answers, which takes the best part of a
      # minute, and restarting it mid-boot only pushes the answer further away.
      if ! podman inspect -f '{{.State.Running}}' recallium 2>/dev/null | grep -q true; then
        echo "Recallium container is not running; starting it"
        podman start recallium || true
        exit 0
      fi
      started=$(podman inspect -f '{{.State.StartedAt}}' recallium 2>/dev/null || true)
      started_epoch=$(date -d "$started" +%s 2>/dev/null || echo 0)
      age=$(( $(date +%s) - started_epoch ))
      if [ "$age" -lt 180 ]; then
        echo "Recallium container is ''${age}s old; not probing /mcp yet"
        exit 0
      fi

      mcp_code() {
        curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
          -X POST http://127.0.0.1:8001/mcp \
          -H 'Content-Type: application/json' -H 'Accept: application/json' \
          -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"healthcheck","version":"1"}}}' \
          || true
      }
      first=$(mcp_code)
      if [ "$first" != "200" ]; then
        sleep 10
        second=$(mcp_code)
        if [ "$second" != "200" ]; then
          echo "Recallium MCP endpoint unhealthy (HTTP ''${first}, then ''${second}); restarting container"
          podman restart recallium || true
        fi
      fi
      exit 0
    '';
  };

  systemd.timers.recallium-healthcheck = {
    description = "Periodic Recallium MCP health check";
    timerConfig = {
      OnBootSec = "5m";
      OnUnitActiveSec = "2m";
      Unit = "recallium-healthcheck.service";
    };
    wantedBy = [ "timers.target" ];
  };

  virtualisation.oci-containers.containers.recallium = {
    hostname = "recallium";
    image = "recalliumai/recallium:latest";
    autoStart = true;
    ports = [
      "8001:8000" # MCP API
      "9001:9000" # Web UI
      "5433:5432" # PostgreSQL
    ];
    volumes = [
      "/var/lib/recallium/data:/data"
      "/var/lib/recallium/wal:/wal"
      "/var/lib/recallium/documents:/documents"
      "/var/lib/recallium/secrets:/secrets"
    ];
    extraOptions = [
      # Rootful podman: resolve host.containers.internal / host.docker.internal
      # to the host so OLLAMA_BASE_URL reaches the ollama-bridge on 11434.
      "--add-host=host.containers.internal:host-gateway"
      "--add-host=host.docker.internal:host-gateway"
    ];
    environment = {
      OLLAMA_BASE_URL = "http://host.containers.internal:11434";
      OLLAMA_HOST = "http://host.containers.internal:11434";
      UI_BASE_URL = "http://192.168.49.50:9001";
      TZ = "UTC";
      LOG_LEVEL = "INFO";
      WORKERS = "2";
      RECALLIUM_EDITION = "community";
      ENVIRONMENT = "production";
      LOAD_SAMPLE_DATA = "false";
      DB_HOST = "localhost";
      DB_PORT = "5432";
      DB_USER = "recallium";
      DB_PASSWORD = "recallium_password";
      DB_NAME = "recallium_memories";
      VAULT_PATH = "/secrets";
      # Vault passphrase: change this if you care about the vault contents
      # (it encrypts provider API keys; with the local Ollama provider there
      # are none). Generate a new one with `head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'`.
      VAULT_PASSPHRASE = "98ea4892878998a3badd3177a9d4ca61e33745a4ad074697";
      MINIME_VAULT_KEY = "98ea4892878998a3badd3177a9d4ca61e33745a4ad074697";
      EMBEDDING_DEVICE = "cpu";
      EMBEDDING_MODEL = "nomic-ai/nomic-embed-text-v1.5";
      EMBEDDING_DIM = "768";
      TRUST_REMOTE_CODE = "1";
      MEMORY_PROCESSOR_MIN_WORKERS = "2";
      MEMORY_PROCESSOR_MAX_WORKERS = "8";
      CORS_ORIGINS = ''["http://localhost:9001","http://127.0.0.1:9001","http://192.168.49.50:9001","http://192.168.49.50"]'';
    };
  };

  services.nginx = {
    # CORS maps for the MCP endpoint (see recalliumMcpLocation above). The
    # container's own CORSMiddleware only permits its fixed CORS_ORIGINS list
    # and answers 400 to preflights from any other origin, which breaks
    # browser-based MCP clients — nginx owns CORS here instead.
    appendHttpConfig = ''
      map $http_origin $cors_origin {
        default $http_origin;
        "" "*";
      }
      map $http_access_control_request_headers $cors_request_headers {
        default $http_access_control_request_headers;
        "" "content-type, accept, mcp-protocol-version, mcp-session-id, authorization";
      }
    '';

    virtualHosts = {
      # ---- IP vhost (192.168.49.50): the path-based /recallium* layout. ----

      "192.168.49.50".locations = {
        "= /recallium" = {
          return = "301 /recallium/";
        };

        "/recallium/" = recalliumUiLocation;

        # Stable LLM endpoint for Recallium's OpenAI provider (container's
        # base_url in llm_provider_accounts id 3 is fixed at
        # http://host.containers.internal/recallium-llm). The prefix is
        # rewritten to /v1/ and proxied to recallium-llm-shim (:8090), which
        # adds chat_template_kwargs.enable_thinking=false and forwards to the
        # model server on loopback (:8080 - whichever of ./strata.nix /
        # ./avalon.nix ../default.nix imports) - the same upstream as the
        # strata.ai.chrisdell.info vhost, reached directly instead of
        # hairpinning through TLS and the public IPv6 address. Nothing in the
        # container's DB has to change: llama-server ignores the requested
        # model name, so the stale `Qwen3-4B-Instruct-2507-Q4_K_M` in
        # llm_provider_configs still works (verified 2026-11-04: a
        # /v1/chat/completions with an unknown model returns the loaded
        # qwen3.8-flash-next).
        #
        # Why the shim exists: max_tokens=2000 is compiled into Recallium and
        # Strata spends 1488 of it thinking, so every insight JSON came back
        # truncated (25/25 needed json_repair on 2026-11-17). Thinking off
        # gives the whole budget to the answer. See recallium-llm-shim.py.
        "/recallium-llm/" = {
          proxyPass = "http://127.0.0.1:8090";
          extraConfig = ''
            rewrite ^/recallium-llm/?(.*)$ /v1/$1 break;
            # llama-server's DNS-rebinding guard (httplib + CDM delay) refuses
            # or stalls any Host it was not told about - from the container
            # that would be host.containers.internal. The upstream IS loopback,
            # so name it: 127.0.0.1 is allowed by default.
            proxy_set_header Host 127.0.0.1;
            # The rest of recommendedProxySettings, spelled out - NOT via
            # recommendedProxySettings itself: its include re-sets
            # `proxy_set_header Host $host`, nginx then sends TWO Host lines,
            # and llama.cpp's httplib answers the duplicate with a bare 400
            # (Content-Length: 0). Strata's aiohttp tolerated the duplicate,
            # so this only broke when :8080 moved to Avalon on 2026-11-04.
            # Verified: one Host line (any name) = 200, two = 400.
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            # LLM calls can take minutes: the engine serves ONE slot
            # (--parallel 1), so a Recallium metadata extraction can queue
            # behind a full-length interactive request before it is even
            # prefilled. Match the root LLM location's timeout.
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
            # A memory-processing prompt carries the whole session; nginx's
            # 1 MiB default body cap would 413 a large-context extraction
            # before the engine sees it (Strata's own cap was 32 MiB).
            client_max_body_size 32m;
          '';
          recommendedProxySettings = false;
        };

        # The Recallium UI derives its API base URL from the page's origin
        # (apiUrl = protocol + "//" + window.location.host in its bundle), so
        # when served via this host it calls http://192.168.49.50/api/...
        # Catch-all for the Recallium REST API: its UI uses /api/memories,
        # /api/projects, /api/setup, /api/providers, /api/documents — none of
        # which collide with the llama-swap paths carved out in llama-swap.nix.
        # Forward to the container's UI port, which serves the same API as the
        # 8001 port.
        "/api/" = {
          proxyPass = "http://127.0.0.1:9001";
          recommendedProxySettings = true;
          extraConfig = ''
            # LLM-backed UI requests can take minutes.
            proxy_read_timeout 600s;
            proxy_send_timeout 600s;
          '';
        };

        # Recallium MCP endpoint (MCP clients: http://192.168.49.50/recallium-mcp)
        "/recallium-mcp" = recalliumMcpLocation;
      };

      # ---- Public subdomains ----

      # Recallium UI + REST API at the root — no /recallium prefix, so no
      # sub_filter (the app runs at the root where its /ui redirect and asset
      # paths resolve natively, and the UI derives its API base from the page
      # origin, i.e. https://recallium.ai.chrisdell.info/api/...).
      "recallium.ai.chrisdell.info" = {
        useACMEHost = "ai.chrisdell.info";
        forceSSL = true;
        locations."/" = {
          proxyPass = "http://127.0.0.1:9001";
          recommendedProxySettings = true;
          proxyWebsockets = true;
          extraConfig = ''
            # LLM-backed UI requests can take minutes.
            proxy_read_timeout 600s;
            proxy_send_timeout 600s;
          '';
        };
      };

      # Recallium MCP endpoint (Streamable HTTP). Same CORS handling as the
      # shared /recallium-mcp location.
      "recallium-mcp.ai.chrisdell.info" = {
        useACMEHost = "ai.chrisdell.info";
        forceSSL = true;
        locations."/" = recalliumMcpPublicLocation;
      };
    };
  };
}
