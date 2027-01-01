{
  config,
  pkgs,
  lib,
  ...
}:

{
  # The Precision 5520 has one Quadro M1200 function. Claim that function with
  # VFIO at boot; the host NVIDIA driver must not retain it once this is active.
  boot.kernelModules = [ "vfio-pci" ];
  boot.kernelParams = [
    "vfio-pci.ids=10de:13b6"
    "vfio-pci.disable_idle_d3=1"
    "kvmfr.static_size_mb=64"
  ];

  # Looking Glass uses the same KVMFR shared-memory path as the kabylake VM.
  boot.extraModulePackages = [ config.boot.kernelPackages.kvmfr ];
  boot.initrd.kernelModules = [ "kvmfr" ];

  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "kvmfr";
      text = ''
        SUBSYSTEM=="kvmfr", GROUP="kvm", MODE="0660", TAG+="uaccess"
      '';
      destination = "/etc/udev/rules.d/70-kvmfr.rules";
    })
  ];
  users.users.cjdell.extraGroups = [ "kvm" ];

  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      package = pkgs.qemu_full;
      verbatimConfig = ''
        namespaces = []
        cgroup_device_acl = [
          "/dev/null", "/dev/full", "/dev/zero",
          "/dev/random", "/dev/urandom",
          "/dev/ptmx", "/dev/kvm", "/dev/kqemu",
          "/dev/rtc", "/dev/hpet", "/dev/vfio/vfio",
          "/dev/kvmfr0"
        ]
      '';
    };
  };

  programs.virt-manager.enable = true;
  environment.systemPackages = [
    pkgs.virt-viewer
    pkgs.looking-glass-client
  ];

  # VFIO owns the card while the Windows VM is running, so the host container
  # toolkit cannot initialize its NVIDIA devices in that state.
  hardware.nvidia-container-toolkit.enable = lib.mkForce false;
}
