# DeepSeek-V4.1-Flash-1214 on Project Maya's `maya-ds4` v1.2.26 engine — a
# strata-swap lane beside the Qwen / Coder / q36 / Inkling / qwen27b engines.
#
# WHAT THIS IS.  A 744 GB MoE (748 B parameters, 3B active) at 248.5 GiB of
# quantised weights: 144.6 GiB of IQ2_XS experts + a 103 GiB n-gram "Engram"
# conditional-memory table + mmproj.  It reaches :8080 like every other lane:
# name it in `"model"` and ./strata-swap.py drains the live engine, stops it,
# waits for the VRAM, and starts this unit.  No subdomain of its own.
#
# WHY THE PACK IS NOT IN THE STORE.  Like every lane here, the weights stay on
# disk (./strata.nix says why).  They live on /models-nvme — a CT1000P3SSD8 with
# its own PCIe lanes — because this model reads experts and Engram rows at RANDOM
# during prefill and the boot SSD, which also serves /nix/store, sustains ~1.1
# GiB/s of 4K random reads.  See docs/deepseek-v41.md.
#
# THE MEMORY REALITY, from the community's published runs on THIS card, not from
# an estimate (all Project Maya numbers, docs quoted in docs/deepseek-v41.md):
#
#   1x R9700, 128 GB RAM, Maya-S                        21.4 tok/s   (#213)
#   1x R9700, 126 GB RAM, Maya-XS v2, 256K              23.9 tok/s   (#1010)
#   2x RX 9070 16 GB, 89 GB RAM, Maya-S24, 128K, tuned  33.0 tok/s   (#934)
#   2x R9700, 64 GB RAM, Maya-S24                       44.1 tok/s   (#395)
#
# zen3-nixos has 96 GB DDR4 on 2 channels (~51 GB/s) — below every single-card
# row above and one channel-pair short of the RAM these runs lean on, with half
# the cards of the two-card rows.  So: a background/judge lane, expected in the
# 10-20 tok/s band, NOT the 40+ a second R9700 would buy.  Anything the console
# is waiting on should stay on a Flash-Next lane.
#
# WHY 131072 CONTEXT (128K).  DeepSeek's MLA (Multi-head Latent Attention)
# compresses the KV cache to ~5.9 GiB at 128K tokens, so 128K is well within
# 96 GB.  Community measurements (Abyss v1.3.225: 69.9 tok/s at 125K on RTX
# 5090 + 123 GB; Lucebox: 26 tok/s at 128K on R9700 + 128 GB unified; FLARE
# Core: 5.9 GiB KV for 128K on 96 GB) confirm stable decode at this depth.
# The old 65536 "else" rule was a conservative default for 0.1.59; with MLA
# the KV is tiny and the bottleneck is expert page-cache, not context size.
#
# WHY THE ENGINE IS NOT TUNED.  Every flag below is either the documented default
# or a documented requirement — no invented values.  The two knobs worth trying
# once it runs are recorded in docs/deepseek-v41.md: `--ssd-cache GB|auto` (a
# RAM store of whole experts read past the page cache, for "a 64 GB PC beside a
# 120-270 GB GGUF", which is exactly this box) and `--vram-experts 0..1`.
#
# THE PACK.  The engine reads `--pack <dir>` in Project Maya's format (its own
# usage line is `maya-ds4 --pack <model>/maya-ds4`), which upstream's retired
# Terminal used to build.  scripts/pack-deepseek-v41.sh does it with Maya's MIT
# tools/ds4/pack_gguf.py — stdlib-only, "no weights copied": it writes ds4.txt
# (geometry), tensors.txt (tensor -> file/offset), engram.bin (the hash tables)
# and tokenizer/ next to the GGUFs.  ConditionPathExists below gates the unit on
# that pack, so a host without it simply refuses the swap instead of starting an
# engine that would fail mid-request.
#
# ⚠️ SWAP COST, said plainly: switching TO this lane frees ~94 GB of RAM from the
# Flash-Next engine and then reads tens of GB before the first token, and
# switching back pays the Flash-Next load (~94 GB GGUF) again.  Minutes, each
# way.  The shim already tolerates it (proxy_read_timeout 3600s).
{ pkgs, ... }:
let
  # The serve layer (Python `strata-server-dsv41`, from the retired 0.2.13
  # control tarball) speaks the stable GEN/T pipe protocol — it is unchanged.
  # The ENGINE it spawns as `<exe> --serve` is now the actively-maintained
  # Project Maya `maya-ds4` v1.2.17 (the upstream from which `strata-dsv41`
  # 0.1.59 was ported; same `--pack` interface, same protocol, 1214-ready).
  engine = pkgs.callPackage ./strata-dsv41-package.nix { };
  mayaEngine = pkgs.callPackage ./maya-ds4-package.nix { };

  # Engine slots: 8091 strata, 8092 coder, 8093 q36, 8094 inkling, 8095 qwen27b,
  # 8096/8097/8099 the q36 depth lanes — 8098 is the hole.  strata.nix asserts
  # every swap port and id is distinct, so a collision is a build error, not a
  # surprise at swap time.
  port = 8098;

  # What a client puts in "model".  serve's /v1/models echoes model_name, so the
  # shim's table and the engine agree on the spelling by construction.
  alias = "deepseek-v4.1-flash-1214";

  models = "/models-nvme/deepseek-v41-1214";
  pack = "${models}/maya-ds4";
  # The DSpark drafter, beside the model by pack_gguf.py's own convention
  # (<model>/../dspark/dspark.json).  7.42 GB; it is what the published AMD
  # numbers' "+35 %" runs on.  Revert by setting dspark = "off" here — the pack
  # keeps its geometry either way and the engine drafts nothing.
  drafter = "${models}/dspark/dspark-xs2.json";
  dspark = "auto";

  # The five IQ2_XS shards + the Engram set the pack indexes (the "-of-00006"
  # name is an artifact: the repository ships five).  The mmproj is deliberately
  # NOT here and NOT in the pack: Maya needs `vision_pack.py`'s folder for
  # pictures, not llama.cpp's mmproj.  vision_pack.py built the tower into
  # /models-nvme/vision/ and pack_gguf.py indexed it into the pack; the engine
  # borrows the 0.97 GiB tower only while a picture is read (--vision on).
  weightFiles = [
    "${models}/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00001-of-00005.gguf"
    "${models}/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00002-of-00005.gguf"
    "${models}/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00003-of-00005.gguf"
    "${models}/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00004-of-00005.gguf"
    "${models}/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00005-of-00005.gguf"
  ];

  runConfig = pkgs.writeText "strata-dsv41.json" (
    builtins.toJSON {
      exe = "${mayaEngine}/bin/maya-ds4";
      backend = "hip";
      # The one key that switches serve's whole DeepSeek dialect: DSML tool
      # calls, its own eos, the effort words, deepseek_slot_env() and the
      # no-arena rule (serve/server.py:3878, 4301, frontend.py:150).
      arch = "deepseek41";
      cwd = models;
      # serve tokenises prompts ITSELF and pipes token ids to the engine, so it
      # needs vocab.json/merges.txt/token_type.json — and it reads the pack's
      # tokenizer.json for the pre-tokenizer and special ids because, in its own
      # comment, "DeepSeek's differ".  The pack's tokenizer/ is the only correct
      # value: the CLI default (<serve ROOT>/pack/full/tokenizer) is a Qwen one.
      tokenizer = "${pack}/tokenizer";
      model_name = alias;
      # Also anchors ds4-slots/ (the engine's conversation parking: it sets a
      # conversation aside when another request takes the model and takes it
      # back at its checkpoints — agent turns that do not re-read their prompts).
      # Capped at STRATA_DS4_SLOT_GB = 2 by default, in /var/lib (the boot SSD
      # has the space; /home does not).
      log = "/var/lib/deepseek/deepseek.log";
      args = [
        "--pack"
        pack
        "--max-context"
        "131072"
        "--dspark"
        dspark
        "--vision"
        "on"
      ];
      allowed_hosts = [
        "strata.ai.chrisdell.info"
        "llama.ai.chrisdell.info"
        "llm.ai.chrisdell.info"
      ];
    }
  );
