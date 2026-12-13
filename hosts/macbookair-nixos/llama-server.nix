# llama-server service, backed by the Vulkan build of upstream llama.cpp.
#
# The package itself comes from the `llama-cpp-prism` flake input (see
# flake.nix) and is passed in via `specialArgs` as `llamaServerPackage`. That
# build uses the GGML Vulkan backend, which talks to Mesa's Honeykrisp driver
# on Asahi.
{
  config,
  lib,
  llamaServerPackage,
  ...
}:

let
  cfg = config.services.llama-server;

  # Parent directories of an absolute path, excluding "/" and the path itself.
  # Used to grant the service user traverse (`x`) access to the ancestors of a
  # readable path (e.g. a user's home directory) without granting read.
  parentDirs =
    path:
    let
      parts = lib.filter (p: p != "") (lib.splitString "/" path);
    in
    lib.genList (i: "/" + lib.concatStringsSep "/" (lib.take (i + 1) parts)) (lib.length parts - 1);

  # ACL rules granting the service user read access to `path`: its parent
  # directories get execute-only (traverse) entries, and the path itself is
  # granted read. Directories also get a default ACL so newly created models
  # inherit access, and `A` (set, not `A+`) recomputes the ACL mask so files
  # created with a restrictive umask become readable too.
  aclRulesFor =
    { path, dir }:
    let
      p = lib.removeSuffix "/" path;
      default = lib.optionalString dir ",d:u:${cfg.user}:rX";
    in
    map (d: "a+ ${d} - - - - u:${cfg.user}:X") (parentDirs p)
    ++ [ "A ${p} - - - - u:${cfg.user}:${if dir then "rX" else "r"}${default}" ];

  # Paths outside the service's state directory that it must be able to read.
  readPaths =
    lib.optionals (cfg.model != null) [
      {
        path = cfg.model;
        dir = false;
      }
    ]
    ++ lib.optionals (cfg.modelsDir != null) [
      {
        path = cfg.modelsDir;
        dir = true;
      }
    ]
    ++ map (path: {
      inherit path;
      dir = true;
    }) cfg.extraReadPaths;

  readPathRules = lib.concatMap aclRulesFor readPaths;

  flags = [
    "--host"
    cfg.host
    "--port"
    (toString cfg.port)
  ]
  ++ lib.optionals (cfg.model != null) [
    "--model"
    cfg.model
  ]
  ++ lib.optionals (cfg.modelsDir != null) [
    "--models-dir"
    cfg.modelsDir
  ]
  ++ lib.optionals (cfg.modelsPreset != null) [
    "--models-preset"
    cfg.modelsPreset
  ]
  ++ lib.optionals (cfg.modelsMax != null) [
    "--models-max"
    (toString cfg.modelsMax)
  ]
  ++ lib.optionals (!cfg.modelsAutoload) [ "--no-models-autoload" ]
  ++ lib.optionals (cfg.contextSize != null) [
    "--ctx-size"
    (toString cfg.contextSize)
  ]
  ++ lib.optionals (cfg.gpuLayers != null) [
    "--gpu-layers"
    (toString cfg.gpuLayers)
  ]
  ++ lib.optionals (cfg.threads != null) [
    "--threads"
    (toString cfg.threads)
  ]
  ++ lib.optionals (cfg.apiKey != null) [
    "--api-key"
    cfg.apiKey
  ]
  ++ lib.optionals (!cfg.webui) [ "--no-webui" ]
  ++ cfg.extraFlags;
