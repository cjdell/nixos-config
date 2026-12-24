{ lib, pkgs, ... }:

let
  # Ocak v0.17.0 is the first release with the Intel integrated-GPU prompt
  # fixes. The release archive is unpacked without a Rust build; the service
  # supplies the Nix Vulkan loader through LD_LIBRARY_PATH because the
  # prebuilt binary deliberately dlopens libvulkan.so.1.
  ocakArchive = pkgs.fetchurl {
    url = "https://github.com/Mechres/ocak/releases/download/v0.17.0/ocak-v0.17.0-x86_64-linux.tar.gz";
    hash = "sha256-R3QP30aOSUJVj0WoImYYsZjNfnDwe3yqO7foiBhmCMU=";
  };
  ocak = pkgs.runCommand "ocak-v0.17.0" { } ''
    mkdir -p $out/bin
    tar -xzf ${ocakArchive} -C $TMPDIR
    install -m755 $TMPDIR/ocak $out/bin/ocak
    install -m755 $TMPDIR/ocakd $out/bin/ocakd
  '';
  # A zero preset value disables Ocak's idle GPU release. Without this, the
  # default 120 s timeout would unload Qwen4 between agent turns.
  ocakPresets = pkgs.writeText "ocak-models-preset.ini" ''
    version = 1

    [*]
    sleep-idle-seconds = 0
  '';
in
{
  environment.systemPackages = [ ocak ];

  systemd.services.ocakd = {
    description = "Ocak Qwen4 Vulkan LLM server (alderlake-thinkpad Iris Xe)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];

    environment = {
      LD_LIBRARY_PATH = lib.makeLibraryPath [
        pkgs.vulkan-loader
        pkgs.stdenv.cc.cc.lib
      ];
      RUST_LOG = "info";
    };

    serviceConfig = {
      User = "cjdell";
      Group = "users";
      WorkingDirectory = "/home/cjdell/Models";
      ExecStart = "${ocak}/bin/ocakd --host 127.0.0.1 --port 8090 --gpu Iris --models-dir /home/cjdell/Models --presets ${ocakPresets} --sleep-idle-seconds 0 --max-ctx 131072";
      Restart = "always";
      RestartSec = 3;
    };
  };
}
