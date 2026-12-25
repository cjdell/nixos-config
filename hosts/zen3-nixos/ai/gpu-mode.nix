{
  config,
  lib,
  pkgs,
  ...
}:
let
  defaultSwapEngine =
    if config.ai.defaultSwapEngine == null then
      null
    else
      lib.findFirst (e: e.id == config.ai.defaultSwapEngine) null config.ai.swapEngines;
  defaultUnit = if defaultSwapEngine == null then "strata" else defaultSwapEngine.unit;
in

# `gpu-mode` — one command that hands the R9700 to exactly one thing:
#
#   gpu-mode llm     the default LLM lane (Radiance here; nothing loads at boot)
#   gpu-mode sd      the Flux-schnell sd-server (./sd-server.nix)
#   gpu-mode game    stop everything, 32 GiB of VRAM free for gaming
#   gpu-mode         status: who holds the card right now
#
# The lease is enforced by which units are RUNNING: no engine has wantedBy
# (./strata.nix) — nothing loads at boot; only gpu-mode or a swap request
# starts one, and gpu-mode waits for the model to actually load. sd-server
# deliberately has none (./sd-server.nix) — only gpu-mode starts it. If an LLM reload ever lands next to a running sd lease,
# Strata's `before_load` hook stops sd-server first (./strata.nix), so the
# two never fight over VRAM. See ./gpu-mode.sh for the script's own
# documentation.
#
# No polkit is needed: sudo is passwordless for wheel on this host
# (common/system.nix), and the script calls /run/wrappers/bin/sudo.

{
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "gpu-mode" ''
      export PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.curl
          pkgs.gnugrep
          pkgs.gnused
          pkgs.rocmPackages.amdsmi
          pkgs.systemd
        ]
      }:/run/setuid-programs
      # The LLM engine units, straight from the Nix list that generates them
      # (./strata.nix: ai.strataEngineUnits, primary first). The swap shim can
      # run one engine per selectable model, so the lease has to stop ALL of
      # them — hardcoding "strata strata-second" here is how a third model
      # would silently survive 'gpu-mode sd|game' and re-grab the card.
      export GPU_MODE_LLM_UNITS="${lib.concatStringsSep " " config.ai.strataEngineUnits}"
      export GPU_MODE_DEFAULT_UNIT="${defaultUnit}"
      exec ${pkgs.bash}/bin/bash ${./gpu-mode.sh} "$@"
    '')
  ];

  # The directory gpu-mode writes its lease marker into (/var/lib/gpu-mode/lease
  # = llm|sd|game), which ./strata-swap.py reads before the virtual model
  # `r9700-current` is allowed to load an engine. Created at boot so the file
  # exists before the first switch.
  systemd.tmpfiles.rules = [
    "d /var/lib/gpu-mode 0755 root root - -"
  ];
}