in
{
  options.services.llama-server = {
    enable = lib.mkEnableOption "the llama.cpp HTTP inference server (llama-server)";

    package = lib.mkOption {
      type = lib.types.package;
      default = llamaServerPackage;
      defaultText = lib.literalExpression "llama-cpp-prism.packages.\${system}.vulkan";
      description = "llama.cpp build providing the `llama-server` binary.";
    };

    model = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/llama-cpp/models/model.gguf";
      description = ''
        Path to a single GGUF model to serve (`--model`). Mutually exclusive
        with {option}`services.llama-server.modelsDir`. The service is only
        started once this file exists, so it is safe to enable before the
        model has been downloaded.
      '';
    };

    modelsDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/alice/Models";
      description = ''
        Directory of GGUF models to serve in router mode (`--models-dir`). The
        router scans the directory and loads models on demand, exposing them
        through the `/v1/models` API and a model picker in the Web UI.
        Mutually exclusive with {option}`services.llama-server.model`.
      '';
    };

    modelsPreset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Path to an INI file with per-model presets (`--models-preset`).";
    };

    modelsMax = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = null;
      description = ''
        Maximum number of models the router keeps loaded at once
        (`--models-max`). `null` uses the llama.cpp default (4); `0` means
        unlimited.
      '';
    };

    modelsAutoload = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether the router loads models automatically (`--models-autoload`).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Address to listen on. Use `0.0.0.0` to expose the API on the LAN /
        tailnet (consider setting {option}`services.llama-server.apiKey` and
        {option}`services.llama-server.openFirewall` when doing so).
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Port to listen on.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open {option}`services.llama-server.port` in the firewall.";
    };

    contextSize = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Context window size (`--ctx-size`). `null` uses the model default.";
    };

    gpuLayers = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = 999;
      description = ''
        Number of layers to offload to the GPU (`--gpu-layers`). The default
        offloads every layer, which is normally what you want on the unified
        memory of Apple Silicon.
      '';
    };

    threads = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Number of CPU threads to use (`--threads`). `null` lets llama.cpp choose.";
    };

    apiKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Bearer token required by clients (`--api-key`).";
    };

    webui = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Serve the built-in browser UI.";
    };

    extraFlags = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "--jinja"
        "--flash-attn"
      ];
      description = "Extra command-line flags passed to `llama-server`.";
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        HK_SYSMEM = "12884901888";
      };
      description = ''
        Extra environment variables for the service. On Asahi's Honeykrisp
        Vulkan driver, `HK_SYSMEM` (in bytes) overrides the size of the GPU
        memory heap the driver advertises; otherwise the driver only reports
        half of system memory to avoid swapping. Raising it lets llama.cpp
        offload larger context windows, at the risk of paging to disk.
      '';
    };

    extraReadPaths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/home/alice/Models" ];
      description = ''
        Extra absolute paths the service user must be able to read, for
        example a model directory inside a user's home. POSIX ACLs are set up
        so the service user can traverse the path's parent directories
        (execute-only, without listing them) and read the path itself, even
        when a parent such as `/home/alice` is mode `0700`. A default ACL is
        installed so files created later (e.g. newly downloaded models) are
        readable without further changes, and the ACLs are re-applied on every
        boot to cover files created with a restrictive umask. This replaces
        any pre-existing ACLs on the given paths.
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "llama-cpp";
      description = "User the server runs as.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "llama-cpp";
      description = "Group the server runs as.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.model != null) != (cfg.modelsDir != null);
        message = "services.llama-server: set exactly one of `model` (single model) or `modelsDir` (router mode).";
      }
    ];

    users.groups.${cfg.group} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = "/var/lib/llama-cpp";
      # `render`/`video` grant access to /dev/dri/renderD128 so the Vulkan
      # backend can use the GPU.
      extraGroups = [
        "video"
        "render"
      ];
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/llama-cpp 0750 ${cfg.user} ${cfg.group} - -"
      "d /var/lib/llama-cpp/models 0750 ${cfg.user} ${cfg.group} - -"
    ]
    ++ readPathRules;

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];

    systemd.services.llama-server = {
      description = "llama.cpp server (Vulkan)";
      documentation = [ "https://github.com/ggml-org/llama.cpp" ];
      wantedBy = [ "multi-user.target" ];
      after = [
        "network.target"
        "systemd-tmpfiles-setup.service"
      ];
      # Don't wedge in a failed state before a model / models directory has
      # been put in place.
      unitConfig.ConditionPathExists = if cfg.model != null then cfg.model else cfg.modelsDir;

      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = "/var/lib/llama-cpp";
        Environment = lib.mapAttrsToList (name: value: "${name}=${value}") cfg.environment;
        ExecStart = lib.escapeShellArgs ([ "${cfg.package}/bin/llama-server" ] ++ flags);
        Restart = "on-failure";
        RestartSec = 5;

        # Modest hardening that stays compatible with an arbitrary model path.
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "full";
        ReadWritePaths = [ "/var/lib/llama-cpp" ];
      };
    };
  };
}
