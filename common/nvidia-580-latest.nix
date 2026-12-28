{
  config,
  lib,
  pkgs,
  ...
}:

{
  # Maxwell/Pascal/Volta cards use the legacy 580 branch. The fleet nixpkgs pin
  # still carries 580.196.07; use the latest compatible release here without
  # changing the package set for every other host.
  hardware.nvidia.package = lib.mkForce (
    config.boot.kernelPackages.nvidiaPackages.mkDriver {
      version = "580.196.11";
      sha256_64bit = "sha256-/8mehS0xzA0B0kajU3TI/xgDW0rbMo6tTNBu+HjaxX4=";
      sha256_aarch64 = "sha256-OEmotMtzovJ/jjGL6z+Dm9ClpbVqyS89yykymgvGzAQ=";
      openSha256 = "sha256-A2N5vzN2ytANW/XN7JxdnGeGK3hl/TTJTwr7NdUPg+E=";
      settingsSha256 = "sha256-ofNYUxXGOtC5F1X1C04pd/3JFV931ovWDatkiId9nzA=";
      persistencedSha256 = "sha256-cb0YHUtOg7LCXVzfak6j567DW2SN3tTReFMOL/QT7Zc=";
      patches = [
        (pkgs.fetchpatch {
          url = "https://raw.githubusercontent.com/NixOS/nixpkgs/df3dbed0574207719c72069a6cbb8d0da02c5b61/pkgs/os-specific/linux/nvidia-x11/legacy580-compat.patch";
          hash = "sha256-wQsyjR7lay0em10PDfs5CutpJ93lqQvtq3X0IvogujA=";
        })
      ];
      # Keep the fleet's nvidia-smi workaround: patchelf must set rpath and
      # interpreter separately on the pristine binaries.
      postInstall = ''
        for b in nvidia-smi nvidia-cuda-mps-control nvidia-cuda-mps-server nvidia-debugdump nvidia-powerd; do
          if [ -e "$bin/origBin/$b" ]; then
            cp "$bin/origBin/$b" "$bin/bin/$b"
            chmod +w "$bin/bin/$b"
            patchelf --set-rpath "$out/lib:$libPath" "$bin/bin/$b"
            patchelf --interpreter "$(cat $NIX_CC/nix-support/dynamic-linker)" "$bin/bin/$b"
          fi
        done
      '';
    }
  );
}
