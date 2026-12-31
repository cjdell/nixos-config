#!/usr/bin/env python3
"""llm-router — the model-selecting front for Strata on zen3-nixos.

WHY. One R9700 holds one Strata engine: flash-next v31 wants the whole card
(expert cache ~24.5 GiB of 32) and Qwen3.6-35B-A3B wants ~26 GiB of it, so
"serve both models" can only mean "swap them", and a swap is a stop + a
multi-minute load — llama-swap's whole reason for existing, which we buried
in 2026-09-26 because llama.cpp routing no longer described this box. Strata's
serve layer has no such front either, by design: one config JSON -> one engine
-> one model, and the request's `model` field is cosmetic
(server.py model_for(): "Other names are still served, as before").

WHAT THIS IS. A stdlib-only HTTP proxy on 127.0.0.1:8080 — the port every
nginx location (IP vhost "/", strata.ai, llm.ai, /recallium-llm via the
thinking-shim) already proxies to — so no client URL changes. One Strata
SERVE process per selectable model lives behind it on loopback ports
(strata.service -> 8091, strata-<key>.service -> 8092, ...; the table is
declared in ./strata.nix — entries say `selectable = true` — and partners
start only on demand):

  GET  /v1/models      advertises ALL table models: the live engine's own
                       entries, plus the other ids listed {"status":
                       {"value": "unloaded"}} — the same "listed, loads on
                       use" form the serve layer itself uses for an
                       idle-unloaded model.
   GET  /swap/metrics   the shim's own counters (JSON): requests/errors, wall
                       seconds, tokens in/out, first-token latency, DFlash2
                       draft attempts/acceptance, inflight per lane, swap count
                       + last swap duration, free VRAM — cumulative since the
                       shim started.
   GET  /swap/metrics/prometheus   the same numbers in Prometheus text format,
                       scraped by the Grafana stack on N100-NAS.
  POST /v1/chat/completions (and /v1/completions, /v1/messages,
                       /v1/responses)   — the body's `model`, EXACT-matched
                       against the table, picks the engine. A name that is not
                       in the table (absent included) is NOT a switch request:
                       it goes to the live engine untouched, which is how
                       Recallium's ancient "Qwen3-4B-Instruct" row and every
                       other name-blind client keeps working.
  VIRTUAL MODELS (CFG["aliases"]).  An alias names the CARD, not an engine:
                        `{"id": "r9700-current", "wake": "<table id>"}`. A
                        request naming it NEVER swaps — it is answered by
                        whatever is already resident, which is the whole point:
                        an agent that does not care which competent model it
                        gets should not pay a multi-minute reload for one. If
                        nothing is resident it starts the entry `wake` names
                        (default: the table's first entry, the primary/boot
                        model) and waits for it to load, but only while
                        gpu-mode's lease file says the card is on the llm lease
                        (./gpu-mode.sh writes /var/lib/gpu-mode/lease on every
                        switch); under `gpu-mode sd|game` the alias 503s like
                        every other request, so a background agent can never
                        take VRAM away from Flux or a game. The alias is
                        advertised on /v1/models as "loaded" with the live
                        engine's window, so a client can pick it without knowing
                        what it is picking. A request through an alias is
                        counted twice in /swap/metrics: against the lane that
                        did the work, and against the alias. The request body's
                         `model` is rewritten to that lane's real id: Strata's
                         serve tolerates foreign names, Radiance rejects them.
   everything else      transparent pass-through to the live engine.

THE SWAP, and its rules (./gpu-mode.nix is the lease owner; this shim only
ever moves WITHIN the llm lease):

  * It NEVER starts an engine onto a card gpu-mode has leased to something
    else: with nothing live, a named-model request
    503s ("gpu-mode llm") — a stray request must not grab the VRAM mid-game,
    the same invariant gpu-mode exists for. The one thing the shim may start
    from cold is an ALIAS's `wake` target, and only when gpu-mode's lease file
    says the card is on the llm lease.
  * Mismatch -> WAIT for the live engine to finish the request it is answering
    (activity.in_flight, up to LLM_ROUTER_DRAIN_SECS), then stop the live unit, wait
    until amd-smi reports the target's vram_min_mib free, start the target
    unit, wait until its /v1/status says loaded, then forward the buffered
    request. If the turn is still running at the deadline nothing is stopped:
    the request gets a 409 "busy" and the running generation survives. One
    swap at a time (lock); requests for the other model queue behind it,
    requests naming the live model never touch the lock.
  * A liveness/readiness completion — answer budget <= LLM_ROUTER_PROBE_MAX_TOKENS
    AND prompt text <= LLM_ROUTER_PROBE_MAX_CHARS — is answered by the LIVE engine
    even when it names another model. "Are you still there?" gets a nod; it
    never pays a 30-90 s model reload (and never stops someone else's turn).
  * A swap whose engine fails to come up RESTARTS the unit it had stopped
    before answering 503 — a broken second model must never strand the LLM.
  * No swap ever kills a running generation any more (2026-11-23: two clients
    naming different models turned every turn into a reload and every
    reload into a killed request). Decisions are logged to the journal.

Env: LLM_ROUTER_CONFIG = the JSON table (written by ./strata.nix):
  {"models": [{"id","unit","port","vram_min_mib","kind"?,"max_ctx"?","always"?}...],
   "aliases": [{"id","wake"?,"description"?,"modalities"?}...], "default_port": N}
  kind (default "strata") is the engine's readiness/drain dialect:
    strata — GET /v1/status: loaded:true, activity.in_flight;
    llama  — GET /slots (a llama-server endpoint, answered only once the
             model has loaded, empty list = idle; needs --slots): loaded =
             the endpoint answers, in_flight = slots with state "processing"
             (or the older "processing": true). ./inkling.nix is this kind:
             Inkling-2-Mini's inkling2_loop arch matches no Strata family,
             so the swap table covers llama.cpp engines as well — swap,
             rollback and the lease invariant work identically. While a
             llama engine is live the shim SYNTHESIZES /v1/status itself
             (llama-server has none) so gpu-mode.sh's json_field parsing
             keeps working per kind.
    vk     — qwen4-vk (harsha-gouru/qwen4-vk, ./qwen4-vk.nix), a from-scratch
             Vulkan engine behind a bare stdlib server.py: /health, /v1/models,
             /v1/chat/completions, /v1/completions, /slots/0 and nothing else.
             Its HTTP side is created only AFTER EngineClient has spawned the
             C++ binary and read the "READY" line, so an answering /health IS
             loaded:true. It reports no in-flight count anywhere (one engine
             subprocess, one lock, one request at a time), so the drain rule
             uses the shim's own per-port proxy count (INFLIGHT), and /v1/status
             is synthesized for it exactly as for llama.
    tensorfold — TensorFold's /v1/models answers only after the checkpoint is
                 resident; it has no separate /health contract. It reports no
                 in-flight count, so the drain rule uses the shim's own proxy count.
    radiance  — Radiance (codeberg.org/StillDeadcode/radiance, ./radiance-nano.nix),
              the AMD-native engine serving Mistral 5 Nano: it logs
              "model ...: ready" before it opens its HTTP side, so an answering
              /health IS loaded:true (no middle state, like vk), and GET /stats
              reports the live in_flight/running/waiting counts the drain rule
              uses directly.
   max_ctx is the window the shim puts in meta.n_ctx for an engine whose
  /v1/models reports only an id. opencode's auto-context plugin reads exactly
  that to size a model, so a lane that self-reports nothing would otherwise
  inherit whatever the client guesses.
  LLM_ROUTER_PROBE_MAX_TOKENS (default 4), LLM_ROUTER_PROBE_MAX_CHARS (default 1024),
  LLM_ROUTER_DRAIN_SECS (default 180, 0 = never wait).
"""

