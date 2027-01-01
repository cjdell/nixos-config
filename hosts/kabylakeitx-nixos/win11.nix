{
  config,
  pkgs,
  lib,
  ...
}:

{
  # The RTX 2060 and its companion functions are in IOMMU group 1. Claim them
  # with VFIO at boot so the host NVIDIA driver cannot retain the card.
  boot.kernelModules = [ "vfio-pci" ];
  boot.kernelParams = [
    "vfio-pci.ids=10de:1f08,10de:10f9,10de:1ada,10de:1adb"
    "kvmfr.static_size_mb=64"
  ];

  # Looking Glass runs natively on Wayland. KVMFR gives the client a DMA-buf
  # shared-memory path instead of copying every frame through /dev/shm.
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

  # A small Wayland shell is enough for the Looking Glass client; no Plasma or
  # Xorg session is needed on this headless host.
  programs.labwc.enable = true;
  programs.xwayland.enable = false;
  services.greetd = {
    enable = true;
    useTextGreeter = true;
    settings = {
      initial_session = {
        command = "${pkgs.labwc}/bin/labwc";
        user = "cjdell";
      };
      default_session = {
        command = "${pkgs.tuigreet}/bin/tuigreet --time --asterisks --remember --cmd ${pkgs.labwc}/bin/labwc";
        user = "greeter";
      };
    };
  };
  home-manager.users.cjdell.wayland.windowManager.labwc = {
    enable = true;
    autostart = [ "${pkgs.looking-glass-client}/bin/looking-glass-client" ];
  };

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

  # The card is owned by VFIO for win11-iot; the host CDI generator cannot
  # initialize while vfio-pci retains it.
  hardware.nvidia-container-toolkit.enable = lib.mkForce false;
}
