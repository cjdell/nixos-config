# The packs aibox can put on its Radeon 660M (gfx1030), as one fact with two readers.
#
# DATA — plain attrset, imported by `./llm-node.nix` (which renders it into the
# `/etc/llm-node/packs.json` the controller reads, and names the unit the boot pack is
# provided by) and by `common/check-llm-plans.nix` (which compares it with the router's
# menu, and by `./offload.nix`, whose resume watchdog has to know which pack the unit
# provides so it does not resurrect it under a pack the controller owns). It is not a
# module and defines no options.
#
# The shape is services2's (`machines/services2/llm-node-packs.nix` owns the argument for
# why the argv arrays are not written here): the menu and the box each state one half of
# the same fact, the guard compares them at build time, and the command lines stay on the
# box because they contain paths, a key file and flags this box measured.
#
# ## Why this box is switchable now
#
# Qwen4-35B-A3B Ultra (strata-q4-lite, all 10,240 experts in GTT, ~26 GiB) and
# Qwen3.8-Flash-Next IQ2_XS (the main engine, ~33 GiB of expert arena in RAM plus ~9-18
# GiB of GTT) each want the whole card and most of the 59 GiB of RAM; neither fits beside
# the other with anything else running, and the box has an OOM history from exactly that
# kind of co-residency (2026-11-21: 354 s of driver-induced pauses, two OOM kills,
# ./STRATA.md). "Offer both" therefore means "move the card", which is what
# `crates/llm-node` does and `./llm-node.nix` wires up. Measured 2026-12-05: the IQ2_XS
# pack loads on the current engine in 23 s to a healthy endpoint and answers
# (`FLASH-COMPAT-OK`), at ~50 GiB of RAM — the pack survived every bump since 2026-10-05
# and this one too.
#
# ## Two facts that used to share one field: `default` and `unit`
#
# Until 2026-12-12 one field did two jobs. `default = true` meant both "the pack the box
# boots with" and "the pack whose engine is a systemd unit", because the boot pack *was* the
# unit's pack (`./strata.nix`'s `strata.service`). The menu changed on 2026-12-10: the Qwen4
# rows came off, so the only row this box has is the flash pack, and a cold box answering
# `strata-aibox.int` with a model no row can name is a box whose endpoint and its menu
# disagree. The boot pack is now the flash pack, and the two facts are separate fields, each
# with exactly one reader:
#
#   * **`default = true`** — the pack `./llm-node.nix`'s `llm-node-warm.service` ensures at
#     boot. Exactly one row may carry it, and the assertion in `./llm-node.nix` refuses a file
#     where more or fewer do.
#   * **`unit = "<name>.service"`** — the pack whose engine is a unit rather than a child the
#     controller forks. `./offload.nix`'s resume watchdog reads this and not `default`: its rule
#     is "do not start *that unit* while the controller owns the card", and once the two packs
#     differ, comparing the state against the boot pack would have the watchdog restart
#     `strata.service` under a loaded flash arena — two engines, one card, the exact
#     co-residency this box's OOM history is about.
#
# The load numbers behind that decision are in `./STRATA.md`, "The boot pack changed on
# 2026-12-12", which is where the receipts for this box's engines live.
{
  # Menu order is the order a person reads the page in; the join is by id, never by order.
  # The boot pack first: it is what pi, the Slack bot and a cold box find loaded.
  order = [
    "qwen3.8-flash-next-iq2xs"
    "qwen4-35b-a3b-ultra"
  ];

  packs = {
    # Not the boot pack any more (2026-12-12). It stays declared because `llm-node ensure`
    # can still put it on the card on request, and because this is the only supervised engine
    # on the box: `./strata.nix` owns its flags and its `Restart = always`, and the controller
    # *yields* the card to the unit rather than forking it.
    #
    # `unit = "strata.service"` is the fact `./offload.nix`'s watchdog needs, stated here
    # rather than derived, so the watchdog and the controller read the same file: while the
    # state names any pack other than this one, the card is the controller's and the watchdog
    # leaves `strata.service` down.
    "qwen4-35b-a3b-ultra" = {
      title = "Qwen4-35B-A3B Ultra";
      default = false;
      unit = "strata.service";
      # ~10 s measured to loaded (./STRATA.md, 2026-12-05); the menu's polling bound is
      # generous because a load that fails slow reads worse than a poll that waits.
      loadMs = 15000;
      log = "/var/lib/strata/strata.log";
    };

    # The 125B this box served until 2026-12-05, kept as the menu's second row rather than
    # deleted with the config that served it: `STRATA_HIP_PROMPT_F16=1` gives it ~2.2x the
    # prefill of anything q4lite can do on this card (82.5 tok/s cold, ./STRATA.md's
    # "Prefill 2.2x" section), and that number is the reason to keep the row at all. The
    # controller owns it as a child process: no unit, no `Restart = always`, and the card
    # is freed first from both directions (`stopUnits` names the unit pack above).
    #
    # `default = true`: this is what a cold box comes up on, and it is the only pack this box
    # has a menu row for, so the endpoint pi and the Slack bot dial answers with the model the
    # menu names. `./llm-node.nix`'s `llm-node-warm.service` runs the same `ensure` at boot that
    # the router runs on request. What parks the model is `sudo llm-node stop --packs
    # /etc/llm-node/packs.json --state /var/lib/llm-node/state.json`, not `systemctl stop
    # llm-node-warm`: only the boot load runs inside that unit's cgroup (measured 2026-12-12,
    # stopping it left the engine answering `/health`).
    "qwen3.8-flash-next-iq2xs" = {
      title = "Qwen3.8-Flash-Next (IQ2_XS, 125B)";
      default = true;
      # 23 s measured to a healthy endpoint on 2026-12-05 (the pack survived the bump);
      # the first start after an engine bump pays the GEMM-library warm on top
      # (./STRATA.md: ~13 s at 0.1.59.1), so the menu's bound carries a margin.
      loadMs = 45000;
      log = "/var/lib/llm-node/qwen38-flash.log";
    };
  };
}