import http.client
import json
import os
import re
import select
import shutil
import socket
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONFIG_PATH = os.environ.get("LLM_ROUTER_CONFIG", os.environ.get("SWAP_CONFIG", "/etc/llm-router.json"))
LISTEN_PORT = int(os.environ.get("LLM_ROUTER_LISTEN_PORT", os.environ.get("SWAP_LISTEN_PORT", "8080")))
# ./gpu-mode.sh writes this on every lease switch. It is the only way the shim
# can tell "the llm lease is idle" from "the card belongs to Flux or a game",
# which is exactly what an alias wake must not do. Absent = never switched,
# i.e. boot, i.e. the llm lease (nothing else can hold the card).
LEASE_FILE = os.environ.get("LLM_ROUTER_LEASE_FILE", os.environ.get("SWAP_LEASE_FILE", "/var/lib/gpu-mode/lease"))

# A health/readiness completion must never cost a model swap: both of these
# must hold (answer budget and total message text) for a request to be treated
# as a probe and answered by the live engine. Anything with a real budget or
# real content takes the normal swap path.
PROBE_MAX_TOKENS = int(os.environ.get("LLM_ROUTER_PROBE_MAX_TOKENS", os.environ.get("SWAP_PROBE_MAX_TOKENS", "4")))
PROBE_MAX_CHARS = int(os.environ.get("LLM_ROUTER_PROBE_MAX_CHARS", os.environ.get("SWAP_PROBE_MAX_CHARS", "1024")))
# Seconds to let the live engine finish an in-flight request before a swap.
# A swap with one running kills it mid-stream; at the deadline we answer 503
# and leave the running turn alone. 0 disables the wait.
DRAIN_SECS = int(os.environ.get("LLM_ROUTER_DRAIN_SECS", os.environ.get("SWAP_DRAIN_SECS", "180")))

# Endpoints whose JSON body carries the OpenAI-style `model` field.
MODEL_BODY_PATHS = {
    "/v1/chat/completions",
    "/v1/completions",
    "/v1/messages",  # the Anthropic dialect serve also speaks
    "/v1/responses",
    "/v1/embeddings",
}

# Never forwarded: connection framing is ours, not the client's (as in
# ./recallium-llm-shim.py, which this mirrors).
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}

# Metric extraction from the proxied bodies (see STATS below): the chunks are
# bytes and JSON keys are ASCII, so byte regexes are the right tool.
RE_COMPLETION = re.compile(rb'"completion_tokens":\s*(\d+)')
RE_PROMPT = re.compile(rb'"prompt_tokens":\s*(\d+)')
RE_DRAFT_N = re.compile(rb'"draft_n":\s*(\d+)')
RE_DRAFT_ACCEPT = re.compile(rb'"draft_n_accepted":\s*(\d+)')
# Both serve layers emit thinking as `"reasoning_content"` deltas (Strata's parser
# and qwen4-vk's), so one regex covers every lane. The `(?:[^"\\]|\\.)*` body
# tolerates escaped quotes inside the text.
RE_REASONING = re.compile(rb'"reasoning_content":\s*"((?:[^"\\]|\\.)*)"')

with open(CONFIG_PATH) as f:
    CFG = json.load(f)
MODELS = CFG["models"]
BY_ID = {m["id"]: m for m in MODELS}
BOOT = MODELS[0]["id"]  # the primary unit; also the boot model
# Virtual models: names that mean "the card" rather than an engine. `wake` is
# the table id to load when nothing is resident (default: the primary).
ALIASES = list(CFG.get("aliases") or [])
BY_ALIAS = {a["id"]: a for a in ALIASES}

swap_lock = threading.Lock()


def log(*a):
    print("llm-router:", *a, flush=True)


def status_of(port, timeout=3.0):
    """The engine's /v1/status JSON, or None if its serve layer is not answering."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/status", timeout=timeout) as r:
            return json.loads(r.read().decode())
    except Exception:
        return None


def llama_slots(model, timeout=3.0):
    """(loaded, in_flight) from llama-server's /slots, or (None, None).

    llama-server starts serving ONLY after the model is fully loaded, so an
    answering /slots means loaded:true; the list itself counts busy slots
    (both spellings across versions: state:"processing" and "processing":true).
    A 404/absent endpoint counts as not-live: the unit runs without --slots
    only if someone broke the run line, which is a bug to surface, not to
    route around."""
    try:
        with urllib.request.urlopen(
            f"http://127.0.0.1:{model['port']}/slots", timeout=timeout
        ) as r:
            slots = json.loads(r.read().decode())
    except Exception:
        return None, None
    if not isinstance(slots, list):
        return None, None
    busy = sum(
        1
        for s in slots
        if isinstance(s, dict)
        and (str(s.get("state", "")).lower() == "processing" or s.get("processing") is True)
    )
    return True, busy


def vk_health(model, timeout=3.0):
    """qwen4-vk's /health, or None if its serve side is not up.

    server.py builds ThreadingHTTPServer only after EngineClient.__init__ has
    spawned the `qwen4_vk` binary and read its "READY" line, so there is no
    "serve up but engine loading" middle state to distinguish: an answer means
    the model is resident."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{model['port']}/health", timeout=timeout) as r:
            return json.loads(r.read().decode())
    except Exception:
        return None


