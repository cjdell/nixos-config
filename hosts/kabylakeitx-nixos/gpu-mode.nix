{
  pkgs,
  lib,
  ...
}:

# `gpu-mode` — one command that hands the RTX 2060 (6 GiB) to exactly one thing:
#
#   gpu-mode llm     Qwen4-35B-A3B on llama-server (llama-qwen4.service, ./llm.nix)
#   gpu-mode dory    Dory2.0-4B Q4_K_M (dory2.service, ./dory2.nix)
#   gpu-mode fah     Folding@home (./folding.nix)
#   gpu-mode         status: who holds the card right now
#   gpu-mode off     stop all tenants (also: free, game)
#
# The lease is enforced by which units are RUNNING. Both model units have no
# wantedBy — nothing loads at boot; only gpu-mode starts them, and gpu-mode
# waits until /health answers before declaring the URL live. Switching models
# stops the other model and fah-client outright (a lease, not a hint), so no
# tenant can re-grab VRAM mid-session; gpu-mode fah stops both and starts folding.
#
# No polkit: wheel is passwordless sudo on this host (common/system.nix),
# and the script calls /run/wrappers/bin/sudo.

{
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "gpu-mode" ''
      export PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.curl
          pkgs.gnugrep
          pkgs.systemd
        ]
      }:/run/wrappers/bin:/run/current-system/sw/bin
      exec ${pkgs.bash}/bin/bash ${./gpu-mode.sh} "$@"
    '')
  ];
}
