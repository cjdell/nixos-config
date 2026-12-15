# llm.asm Phase 2 — a second boot option alongside NixOS.
#
# [alesha-pro/llm.asm](https://github.com/alesha-pro/llm.asm) is a
# zero-dependency x86-64 NASM stack: `02-baremetal-os` builds a ~70 KB
# Multiboot 1 kernel (`asm-llm-os.elf`) that boots straight into an
# interactive `asm-llm>` chat with **Qwen3-0.6B** (Q8_0, `.asmbin` v2
# module bound zero-copy from physical RAM) — no Linux, no libc, all SMP
# cores online via ACPI MADT, AVX2 + FMA + F16C, which this Haswell
# i3-4030U has. This is the CPU-only phase; the repo's flagship
# `00-engine` GPU OS is hand-written SM86 SASS for NVIDIA Ampere and
# cannot run on this box's Intel HD 4400.
#
# The kernel's documented loader is "standard Multiboot 1 … like GRUB2",
# which is why this module switches the host from systemd-boot to GRUB
# (UEFI, `nodev`): a 614 MiB model module does not fit the 512 M ESP, so
# both files load from the ext4 root instead, and `extraEntries` puts
# llm.asm below the NixOS entries in the menu — two entries, Qwen3-0.6B
# and Qwen3-1.7B (1.71 GiB: the largest .asmbin that clears the
# Multiboot 1 <4 GiB load window on this firmware's memory map).
#
# The same pinned source also builds the Phase 1 Linux engine
# (`asm-llm`, `make inference`): `asm-llm-4b` runs Qwen3-4B Q8_0 from
# the store via `mmap()` — weights streamed cold from the SSD through
# the page cache, the biggest model this box's assembly path runs.
#
# The `search --fs-uuid` line inside the entry is load-bearing: NixOS
# emits it in every generated menuentry, and without it `multiboot
# /nix/store/...` resolves against GRUB's embedded prefix (the ESP,
# which has no /nix/store) — `file not found`, then `module` dies with
# "you need to load the kernel first" (live failure 2026-12-14).
#
# The model is `Qwen/Qwen3-0.6B-GGUF` `Qwen3-0.6B-Q8_0.gguf` re-packed by
# the repo's own `export_gguf_qwen3.py` (integer copy, no requantizing,
# so the fixed-output hash is stable): `.asmbin` v2 Q8_0, 643,469,504 B,
# 28 layers, 4096 ctx, tied output head.
#
# Measured 2026-12-14: `make os FAST_Q8=1` builds with nasm + ld +
# objcopy only (zero C toolchain); QEMU KVM boots the kernel + module and
# answers a batch prompt on this very laptop.
{
  config,
  pkgs,
  lib,
  ...
}:

let
  # Pinned main as of 2026-12-14 ("fix(export): reject duplicate tensor
  # names within a safetensors shard (#296)").
  rev = "a0c042172bed5c029fd616431b9a9932c68e557c";
  src = pkgs.fetchzip {
    url = "https://github.com/alesha-pro/llm.asm/archive/${rev}.tar.gz";
    hash = "sha256-TyHHqAgBlQm7Adh8oRq01nUPaNPBgmCW6WB185U+9S8=";
  };

  # `make inference FAST_Q8=1` -> build/asm-llm: the Phase 1 Linux
  # engine, a zero-libc static ELF (`readelf -d` says "no dynamic
  # section") that `mmap()`s the .asmbin — genuine SSD streaming via
  # the page cache. Verified on this box 2026-12-14 with Qwen3-4B
  # Q8_0: cold prefill 6.9 tok/s, decode ~2 tok/s at -t 3.
  engine = pkgs.stdenvNoCC.mkDerivation {
    pname = "asm-llm";
    version = lib.strings.substring 0 7 rev;
    inherit src;
    nativeBuildInputs = [
      pkgs.nasm
      pkgs.binutils
      pkgs.gnumake
    ];
    buildFlags = [
      "inference"
      "FAST_Q8=1"
    ];
    installPhase = ''
      runHook preInstall
      install -Dm755 build/asm-llm $out/bin/asm-llm
      runHook postInstall
    '';
    meta = {
      description = "llm.asm Phase 1: zero-libc x86-64 NASM Qwen3 CPU engine (mmap's .asmbin weights from disk)";
      homepage = "https://github.com/alesha-pro/llm.asm";
      license = lib.licenses.mit;
      platforms = [ "x86_64-linux" ];
    };
  };

  # `make os` -> build/os/asm-llm-os.elf64, then objcopy -O elf32-i386
  # -> build/asm-llm-os.elf, the Multiboot 1 ELF32 GRUB loads.
  kernel = pkgs.stdenvNoCC.mkDerivation {
    pname = "asm-llm-os";
    version = lib.strings.substring 0 7 rev;
    inherit src;
    nativeBuildInputs = [
      pkgs.nasm
      pkgs.binutils
      pkgs.gnumake
    ];
    buildFlags = [
      "os"
      "FAST_Q8=1"
    ];
    installPhase = ''
      runHook preInstall
      install -Dm755 build/asm-llm-os.elf $out/asm-llm-os.elf
      runHook postInstall
    '';
    meta = {
      description = "llm.asm Phase 2: bare-metal bootable Qwen3-0.6B OS in pure x86-64 NASM";
      homepage = "https://github.com/alesha-pro/llm.asm";
      license = lib.licenses.mit;
      platforms = [ "x86_64-linux" ];
    };
  };

  gguf = pkgs.fetchurl {
    url = "https://huggingface.co/Qwen/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf";
    hash = "sha256-lGXmOiKt1TVNm7S5npARcEPHEkAHZkkHJZvRbQQ7sDE=";
  };

  # The exporter imports its siblings (export_weights, atomic_output) from
  # the same directory, so the scripts/ tree is copied to the build dir.
  model = pkgs.stdenvNoCC.mkDerivation {
    pname = "qwen3-0.6b-q8_0-asmbin";
    version = "v2";
    nativeBuildInputs = [
      (pkgs.python3.withPackages (ps: [
        ps.numpy
      ]))
    ];
    phases = [ "buildPhase" ];
    buildPhase = ''
      cp ${src}/scripts/*.py .
      python3 export_gguf_qwen3.py --gguf ${gguf} --out $out
    '';
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = "sha256-a4E0a4KFMBTkSdWUf6uS7sPVJrMXZwi07UlUqrP3v0E=";
  };

  # The biggest model the repo's CPU path supports here: Qwen3-4B
  # Q8_0 (the GGUF repo publishes no Q4_0, and the importer rejects
  # Q4_K — Q8_0 is the integer-copy path). 4.28 GB in the store on
  # the SSD; the engine mmaps it, so pages fault in cold from disk.
  gguf4b = pkgs.fetchurl {
    url = "https://huggingface.co/Qwen/Qwen3-4B-GGUF/resolve/main/Qwen3-4B-Q8_0.gguf";
    hash = "sha256-jC8H8mr5dH5BmIVREG8UmwPrm1y232NgJ7a/YnhHMwA=";
  };

  model4b = pkgs.stdenvNoCC.mkDerivation {
    pname = "qwen3-4b-q8_0-asmbin";
    version = "v2";
    nativeBuildInputs = [
      (pkgs.python3.withPackages (ps: [
        ps.numpy
      ]))
    ];
    phases = [ "buildPhase" ];
    buildPhase = ''
      cp ${src}/scripts/*.py .
      python3 export_gguf_qwen3.py --gguf ${gguf4b} --out $out
    '';
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = "sha256-YJ7O7K68ayJzhVtIe3DAKRVMGUfbTa0i32Qu9slzVEc=";
  };

  # 1.7 B is the realistic bare-metal ceiling: 1.71 GiB module, which
  # clears the Multiboot 1 <4 GiB load window with ~1.4 GiB of low-RAM
  # headroom (the 4 B file's 3.99 GiB does not — GRUB/QEMU cannot place
  # it under the PCIe MMIO hole). QEMU KVM verified 2026-12-15:
  # '1753 MiB @ 0x00453000, 28L, ctx=4096', 4.6 tok/s decode, 4 cores.
  gguf17 = pkgs.fetchurl {
    url = "https://huggingface.co/Qwen/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q8_0.gguf";
    hash = "sha256-BhtU2q3gdrXTNi2sJSZ40X2oxo8HVgvnCBjKzmWQyxo=";
  };

  model17 = pkgs.stdenvNoCC.mkDerivation {
    pname = "qwen3-1.7b-q8_0-asmbin";
    version = "v2";
    nativeBuildInputs = [
      (pkgs.python3.withPackages (ps: [
        ps.numpy
      ]))
    ];
    phases = [ "buildPhase" ];
    buildPhase = ''
      cp ${src}/scripts/*.py .
      python3 export_gguf_qwen3.py --gguf ${gguf17} --out $out
    '';
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = "sha256-uBH+clx46v6SzBg2yCix1noalvFcTehAX9VPhFZ8Zac=";
  };

  # --pretok: exact HuggingFace-parity pre-tokenizer splits (Linux
  # engine only). -c 4096 = the .asmbin header context; -t 3 = the
  # 2c/4t box's cpus-1 default would leave a single worker.
  asmLlm4b = pkgs.writeShellScriptBin "asm-llm-4b" ''
    exec ${engine}/bin/asm-llm -m ${model4b} --pretok --chat -c 4096 -t 3 "$@"
  '';
in
{
  boot.loader.grub.enable = true;
  # UEFI-only install. This ASUS firmware is in the "don't trust NVRAM
  # boot-order" camp — and the 26.11 switch-to-configuration installs the
  # bootloader only when its path *changes* between the booted and new
  # generation (on a systemd-boot → GRUB move the first `switch` skipped
  # `do_install_bootloader` silently and `boot` never runs it), so write
  # the removable/fallback path `EFI/BOOT/BOOTX64.EFI`, which the
  # firmware already knows as Boot0004 "UEFI OS". The assertions require
  # efiSupport = true and canTouchEfiVariables = false (see
  # hardware-configuration.nix) for this mode.
  boot.loader.grub.device = "nodev";
  boot.loader.grub.efiSupport = true;
  boot.loader.grub.efiInstallAsRemovable = true;

  boot.loader.grub.extraEntries = ''
    menuentry 'llm.asm — bare-metal Qwen3-0.6B (Multiboot)' {
      # search --fs-uuid takes the BARE uuid — NixOS strips the
      # /dev/disk/by-uuid/ prefix in its own entries; pass it raw and
      # grub_search_fs_uuid says "no such device" (live 2026-12-14).
      search --no-floppy --fs-uuid --set=root ${
        lib.removePrefix "/dev/disk/by-uuid/" config.fileSystems."/".device
      }
      multiboot ${kernel}/asm-llm-os.elf
      module  ${model}
      # ctx=N is a Multiboot *kernel* cmdline (after the module); the
      # default is 2048, this model's .asmbin header says 4096. The KV
      # pool is paged and grows on demand (~7 MiB per 32-token block),
      # so ctx is a ceiling, not reserved RAM.
      append  "ctx=4096"
    }

    menuentry 'llm.asm — bare-metal Qwen3-1.7B (Multiboot)' {
      search --no-floppy --fs-uuid --set=root ${
        lib.removePrefix "/dev/disk/by-uuid/" config.fileSystems."/".device
      }
      multiboot ${kernel}/asm-llm-os.elf
      module  ${model17}
      append  "ctx=4096"
    }
  '';

  environment.systemPackages = [ asmLlm4b ];
}