def tensorfold_models(model, timeout=3.0):
    """TensorFold's /v1/models JSON; it answers only once the checkpoint is resident."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{model['port']}/v1/models", timeout=timeout) as r:
            return json.loads(r.read().decode())
    except Exception:
        return None


def radiance_stats(model, timeout=3.0):
    """Radiance's /stats JSON, or None if its server is not up.

    Radiance (./radiance-nano.nix) logs "model <name>: ready" before it logs
    "server: listening", so there is no serve-up-but-loading window to
    distinguish: an answer means the weights are resident. /stats also carries
    in_flight, which is the drain signal this engine actually reports."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{model['port']}/stats", timeout=timeout) as r:
            return json.loads(r.read().decode())
    except Exception:
        return None


# Requests this shim is currently streaming to each engine port. The vk engine
# has no endpoint that could answer "how many requests are in flight" (single
# subprocess, single lock), so this is the only drain signal it has — and it is
# a harmless cross-check for the other kinds. Incremented when _proxy starts an
# upstream leg, decremented when that leg ends (including a client cancel).
INFLIGHT = {}
INFLIGHT_LOCK = threading.Lock()


def count_proxy(port, delta):
    with INFLIGHT_LOCK:
        INFLIGHT[port] = max(0, INFLIGHT.get(port, 0) + delta)


# Per-lane counters, exposed on GET /swap/metrics (JSON) and
# GET /swap/metrics/prometheus (Prometheus text, scraped by the Grafana stack on
# N100-NAS). The shim is the right place to measure: it is already in the path
# of every request to every engine, so one implementation covers strata, llama
# and vk lanes without any engine-side work. Numbers are cumulative since the
# shim started (a restart resets them — the journal keeps the history).
#
# tokens_out / tokens_in come from the engines' own `usage` block, which is
# present in a non-streaming response and in the final SSE chunk of a streaming
# one (parsed once per request). `stream_bytes` is the raw fallback when an
# engine reports no usage at all. draft_* is qwen4-vk's timings block: the
# DFlash2 acceptance ratio, which is the number that says whether the drafter
# is earning its keep.
#
# reasoning_chars is the thinking a turn produced, summed over the
# `"reasoning_content"` deltas; reasoning_chars_max is the worst single turn
# since the shim started — the number that says whether a lane is still
# ballooning. turns_no_tool_call counts requests that DECLARED tools (an agent
# harness always does) and answered with prose instead of a call: the turn that
# ends without one is the turn that stalls the agent.
STATS = {}
# Same counters keyed by a VIRTUAL name: "how much traffic said 'whatever is
# on the card'". A request through an alias is counted in both tables — the
# lane that did the work, and the alias that asked for it.
ALIAS_STATS = {}
STATS_LOCK = threading.Lock()
SWAPS = {"count": 0, "last_seconds": 0.0, "last_from": None, "last_to": None}
# Cold starts the shim performed on behalf of an alias (nothing was resident
# and the lease said the card was the LLM's). Distinct from SWAPS: no engine
# was stopped.
WAKES = {"count": 0, "failures": 0, "last_seconds": 0.0, "model": None}
STARTED = time.time()
_VRAM_CACHE = {"at": 0.0, "mib": None}


def stat(table, key):
    return table.setdefault(
        key,
        {
            "requests": 0,
            "errors": 0,
            "seconds": 0.0,
            "first_token_seconds": 0.0,
            "first_token_count": 0,
            "tokens_out": 0,
            "tokens_in": 0,
            "stream_bytes": 0,
            "draft_attempts": 0,
            "draft_accepted": 0,
            "reasoning_chars": 0,
            "reasoning_chars_max": 0,
            "turns_no_tool_call": 0,
        },
    )


def accumulate(table, key, acc, status, secs):
    """Fold one proxied request's counters into a lane's (or an alias's) row."""
    s = stat(table, key)
    s["requests"] += 1
    s["seconds"] += secs
    s["stream_bytes"] += acc["bytes"]
    if acc["first"] is not None:
        s["first_token_seconds"] += acc["first"]
        s["first_token_count"] += 1
    s["tokens_out"] += acc["out"]
    s["tokens_in"] += acc["in"]
    s["draft_attempts"] += acc["draft"]
    s["draft_accepted"] += acc["accepted"]
    s["reasoning_chars"] += acc["reasoning"]
    if acc["reasoning"] > s["reasoning_chars_max"]:
        s["reasoning_chars_max"] = acc["reasoning"]
    if acc["tools_declared"] and not acc["tool_calls"]:
        s["turns_no_tool_call"] += 1
    if (status or 0) >= 400:
        s["errors"] += 1


def vram_free_mib_cached():
    """amd-smi is a subprocess; a scrape every 15 s should not fork it more than
    once per 10 s, so the shim caches the reading."""
    now = time.monotonic()
    if now - _VRAM_CACHE["at"] > 10:
        _VRAM_CACHE["mib"] = free_vram_mib()
        _VRAM_CACHE["at"] = now
    return _VRAM_CACHE["mib"]


def record_swap(frm, to, seconds, ok):
    SWAPS["count"] += 1
    SWAPS["last_seconds"] = round(seconds, 1)
    SWAPS["last_from"] = frm
    SWAPS["last_to"] = to
    SWAPS["last_ok"] = ok


def loaded_of(model):
    """Is this table entry's engine loaded? (serve-up-but-loading -> False for
    strata; the live_model() caller keeps that as a weaker 'best' hint.)"""
    kind = model.get("kind")
    if kind == "llama":
        loaded, _ = llama_slots(model)
        return bool(loaded)
    if kind == "vk":
        return vk_health(model) is not None
    if kind == "tensorfold":
        return tensorfold_models(model) is not None
    if kind == "radiance":
        return radiance_stats(model) is not None
    st = status_of(model["port"])
    return bool(st and st.get("loaded"))


def inflight_of(model):
    """Requests the engine is currently answering (best-effort: a probe that
    cannot be parsed counts 0 — the same tolerance the strata path has)."""
    kind = model.get("kind")
    if kind == "llama":
        _, busy = llama_slots(model)
        return busy or 0
    if kind in ("vk", "tensorfold"):
        return INFLIGHT.get(model["port"], 0)
    if kind == "radiance":
        st = radiance_stats(model)
        return int((st or {}).get("in_flight", 0) or 0)
    st = status_of(model["port"])
    return int(((st or {}).get("activity") or {}).get("in_flight", 0) or 0)


def live_model():
    """The id of the model currently served (loaded > loading > none), or None."""
    best = None
    for m in MODELS:
        if m.get("always"):
            continue  # independent second-card lane, not the R9700 live model
        if loaded_of(m):
            return m["id"]
        if m.get("kind") in ("llama", "vk", "tensorfold", "radiance"):
            continue  # both serve exactly when loaded; there is no middle state
        if status_of(m["port"]) is not None:
            best = best or m["id"]  # serve is up but the engine is loading/unloaded
    return best


