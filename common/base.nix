# MODULE — NixOS module; in a machine's module list or a directory's imports, never read as data.
# Settings shared by every machine in this flake.
#
# Imported from `machines/<name>/configuration.nix`.  Keep the per-machine file
# to what genuinely differs: `system.stateVersion`, boot/kernel specifics
# (extra module packages, kernel params), hardware, networking and services.
#
# Everything below used to be copy-pasted in both configuration.nix files — the
# audit counted ~15 identical settings — so a change made on one machine silently
# did not happen on the other.
{
  imports = [
    ./nixbld.nix
    # A store path is read-only only against non-root, and a root Python process
    # imports straight into it: measured on aibox, 5 strata paths had 14-56
    # `__pycache__` files written after registration, so their contents no longer
    # matched the hash in the nix database — invisible on the box that had it, and a
    # `hash mismatch importing path` on every box that tried to take a build from it.
    # Read its header before turning this off.
    ./store-hygiene.nix
  ];

  # Both machines run nixos-rebuild from this flake's git tree.
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # Build as a nixbld account, never as the person running the build.
  #
  # This is the setting that decides which UID a build runs as, and the UID is what
  # nix SIGKILLs before and after every build (`killUser()`: `setuid(uid);
  # kill(-1, SIGKILL)`). Left empty on a root daemon the default is `nixbld` too —
  # it is spelled out here so the intent survives a nixpkgs default change, since
  # getting it wrong costs a session: with no build UID the
  # build (and its cleanup sweep) runs as the invoking user.
  #
  # The mirror image of that rule is the part that actually bit: the group is the
  # *pool of build UIDs*, so any real account added to it becomes the UID every
  # build destroys. That invariant is asserted and policed in ./nixbld.nix — read
  # it before touching either file.
  nix.settings.build-users-group = "nixbld";

  # GOLDEN RULE: the auto-rollback timer rolls back to the last *confirmed*
  # generation five minutes after a switch, so `common/confirm-generation.sh`
  # has to run in the same shell invocation as the switch (`just switch`/`boot`
  # do this). It stops the timer, moves `system-good`, **and** pins the
  # systemd-boot default to the running generation: a generation the
  # bootloader does not boot re-arms the timer on every boot, and that is the
  # five-minute reboot loop (`docs/nix-dev-workflow.md`, 2026-12-19).
  system.autoRollback.enable = true;

  # Bootloader: both boxes are UEFI with systemd-boot.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Bound the boot menu, and with it the ESP.  Without a limit the loader keeps an entry for
  # every generation that still exists, and `systemd-boot-builder.py` garbage-collects the
  # kernel/initrd files only for the generations the menu keeps.  Measured on `gw` on
  # 2026-12-20: 185 entries in `/boot/loader/entries` and 11 kernel/initrd files in
  # `/boot/EFI/nixos`, 354 MB of a 1022 MB ESP — the entries are 523 bytes each and the
  # boot files are ~60 MB a pair, so the file count, not the entry count, is what fills the
  # partition.  20 generations is far past what `system.autoRollback` and
  # `common/confirm-generation.sh` need (they work off the running generation and
  # `system-good`, and activating a generation writes its entry again), and it is the number
  # a person can actually read at the boot menu.  `docs/ssd-write-endurance.md` has the
  # measurement and the re-verify commands.
  boot.loader.systemd-boot.configurationLimit = 20;

  time.timeZone = "Europe/London";

  i18n.defaultLocale = "en_GB.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_GB.UTF-8";
    LC_IDENTIFICATION = "en_GB.UTF-8";
    LC_MEASUREMENT = "en_GB.UTF-8";
    LC_MONETARY = "en_GB.UTF-8";
    LC_NAME = "en_GB.UTF-8";
    LC_NUMERIC = "en_GB.UTF-8";
    LC_PAPER = "en_GB.UTF-8";
    LC_TELEPHONE = "en_GB.UTF-8";
    LC_TIME = "en_GB.UTF-8";
  };

  # Keyboard: UK layout in X11 and on the console.
  services.xserver.xkb = {
    layout = "gb";
    variant = "";
  };
  console.keyMap = "uk";

  # Deliberate: both boxes are single-operator machines with `leigh-admin` in
  # wheel and passwordless sudo (the deploy recipes assume it).  Paired with
  # `mitigations=off` in each machine's hardware-configuration.nix — the same
  # "trusted LAN, single operator, speed matters" tradeoff, decided once here
  # rather than discovered in two kernel-param lists.
  security.sudo.wheelNeedsPassword = false;

  # Prebuilt binaries from cargo/npm find the dynamic linker they need.
  programs.nix-ld.enable = true;

  services.openssh.enable = true;
}
