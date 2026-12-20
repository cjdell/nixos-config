# DATA — plain attrset read by `import` from anywhere in the tree; it is not a module and defines no options.
#
# The rows `llm-hub` renders into `/etc/llm-hub/endpoints.json` (`crates/llm-hub`),
# one per card on `llm.int.leighhack.org`: what to call the endpoint and where to ask.
#
# ## Two rows, 2026-12-20: the probe asks exactly the boxes the menu offers
#
# The hub's menu (`common/llm-plans.nix`) is one model on two boxes, so this table has two
# rows. A card here is not a listing of what exists on the LAN: it is the list of endpoints the
# prober *asks*, and the outer join in `crates/llm-hub/src/plan.rs` can only report a card it
# asked. Removing a row therefore removes that box from the page **and** from the menu's
# unplanned half — which is why a box that is merely not offered still shows up until its row
# is deleted here.
#
# * **aibox is not offered, and is deleted, not parked.** Its Radeon engine still runs and still
#   answers `strata-aibox.int.leighhack.org` (`machines/aibox/strata.nix`), and the door still
#   serves that name; the hub simply never asks it. Deciding whether that engine should still
#   load a ~50 GiB pack at boot is a box question, not a hub one, and it is open in
#   `docs/follow-ups.md`.
# * **services4 is gone for good.** The box was retired on 2026-12-19 (powered off, config kept,
#   `docs/follow-ups.md` "services4 / retirement") and its CPU engine is not coming back, so its
#   card is deleted rather than left dark on the page.
#
# ## Why a table, when the addresses are already in `common/llm-endpoints.nix`
#
# That table is *chat failover*: `agentOrder`, the pi/agent vocabulary (`api`, `compat`,
# the thinking maps), and a `note` written to be read as prose in a config file. The hub
# wants a display name, one line of it, and the address, in an order a person scans.
# Copying the whole endpoint row into the hub's file would put a thinking-style map on a
# status page, and pointing the hub at the chat table would let a bot's failover order
# decide a page's layout. So this table holds the hub's own two facts, and **every
# `baseUrl` here is the byte-identical address of a row in `common/llm-endpoints.nix`**
# — which is the one way these two files can be checked without a second socket: an
# address that drifts is a card that fails in front of someone (`just llm-hub-probe`)
# rather than a page that quietly lists an engine nobody asks.
#
# ## What must never appear here
#
# **A model id, a context window, or a modality.** Those are what the engines say at run
# time; `common/llm-endpoints.nix`'s header owns the argument and `docs/pi-agent-models.md`
# owns the history of a hand-copied copy of them. `note` is *provenance for a human* — which
# card is in that box, and which module owns it — and never a claim about what is loaded,
# because "what is loaded" is the fact that drifts and the reason this crate exists.
#
# **A credential.** Every `baseUrl` is a front-door `*.int` name whose row carries
# `strataBearer = true`, so the door injects the engine key on the LAN and the hub holds
# no LLM credential at all (rule 31's other half).
let
  # One card per box that the menu names. `services2-magnitude` was here until 2026-12-12:
  # Magnitude ran a second engine on the same card under its own name, which is why a card id is
  # not the box id in `plan.rs` and why `common/llm-plans.nix` has a `card` field at all. The
  # engine is gone; the field and the join stay, because they are the crate's vocabulary for a
  # box that answers twice (`docs/llm-hub.md` §11).
  hubOrder = ["services2" "services3"];

  endpoints = {
    "services2" = {
      name = "services2 — RTX 3060";
      baseUrl = "https://strata-services2.int.leighhack.org/v1";
      note = "CUDA 13 / sm_86, the tuned engine; `machines/services2/strata.nix`";
    };

    "services3" = {
      name = "services3 — GTX 1080 Ti";
      baseUrl = "https://strata-services3.int.leighhack.org/v1";
      note = "CUDA 12.8 / sm_61 (Pascal), the full 180B at 2-bit since 2026-12-10; `machines/services3/strata.nix`";
    };
  };
in {
  inherit hubOrder endpoints;

  # The file `llm-hub --endpoints` reads, as JSON, in `hubOrder`: one object per row,
  # with the four keys `crates/llm-hub/src/endpoints.rs` reads and no others (that
  # reader drops a row with no `baseUrl` rather than rendering a card that can never
  # answer, which is the only shape of mistake it can make for us).
  #
  # `probeRoot` is absent on purpose: the reader derives `/props` from the URL's origin,
  # which is where both dialects serve it (measured 2026-11-28 — `/v1/props` answers 404
  # on all three), and a row that restated it could disagree with the address above it.
  # The key exists in the reader for the day an endpoint genuinely needs it.
  toJSON = builtins.toJSON {
    endpoints =
      map (id: {
        inherit id;
        name = endpoints.${id}.name;
        baseUrl = endpoints.${id}.baseUrl;
        note = endpoints.${id}.note;
      })
      hubOrder;
  };
}