def free_vram_mib():
    try:
        out = subprocess.run(
            ["amd-smi", "metric", "-m", "--json"],
            capture_output=True, text=True, timeout=15,
        ).stdout
        data = json.loads(out)
        # amd-smi 7.2.4 shape: {"gpu_data": [{"mem_usage": {"free_vram":
        # {"value": N, "unit": "MB"}}}]}. The old flat [ {...} ] form stays as
        # a fallback; a miss returns None and the caller skips the gate, which
        # is what silently happened on first deploy — hence this comment.
        item = data["gpu_data"][0]["mem_usage"] if isinstance(data, dict) else data[0]
        return int(item["free_vram"]["value"])
    except Exception:
        return None  # like gpu-mode.sh: skip the VRAM gate if amd-smi cannot answer


def rewrite_alias_model(body_bytes, lane):
    """Replace a virtual model's name with the lane that will answer it.

    Strata's serve layer ignores a foreign `model` name, but Radiance validates
    it and returns 404. The shim has already chosen the live lane for an alias,
    so send that lane's real id upstream instead of the virtual name."""
    try:
        payload = json.loads(body_bytes.decode("utf-8"))
        if payload.get("model") not in BY_ALIAS:
            return body_bytes
        payload["model"] = lane
        return json.dumps(payload, separators=(",", ":")).encode("utf-8")
    except (AttributeError, UnicodeDecodeError, json.JSONDecodeError):
        return body_bytes


def _is_probe(body_bytes):
    """True for a liveness/readiness completion: tiny prompt AND tiny answer.

    Such requests must never cost a swap (a health check naming the "other"
    model would otherwise stop the live engine and reload a tens-of-GB model
    to emit one token). serve's /v1/chat/completions answers a foreign `model`
    name with whatever is loaded, so forwarding it to the live engine IS the
    nod. Deliberately conservative: anything with real content, tools, or a
    real answer budget is not a probe and takes the normal swap path."""
    if not body_bytes:
        return False
    try:
        b = json.loads(body_bytes.decode("utf-8", "replace"))
    except Exception:
        return False
    mt = b.get("max_tokens", b.get("max_completion_tokens"))
    if not isinstance(mt, int) or isinstance(mt, bool) or mt > PROBE_MAX_TOKENS:
        return False
    if b.get("tools"):
        return False
    msgs = b.get("messages")
    if not isinstance(msgs, list) or not msgs:
        return False
    chars = 0
    for m in msgs:
        c = m.get("content") if isinstance(m, dict) else None
        if isinstance(c, str):
            chars += len(c)
        elif isinstance(c, list):
            for p in c:
                if not isinstance(p, dict) or p.get("type", "text") != "text":
                    return False  # images/other parts: not a probe
                chars += len(p.get("text") or "")
        elif c is not None:
            return False  # content parts we do not understand: not a probe
    return chars <= PROBE_MAX_CHARS


def systemctl(action, unit):
    subprocess.run(["systemctl", action, unit], check=True, capture_output=True, timeout=300)


def wait_loaded(model, timeout_s=1500):
    """Poll until the target engine reports loaded (strata: serve says
    loaded:true; llama: /slots answers — which it only does once the model
    is fully loaded). True/False."""
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if loaded_of(model):
            return True
        try:
            active = subprocess.run(
                ["systemctl", "is-active", "--quiet", model["unit"]]
            ).returncode == 0
        except Exception:
            active = True
        if not active:
            return False  # unit gave up (condition / crash) — do not wait it out
        time.sleep(5)
    return False


def lease_mode():
    """Who gpu-mode handed the card to last. ./gpu-mode.sh writes the mode on
    every switch; a missing/empty file means gpu-mode has never run since boot,
    which is the llm lease (nothing else can hold the card). This is what keeps
    an alias wake from loading a 90 GB model while someone is gaming."""
    try:
        with open(LEASE_FILE) as f:
            mode = f.read().strip()
    except OSError:
        return "llm"
    return mode or "llm"


def wait_for_vram(need):
    """Wait (<=120 s) for `need` MiB to be free. amd-smi not answering counts
    as "go": the gate is a margin against a not-yet-dead predecessor, not a
    reservation — the same posture as gpu-mode.sh's."""
    if not need:
        return True
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        free = free_vram_mib()
        if free is None or free >= need:
            return True
        time.sleep(2)
    return False


def wake_default(alias):
    """Bring up the engine an alias falls back to when nothing is resident.
    Called only with swap_lock held, only when live_model() is None and the
    lease is the llm one. No engine is stopped — there is nothing to stop.
    True when the target is loaded."""
    wake_id = alias.get("wake") or BOOT
    if wake_id not in BY_ID:
        log(f"alias {alias['id']} names wake {wake_id}, which is not in the table")
        return False
    target = BY_ID[wake_id]
    t0 = time.monotonic()
    log(f"WAKE {wake_id} (nothing resident; unit {target['unit']})")
    if not wait_for_vram(int(target.get("vram_min_mib", 0))):
        log(f"VRAM never reached {target.get('vram_min_mib')} MiB free; starting anyway")
    try:
        systemctl("start", target["unit"])
    except Exception as e:
        log(f"start {target['unit']} failed: {e}")
        WAKES["failures"] += 1
        return False
    if wait_loaded(target):
        secs = time.monotonic() - t0
        WAKES["count"] += 1
        WAKES["last_seconds"] = round(secs, 1)
        WAKES["model"] = wake_id
        log(f"wake done in {secs:.0f}s: {wake_id} loaded")
        return True
    WAKES["failures"] += 1
    log(f"FAILED to bring up {wake_id}; journalctl -u {target['unit']}")
    return False


