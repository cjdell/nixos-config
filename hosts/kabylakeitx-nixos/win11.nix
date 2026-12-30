{ pkgs, lib, ... }:

{
  # The RTX 2060 and its companion functions are in IOMMU group 1. Claim them
  # with VFIO at boot so the host NVIDIA driver cannot retain the card.
  boot.kernelModules = [ "vfio-pci" ];
  boot.kernelParams = [
    "vfio-pci.ids=10de:1f08,10de:10f9,10de:1ada,10de:1adb"
  ];

  virtualisation.libvirtd = {
    enable = true;
    qemu.package = pkgs.qemu_full;
  };

  programs.virt-manager.enable = true;
  environment.systemPackages = [ pkgs.virt-viewer ];

  # The card is owned by VFIO for win11-iot; the host CDI generator cannot
  # initialize while vfio-pci retains it.
  hardware.nvidia-container-toolkit.enable = lib.mkForce false;
}