in
{
  # The disk these weights live on, declared HERE rather than in
  # hardware-configuration.nix on purpose: that file is what `nixos-generate-config`
  # rewrites, and AGENTS.md's own gotcha is that this host's two NVMe kernel
  # names SWAP BETWEEN BOOTS — an entry naming /dev/nvme1n1 is a bug waiting for
  # one reboot. So: UUID of the one partition on the CT1000P3SSD8 (serial
  # 2304E6A26DB6), formatted and labelled `models-nvme` on 2026-12-01.
  #
  # Since the 2026-12-06 single-partition migration the CT1000P3SSD8 is the
  # slow `/home` disk and every model lives on the fast WD_BLACK root:
  # /models-nvme is now a plain directory on `/`, not a mount. The old
  # `fileSystems."/models-nvme"` entry (UUID 5153337f…) was removed here; the
  # pack was copied to `/models-nvme` by docs/storage-migration-2026-12-06.md
  # Phase C. Do not re-add a mount: the P3 partition no longer exists.

  # The swap table entry (./strata.nix builds strata-swap.json from this and
  # asserts id/port uniqueness across every engine).  `kind` stays the default
  # "strata": this lane's serve layer IS a strata-server (the 0.2.13 one), so it
  # answers /v1/status loaded/in_flight exactly like the main lane — which is
  # also why the shim can drain/swap it with no new dialect.
  ai.swapEngines = [
    {
      id = alias;
      unit = "deepseek";
      port = port;
      # NOT a measurement of what the engine needs: `--vram-experts 1` (the
      # default) sizes the expert cache from whatever IS free, so a card that is
      # only partly released does not fail — it quietly runs a smaller cache,
      # i.e. the "it works but it is slow and nobody can tell why" failure.  30
      # GiB of 32,567 MiB idle (amd-smi, 2026-11-24) means the shim waits for the
      # Flash-Next engine to be really gone instead of merely stopped-in-name.
      vramMinMiB = 30000;
    }
  ];

  systemd.services.deepseek = {
    description = "Project Maya maya-ds4 v1.2.26 (DeepSeek-V4.1-Flash-1214, Maya-XS IQ1_S pack on /models-nvme) on the R9700 — strata-swap lane";
    documentation = [
      "https://github.com/mw00/project-maya"
      "https://huggingface.co/peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF"
      "https://github.com/mw00/project-maya/issues/1109"
    ];
    after = [ "network.target" ];

    # The weights are on a separate disk.  Without this the unit is merely
    # refused (ConditionPathExists is false with the mount absent) and the swap
    # answers "model not available" with nothing in the journal to say so;
    # RequiresMountsFor makes it wait for /models-nvme instead.
    unitConfig.RequiresMountsFor = [ "/models-nvme" ];
    unitConfig.ConditionPathExists = [
      "${pack}/ds4.txt"
      "${pack}/tensors.txt"
      "${pack}/engram.bin"
      "${pack}/tokenizer/vocab.json"
      drafter
    ]
    ++ weightFiles;

    environment = {
      # Only the R9700 is HIP-visible (the console GPU's gfx803 is out of ROCm),
      # same pin as ./strata.nix and ./inkling.nix.
      HIP_VISIBLE_DEVICES = "0";
      # Residency-biased routing (shipped v1.2.12): +7-9 % decode on R9700 by
      # giving VRAM-resident experts a small routing-score bonus so fewer
      # picks reach the CPU lane.  Changes answers slightly (measured: 0.1 is
      # within run-to-run noise on 500 exact-answer items).
      DS4_ROUTE_PRIOR = "0.1";
      # Skip low-weight experts that would miss the page cache and hit NVMe:
      # a routed expert whose share of the route's weights is below 0.10 is
      # left out of the token.  On a RAM-bound box (experts > RAM) this is a
      # large speedup (measured: 13.3 -> 21.6 tok/s on a 60 GB RAM + NVMe
      # setup); KL cost 0.12 at 0.10, acceptable for agentic workloads.
      MAYA_DS4_DISK_SKIP_W = "0.10";
    };

    serviceConfig = {
      ExecStart = ''
        ${engine}/bin/strata-server-dsv41 --engine strata --config ${runConfig} \
          --host 127.0.0.1 --port ${toString port}
      '';
      StateDirectory = "deepseek";
      Restart = "on-failure";
      # Longer than inkling's 5 s on purpose: a restart here re-reads tens of GB
      # from /models-nvme, so a crash loop is a 200 GB/s-of-disk burn, not a blip.
      RestartSec = 30;
      # Teardown gives back a pinned RAM tier of tens of GB; a SIGKILL in the
      # middle of that leaves the page cache thrashing for the next engine.
      TimeoutStopSec = 180;
      # The inkling lesson, which applies verbatim: systemd can report the unit
      # "Deactivated successfully" while the ENGINE it spawned is still holding
      # the card and its RAM tier, and the next engine then starts with nothing
      # free.  Pattern names the deployed argv including the model path, so it
      # cannot match an operator's own pgrep/grep line (inkling.nix: that killed
      # the shell that ran the stop).  It matches the real argv[0], which is the
      # package's lib/ path, because the wrapper execs the binary in place.
      ExecStopPost = "-${pkgs.procps}/bin/pkill -f '${mayaEngine}/bin/maya-ds4 --serve --pack ${models}'";
      # Engine watchdog aborts dump cores; 248 GB of them would end this host.
      LimitCORE = 0;
    };
  };
}