def do_swap(target_id):
    """Stop the live engine, start BY_ID[target_id], wait ready. True on success.

    Called ONLY with swap_lock held and a live model that is not target_id.
    Every systemctl failure lands on the 503/rollback path, never a traceback:
    a failure BEFORE the stop touched anything needs no rollback; after the
    start attempt we put the old unit back."""
    target = BY_ID[target_id]
    cur_id = live_model()
    if cur_id is None:
        return None  # not ours to start (see the lease invariant)
    if cur_id == target_id:
        return True  # someone else already made the swap while we queued
    cur = BY_ID[cur_id]
    # Never pull the model out from under a running request: the other client's
    # turn would be killed mid-stream (which is what made the card feel like it
    # "kept restarting"). Wait for it to drain; if it is still busy at the
    # deadline, answer 409 and leave it alone — a single-slot engine queues,
    # it does not cancel.
    deadline = time.monotonic() + DRAIN_SECS
    waited = False
    while time.monotonic() < deadline:
        busy = inflight_of(cur)
        if busy <= 0:
            break
        if not waited:
            log(f"WAIT {cur_id}: {busy} request(s) in flight; swapping to {target_id} "
                f"when it finishes (max {DRAIN_SECS}s)")
            waited = True
        time.sleep(2)
    else:
        if DRAIN_SECS > 0:
            busy = inflight_of(cur)
            if busy > 0:
                log(f"BUSY {cur_id}: {busy} request(s) still in flight after {DRAIN_SECS}s; "
                    f"not swapping to {target_id}")
                return "busy"
    log(f"SWAP {cur_id} -> {target_id} (unit {target['unit']})")
    t0 = time.monotonic()
    try:
        systemctl("stop", cur["unit"])
    except Exception as e:
        log(f"stop {cur['unit']} failed: {e}; the live model stays put")
        return False
    if not wait_for_vram(int(target.get("vram_min_mib", 0))):
        log(f"VRAM did not reach {target.get('vram_min_mib')} MiB free; "
            f"starting anyway (before_load may stop sd-server)")
    started = True
    try:
        systemctl("start", target["unit"])
    except Exception as e:
        log(f"start {target['unit']} failed: {e}")
        started = False
    if started and wait_loaded(target):
        secs = time.monotonic() - t0
        record_swap(cur_id, target_id, secs, True)
        log(f"swap done in {secs:.0f}s: {target_id} loaded")
        return True
    record_swap(cur_id, target_id, time.monotonic() - t0, False)
    log(f"FAILED to bring up {target_id}; rolling {cur_id} back")
    try:
        systemctl("start", cur["unit"])
    except Exception as e:
        log(f"rollback start of {cur['unit']} failed too: {e}")
    return False


def route(target_id):
    """Resolve a request to (engine port, lane id), or (None, None, 503/409 body)."""
    target = BY_ID.get(target_id)
    if target is not None and target.get("always"):
        # Independent second-card lane: no R9700 live-model, lease or swap.
        if not loaded_of(target):
            try:
                systemctl("start", target["unit"])
            except Exception as e:
                return None, None, {"error": {"type": "server_error", "message": f"could not start always-on model {target_id}: {e}"}}
            if not wait_loaded(target):
                return None, None, {"error": {"type": "unavailable", "message": f"always-on model {target_id} did not become ready"}}
        return target["port"], target_id, None
    alias = BY_ALIAS.get(target_id)
    if alias is not None:
        # A virtual model names the CARD, not an engine: whatever is resident
        # answers and a swap is never considered. If nothing is resident the
        # alias may wake its `wake` target, but only while gpu-mode says the
        # card is on the llm lease — a background agent must not take VRAM
        # away from Flux or a game.
        live = live_model()
        if live is None:
            mode = lease_mode()
            if mode != "llm":
                return None, None, {
                    "error": {
                        "type": "unavailable",
                        "message": f"the R9700 is leased to gpu-mode {mode}: nothing is loaded, and "
                        "the shim will not start a model while the card belongs to something else "
                        "— run `gpu-mode llm` on zen3-nixos",
                    }
                }
            with swap_lock:
                live = live_model()  # a parallel request may have woken it while we queued
                if live is None:
                    wake_id = alias.get("wake") or BOOT
                    if not wake_default(alias):
                        return None, None, {
                            "error": {
                                "type": "server_error",
                                "message": f"alias {target_id} could not load {wake_id}: "
                                f"journalctl -u {BY_ID[wake_id]['unit']}",
                            }
                        }
                    live = live_model()
            if live is None:
                return None, None, {
                    "error": {"type": "unavailable", "message": "the card went idle mid-wake"}
                }
        return BY_ID[live]["port"], live, None

    live = live_model()
    if live is None:
        return None, None, {
            "error": {
                "type": "unavailable",
                "message": "no Strata engine is running: the R9700 is off the llm lease "
                "— run `gpu-mode llm` on zen3-nixos (the shim never starts a model itself)",
            }
        }
    if live != target_id and target_id in BY_ID:
        with swap_lock:
            ok = do_swap(target_id)
        if ok is None:
            return None, None, {"error": {"type": "unavailable", "message": "the card went idle mid-swap"}}
        if ok == "busy":
            return None, None, {
                "_status": 409,
                "error": {
                    "type": "conflict",
                    "message": f"{BY_ID[live]['id']} is still answering a request; retry to switch to "
                    f"{target_id} when it finishes (nothing was stopped)",
                }
            }
        if not ok:
            return None, None, {
                "error": {
                    "type": "server_error",
                    "message": f"swap to {target_id} failed and {BY_ID[live]['id']} was restarted; "
                    f"journalctl -u {BY_ID[live]['unit']} -u {BY_ID[target_id]['unit']}",
                }
            }
    return BY_ID[target_id]["port"], target_id, None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "llm-router/1"

    def _send(self, code, body: bytes, ctype="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj).encode())

    def _advertise(self):
        """GET /v1/models: every family, llama-router-style (unloaded = loads on use).

        This is the single source of truth the fleet's clients read: opencode's
        auto-context plugin builds its model picker from here, so an engine that
        answers /v1/models with only an id (qwen4-vk's server.py) still needs a
        status and a context window — the shim knows both (which unit is live,
        what --max-ctx it was started with) and fills them in."""
        data, seen = [], set()
        live = live_model()
        for m in MODELS:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{m['port']}/v1/models", timeout=4) as r:
                    theirs = json.loads(r.read().decode()).get("data", [])
                for d in theirs:
                    if d.get("id") in seen:
                        continue
                    seen.add(d.get("id"))
                    if "status" not in d:
                        is_live = loaded_of(m) if m.get("always") else d.get("id") == live
                        d["status"] = {"value": "loaded" if is_live else "unloaded"}
                    if "meta" not in d and m.get("max_ctx"):
                        d["meta"] = {"n_ctx": int(m["max_ctx"])}
                    data.append(d)
            except Exception:
                pass
            if m["id"] not in seen:
                seen.add(m["id"])
                is_live = loaded_of(m) if m.get("always") else m["id"] == live
                entry = {"id": m["id"], "object": "model",
                         "status": {"value": "loaded" if is_live else "unloaded"}}
                if m.get("max_ctx"):
                    entry["meta"] = {"n_ctx": int(m["max_ctx"])}
                data.append(entry)
        # The virtual names. "loaded" whenever an engine is resident — an alias
        # never pays a swap, so its window and its modalities are the LIVE
        # engine's, whatever it happens to be; when nothing is resident they are
        # the wake target's, which is what the alias will load on the first
        # request.
        by_id = {d.get("id"): d for d in data}
        for a in ALIASES:
            ctx_src = BY_ID[live] if live else BY_ID[a.get("wake") or BOOT]
            arch_src = by_id.get(live) if live else None
            entry = {
                "id": a["id"],
                "object": "model",
                "status": {"value": "loaded" if live else "unloaded"},
                "architecture": (arch_src or {}).get("architecture") or {
                    "input_modalities": a.get("modalities") or ["text", "image"],
                    "output_modalities": ["text"],
                },
            }
            if (arch_src or {}).get("meta", {}).get("n_ctx"):
                entry["meta"] = {"n_ctx": int(arch_src["meta"]["n_ctx"])}
            elif ctx_src.get("max_ctx"):
                entry["meta"] = {"n_ctx": int(ctx_src["max_ctx"])}
            if a.get("description"):
                entry["description"] = a["description"]
            if a["id"] not in seen:
                seen.add(a["id"])
                data.append(entry)
        self._json(200, {"object": "list", "data": data,
                         "swap": {"live": live, "default": BOOT,
                                  "aliases": [a["id"] for a in ALIASES]}})

    def _status_stub(self):
        """GET /v1/status with nothing live: gpu-mode.sh's json_field still parses this."""
        self._json(503, {"service": "llm-router", "model": None, "loaded": False,
                         "auto_load": False, "models": [m["id"] for m in MODELS],
                         "hint": "gpu-mode llm"})

    def _metrics(self):
        """GET /swap/metrics — the shim's own counters, per lane.

        Cumulative since the shim started. `tok_per_s` is tokens_out / seconds
        the shim spent proxying that lane, which is the honest number for a
        single-slot engine: it counts the request's whole wall time, prefill
        included, so it sits below the engine's own decode-only figure."""
        live = live_model()
        with STATS_LOCK:
            rows = []
            for m in MODELS:
                s = STATS.get(m["id"]) or {}
                secs = s.get("seconds", 0.0)
                out = s.get("tokens_out", 0)
                first_n = s.get("first_token_count", 0)
                draft = s.get("draft_attempts", 0)
                rows.append({
                    "model": m["id"],
                    "unit": m["unit"],
                    "port": m["port"],
                    "kind": m.get("kind", "strata"),
                    "live": loaded_of(m) if m.get("always") else m["id"] == live,
                    "inflight": INFLIGHT.get(m["port"], 0),
                    "requests": s.get("requests", 0),
                    "errors": s.get("errors", 0),
                    "seconds_busy": round(secs, 2),
                    "tokens_out": out,
                    "tokens_in": s.get("tokens_in", 0),
                    "stream_bytes": s.get("stream_bytes", 0),
                    "tok_per_s": round(out / secs, 1) if secs > 0 and out else None,
                    # Rough prefill rate: everything before the first token IS the
                    # prefill (plus a little framing), so tokens_in / first-token
                    # time is the closest thing to a prefill number an OpenAI-shaped
                    # response gives. Prefix-cached turns inflate it, which is the
                    # point: it is the rate the caller actually experiences.
                    "prefill_tok_s_approx": (
                        round(s.get("tokens_in", 0) / s["first_token_seconds"], 1)
                        if s.get("tokens_in") and s.get("first_token_seconds")
                        else None
                    ),
                    "first_token_s_avg": (
                        round(s["first_token_seconds"] / first_n, 3) if first_n else None
                    ),
                    "draft_attempts": draft,
                    "draft_accepted": s.get("draft_accepted", 0),
                    "draft_accept_pct": (
                        round(100.0 * s["draft_accepted"] / draft, 1) if draft else None
                    ),
                    "reasoning_chars": s.get("reasoning_chars", 0),
                    "reasoning_chars_max": s.get("reasoning_chars_max", 0),
                    # Chars of thinking per request — the number that trends up
                    # when a lane starts looping, and drops when a thinking budget
                    # is in force.
                    "reasoning_chars_per_request": (
                        round(s["reasoning_chars"] / s["requests"], 1) if s.get("requests") else None
                    ),
                    "turns_no_tool_call": s.get("turns_no_tool_call", 0),
                })
            # A virtual name gets its own row: how many requests said "whatever
            # is on the card", and how much work that ask produced. The tokens
            # are also counted against the lane that did them.
            alias_rows = []
            for a in ALIASES:
                s = ALIAS_STATS.get(a["id"]) or {}
                secs = s.get("seconds", 0.0)
                out = s.get("tokens_out", 0)
                alias_rows.append({
                    "alias": a["id"],
                    "wake": a.get("wake") or BOOT,
                    "live": live,
                    "requests": s.get("requests", 0),
                    "errors": s.get("errors", 0),
                    "seconds_busy": round(secs, 2),
                    "tokens_out": out,
                    "tokens_in": s.get("tokens_in", 0),
                    "tok_per_s": round(out / secs, 1) if secs > 0 and out else None,
                    "reasoning_chars": s.get("reasoning_chars", 0),
                    "turns_no_tool_call": s.get("turns_no_tool_call", 0),
                })
        return {
            "service": "llm-router",
            "started": STARTED,
            "uptime_seconds": round(time.time() - STARTED, 1),
            "live": live,
            "vram_free_mib": vram_free_mib_cached(),
            "swaps": SWAPS,
            "wakes": WAKES,
            "lease": lease_mode(),
            "models": rows,
            "aliases": alias_rows,
        }

    def _metrics_prometheus(self):
        """The same counters in Prometheus text format, for the scrape on N100-NAS."""
        m = self._metrics()
        lines = [
            f"strata_swap_uptime_seconds {m['uptime_seconds']}",
            f"strata_swap_swaps_total {m['swaps']['count']}",
            f"strata_swap_swap_seconds_last {m['swaps']['last_seconds']}",
            f"strata_swap_wakes_total {m['wakes']['count']}",
            f"strata_swap_wake_seconds_last {m['wakes']['last_seconds']}",
        ]
        if m["vram_free_mib"] is not None:
            lines.append(f"strata_swap_vram_free_mib {m['vram_free_mib']}")
        for r in m["models"]:
            q = f'model="{r["model"]}"'
            lines += [
                f"strata_swap_requests_total{{{q}}} {r['requests']}",
                f"strata_swap_errors_total{{{q}}} {r['errors']}",
                f"strata_swap_seconds_total{{{q}}} {r['seconds_busy']}",
                f"strata_swap_tokens_out_total{{{q}}} {r['tokens_out']}",
                f"strata_swap_tokens_in_total{{{q}}} {r['tokens_in']}",
                f"strata_swap_stream_bytes_total{{{q}}} {r['stream_bytes']}",
                f"strata_swap_inflight{{{q}}} {r['inflight']}",
                f"strata_swap_model_loaded{{{q}}} {1 if r['live'] else 0}",
            ]
            if r["first_token_s_avg"] is not None:
                lines.append(f"strata_swap_first_token_seconds_avg{{{q}}} {r['first_token_s_avg']}")
            if r["prefill_tok_s_approx"] is not None:
                lines.append(f"strata_swap_prefill_tok_s_approx{{{q}}} {r['prefill_tok_s_approx']}")
            if r["draft_attempts"]:
                lines.append(f"strata_swap_draft_attempts_total{{{q}}} {r['draft_attempts']}")
                lines.append(f"strata_swap_draft_accepted_total{{{q}}} {r['draft_accepted']}")
            lines.append(f"strata_swap_reasoning_chars_total{{{q}}} {r['reasoning_chars']}")
            lines.append(f"strata_swap_reasoning_chars_max{{{q}}} {r['reasoning_chars_max']}")
            lines.append(f"strata_swap_turns_no_tool_call_total{{{q}}} {r['turns_no_tool_call']}")
        for r in m["aliases"]:
            q = f'alias="{r["alias"]}"'
            lines += [
                f"strata_swap_alias_requests_total{{{q}}} {r['requests']}",
                f"strata_swap_alias_errors_total{{{q}}} {r['errors']}",
                f"strata_swap_alias_seconds_total{{{q}}} {r['seconds_busy']}",
                f"strata_swap_alias_tokens_out_total{{{q}}} {r['tokens_out']}",
                f"strata_swap_alias_tokens_in_total{{{q}}} {r['tokens_in']}",
                f"strata_swap_alias_reasoning_chars_total{{{q}}} {r['reasoning_chars']}",
                f"strata_swap_alias_turns_no_tool_call_total{{{q}}} {r['turns_no_tool_call']}",
            ]
        return "\n".join(lines) + "\n"

    CLIENT_POLL = 0.5  # seconds between downstream EOF checks

    def _client_gone(self):
        """True when the downstream peer has closed its end of the connection.

        `select` marks a socket readable on EOF (FIN) and MSG_PEEK then returns
        b"" without consuming anything. Unexpected early data is NOT treated as
        gone (a pipelining client is merely ignored)."""
        try:
            r, _, _ = select.select([self.connection], [], [], 0)
            if not r:
                return False
            return self.connection.recv(1, socket.MSG_PEEK) == b""
        except (OSError, ValueError):
            return True

    def _proxy(self, method, body=None, model_id=None, alias_id=None):
        """Stream through to `self.upstream_port` (chunk-by-chunk: SSE included),
        and CANCEL the upstream the moment the downstream client disappears.

        A prefill can run for many minutes before the first response byte
        exists, so a blocking read can never notice a dead client: the request
        then runs to completion into a socket nobody is reading (measured
        2026-11-23 — a 102K prefill kept grinding for 8 min after its clients
        were cut off at the firewall). So the upstream leg runs in a worker
        thread and this thread watches the client socket; on EOF we close the
        upstream connection, which is how llama-server is told the client is
        gone ("client disconnected") and stops the request dead.

        Framing: http.client already decoded any chunked encoding, and we do
        not re-chunk — so the proxied response is NOT keep-alive: the close is
        the framing when there is no Content-Length (and nginx copes with
        close-delimited upstreams fine; it is itself a fresh downstream
        connection per request either way)."""
        self.close_connection = True
        port = self.upstream_port
        count_proxy(port, 1)  # the only in-flight signal a `vk` engine has
        cancelled = threading.Event()
        state = {"conn": None}
        t0 = time.monotonic()
        acc = {
            "bytes": 0, "first": None, "out": 0, "in": 0,
            "draft": 0, "accepted": 0, "status": None,
            "reasoning": 0, "tool_calls": False,
            "tools_declared": b'"tools"' in (body or b""),
        }

        def absorb(chunk):
            """Count the streamed bytes and lift `usage` / `timings` out of them.

            Each key is taken ONCE per request: OpenAI-style `usage` appears in a
            non-streaming body and in the final SSE chunk (qwen4-vk's server.py
            emits both `usage` and its own `timings` block with draft_n /
            draft_n_accepted). A chunk boundary can split the JSON, so the regex
            only counts what is fully inside a chunk — a missed tail costs one
            number, never a wrong one."""
            acc["bytes"] += len(chunk)
            if acc["first"] is None:
                acc["first"] = time.monotonic() - t0
            if b'"completion_tokens"' in chunk:
                m = RE_COMPLETION.search(chunk)
                if m:
                    acc["out"] += int(m.group(1))
            if b'"prompt_tokens"' in chunk:
                m = RE_PROMPT.search(chunk)
                if m:
                    acc["in"] += int(m.group(1))
            if b'"draft_n_accepted"' in chunk:
                m = RE_DRAFT_ACCEPT.search(chunk)
                if m:
                    acc["accepted"] += int(m.group(1))
                m = RE_DRAFT_N.search(chunk)
                if m:
                    acc["draft"] += int(m.group(1))
            if b'"reasoning_content"' in chunk:
                acc["reasoning"] += sum(len(m.group(1)) for m in RE_REASONING.finditer(chunk))
            if b'"tool_calls"' in chunk:
                acc["tool_calls"] = True

        def upstream():
            conn = None
            try:
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3700)
                state["conn"] = conn
                if cancelled.is_set():
                    return
                conn.request(method, self.path, body=body, headers=self._headers())
                resp = conn.getresponse()
                acc["status"] = resp.status
                if cancelled.is_set():
                    return
                self.send_response(resp.status, resp.reason)
                for k, v in resp.getheaders():
                    if k.lower() not in HOP_BY_HOP:
                        self.send_header(k, v)
                self.end_headers()
                while not cancelled.is_set():
                    # read(), unlike read1(), can wait to fill its requested
                    # size. With a trickling SSE upstream that held back each
                    # token until 64 KiB had accumulated; read1() returns the
                    # bytes already available (one upstream chunk at most).
                    chunk = resp.read1(64 * 1024)
                    if not chunk:
                        break
                    absorb(chunk)
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass  # client hung up mid-stream; the watcher logs the cancel
            except Exception as e:
                if not cancelled.is_set():
                    log(f"proxy {method} {self.path} -> :{port} failed: {e}")
                    try:
                        self._json(502, {"error": {"type": "bad_gateway", "message": f"llm-router: {e}"}})
                    except Exception:
                        pass
            finally:
                count_proxy(port, -1)
                secs = time.monotonic() - t0
                with STATS_LOCK:
                    if model_id:
                        accumulate(STATS, model_id, acc, acc["status"], secs)
                    if alias_id:
                        accumulate(ALIAS_STATS, alias_id, acc, acc["status"], secs)
                if conn is not None:
                    try:
                        conn.close()
                    except Exception:
                        pass

        t = threading.Thread(target=upstream, daemon=True)
        t.start()
        while t.is_alive():
            if self._client_gone():
                cancelled.set()
                conn = state["conn"]
                if conn is not None:
                    # shutdown(), not close(): close() on a socket whose fd is
                    # held by the worker's blocked read sends no FIN at all, so
                    # the engine never learns. shutdown() emits it immediately.
                    usock = getattr(conn, "sock", None)
                    if usock is not None:
                        try:
                            usock.shutdown(socket.SHUT_RDWR)
                        except Exception:
                            pass
                    try:
                        conn.close()
                    except Exception:
                        pass
                log(f"CANCEL {method} {self.path} -> :{self.upstream_port} (client gone)")
                return
            t.join(self.CLIENT_POLL)

    def _headers(self):
        h = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        # Forward the ORIGINAL Host: IP hosts always pass serve's rebinding guard and
        # the public names are in allowed_hosts (serve/server.py host_allowed()).
        return h

    def _pick_target(self, body_bytes):
        """The model a request asks for, exactly — a table engine OR a virtual
        alias. Anything unknown/absent -> None, i.e. the live engine untouched.
        (An unknown name already goes to whatever is live, so an alias would
        work by accident; naming it here is what makes it advertised, drained
        and counted rather than a typo that happens to land.)"""
        if not body_bytes:
            return None
        try:
            asked = json.loads(body_bytes.decode("utf-8", "replace")).get("model")
        except Exception:
            return None
        if isinstance(asked, str) and (asked in BY_ID or asked in BY_ALIAS):
            return asked
        return None

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/v1/models":
            return self._advertise()
        if path in ("/swap/metrics", "/v1/swap/metrics"):
            return self._json(200, self._metrics())
        if path in ("/swap/metrics/prometheus", "/v1/swap/metrics/prometheus"):
            return self._send(200, self._metrics_prometheus().encode(), "text/plain; charset=utf-8")
        live = live_model()
        if live is None:
            if path == "/v1/status":
                return self._status_stub()
            return self._json(503, {"error": {"type": "unavailable", "message": "the LLM lease is off: gpu-mode llm"}})
        if path == "/v1/status" and BY_ID[live].get("kind") in ("llama", "vk", "tensorfold", "radiance"):
            # Synthesize the strata-dialect /v1/status: neither engine has one
            # (a proxy pass would 404), and gpu-mode.sh's
            # json_field(loaded/in_flight/model) on :8080 must keep reading
            # the truth for whichever engine is live.
            return self._json(200, {
                "service": "llm-router",
                "engine": {"llama": "llama.cpp", "vk": "qwen4-vk", "tensorfold": "tensorfold", "radiance": "radiance"}.get(
                    BY_ID[live].get("kind"), "strata"
                ),
                "model": live,
                "loaded": True,
                "in_flight": inflight_of(BY_ID[live]),
                "auto_load": False,
                "models": [m["id"] for m in MODELS],
            })
        self.upstream_port = BY_ID[live]["port"]
        return self._proxy("GET", model_id=live)

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        n = int(self.headers.get("Content-Length") or 0)
        if n > 64 * 1024 * 1024:
            return self._json(413, {"error": {"type": "invalid_request", "message": "llm-router: body too large"}})
        body = self.rfile.read(n) if n else b""
        target = self._pick_target(body) if path in MODEL_BODY_PATHS else None
        always_target = target in BY_ID and BY_ID[target].get("always", False)
        if target is not None and target not in BY_ALIAS and not always_target and _is_probe(body):
            # "Are you still there?" is answered by whatever is live: a reload
            # (tens of GB, tens of seconds) to emit one token is pure waste, and
            # it would stop another client's turn. serve answers a foreign
            # `model` name with the loaded engine — this is the nod. (An alias
            # already goes to the live engine and gets its real id rewritten.)
            live_now = live_model()
            if live_now is not None and live_now != target:
                log(f"NOD {target} -> {live_now} (probe: {n} body bytes; no swap)")
            target = None
        if target is None:
            live = live_model()
            if live is None:
                return self._json(503, {"error": {"type": "unavailable", "message": "the LLM lease is off: gpu-mode llm"}})
            port, lane, err = BY_ID[live]["port"], live, None
        else:
            port, lane, err = route(target)
        if err:
            if target in BY_ALIAS:
                # The alias asked and the shim could not answer (leased away,
                # or the wake failed). Count it: a virtual lane that is refused
                # is as interesting as one that is served.
                with STATS_LOCK:
                    s = stat(ALIAS_STATS, target)
                    s["requests"] += 1
                    s["errors"] += 1
            return self._json(err.pop("_status", 503), err)
        if target in BY_ALIAS:
            body = rewrite_alias_model(body, lane)
        self.upstream_port = port
        # `target` is only set when the request named a table model or an alias,
        # and after a successful swap the live lane IS that target; anything
        # else goes to whatever is live. Either way the per-lane counters key on
        # the engine that actually answered, and a request that came in through
        # a virtual name is additionally counted against that name.
        return self._proxy("POST", body, model_id=lane, alias_id=target if target in BY_ALIAS else None)

    do_PUT = do_POST  # serve has none today; treat like POST for completeness

    def log_message(self, fmt, *args):  # quiet: swaps log themselves, request noise does not
        pass


if __name__ == "__main__":
    # systemctl/amd-smi come from the unit's `path` (systemd + amd-smi). They
    # are only WARNINGS at start: amd-smi failing at boot is a reason to skip
    # the VRAM gate (free_vram_mib -> None), not to leave :8080 unbound.
    for u in ("systemctl", "amd-smi"):
        if not shutil.which(u):
            log(f"WARNING: {u} not on PATH; swaps needing it will fail (check the unit's path=)")
    log(f"listening on 127.0.0.1:{LISTEN_PORT}; models: "
        + ", ".join(f"{m['id']} -> :{m['port']} ({m['unit']})" for m in MODELS))
    if ALIASES:
        log("virtual models: "
            + ", ".join(f"{a['id']} -> whatever is resident (wake {a.get('wake') or BOOT})" for a in ALIASES))
    ThreadingHTTPServer(("127.0.0.1", LISTEN_PORT), Handler).serve_forever()
