# qwen4-vk — the max-speed Qwen4-35B-A3B engine for THIS exact card.
#
# harsha-gouru/qwen4-vk (MIT) is a from-scratch C++17 + Vulkan 1.3 engine
# (45 GLSL compute shaders, RDNA4 Wave64 subgroups + VK_KHR_cooperative_matrix
# WMMA) measured on an R9700 gfx1201: NVFP4-packed routed MoE + per-row FP8
# dense, the 20B Engram CPU-mmapped (0 GiB VRAM), RadixArk DFlash2 K=4
# (the binary's `--spec-k` default) — at the `5300c0d` pin upstream measures
# **130.1 tok/s B=1 / 173.9 tok/s with DFlash2 at 26.52 GiB VRAM / 262K
# lossless FP16 KV**, ~1.7× our Strata #7774 lane. Zero ROCm, zero GGUF: it
# packs the official Qwen/Qwen4-35B-A3B-FP8 safetensors directly.
#
# Built at the pinned main commit (the repo is days old and moving; the
# benchmark numbers in ./qwen4-vk.nix are from this tree). `nix build
# .#qwen4-vk` — no HIP, no rocm10-runtime, just g++ + glslc + vulkan-loader.
# The weights are NOT in the derivation: scripts/fetch-qwen4-vk.sh +
# scripts/pack-qwen4-vk.sh build the runtime pack on /models-nvme.
#
# One upstream wart is patched here: repack_dense_fp8.py and pack_mtp.py
# hardcode the author's /home/sri/... model root; the patch makes it read
# $QWEN4_VK_MODELS (defaults unchanged), which is how ./qwen4-vk.nix and the
# pack script point them at /models-nvme.
{
  lib,
  stdenv,
  fetchFromGitHub,
  shaderc, # glslc
  vulkan-headers,
  vulkan-loader,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "qwen4-vk";
  version = "0-unstable-2026-12-05";

  src = fetchFromGitHub {
    owner = "harsha-gouru";
    repo = "qwen4-vk";
    rev = "5300c0d82d9fc2fe8c7b43933045b1d51aba5a90";
    hash = "sha256-UhnYwMbbuji1u8qLSzwMj0Ux4LlHJlfkrNj0PzEIn/c=";
  };

  nativeBuildInputs = [
    shaderc # Makefile: GLSLC := glslc
    stdenv.cc
  ];
  buildInputs = [
    vulkan-headers # <vulkan/vulkan.h>
    vulkan-loader # -lvulkan
  ];

  postPatch = ''
        substituteInPlace repack_dense_fp8.py \
          --replace-fail 'import json, time' 'import json, os, time' \
          --replace-fail 'Path("/home/sri/Projects/qwen4-vk/models/qwen4-nvfp4-bf16")' \
            'Path(os.environ.get("QWEN4_VK_MODELS", os.path.expanduser("~/Projects/qwen4-vk/models")) + "/qwen4-nvfp4-bf16")'
        substituteInPlace pack_mtp.py \
          --replace-fail 'import json, time' 'import json, os, time' \
          --replace-fail 'Path("/home/sri/Projects/qwen4-vk/models/Qwen4-35B-A3B-FP8")' \
            'Path(os.environ.get("QWEN4_VK_MODELS", os.path.expanduser("~/Projects/qwen4-vk/models")) + "/Qwen4-35B-A3B-FP8")' \
          --replace-fail 'Path("/home/sri/Projects/qwen4-vk/models/qwen4-nvfp4-bf16")' \
            'Path(os.environ.get("QWEN4_VK_MODELS", os.path.expanduser("~/Projects/qwen4-vk/models")) + "/qwen4-nvfp4-bf16")'

    # ---- the thinking budget (ours, not upstream's) --------------------------
    # The engine has no thinking cap: `max_new_tokens` bounds the WHOLE turn, so a
    # turn that keeps reasoning runs out of tokens and never answers.  On live
    # agent traffic that is exactly what this model does (docs/qwen4-35b.md):
    # 52,018 and 47,972 characters of reasoning in single turns of the opencode
    # session on this lane, and 5 of its heaviest turns end in prose with no tool
    # call at all.  serve therefore stops the first engine pass at
    # $QWEN4_VK_THINKING_BUDGET tokens, writes the model's own `</think>` into the
    # token stream, and runs a second pass whose prompt is the original one plus
    # everything generated plus that close tag.  That prompt is the engine's live
    # state plus one token, so restore_best_checkpoint's "live state is already an
    # exact prefix" fast path (qwen4_vk.cpp:1262) makes the second pass cheap.
    # QWEN4_VK_THINKING_BUDGET=0 gives upstream's single pass back.
    cat > thinking_budget.py <<'PYEOF'
    """Thinking budget for the qwen4-vk serve layer (this repo's patch)."""
    # os, not sys: this nixpkgs python build has no sys.environ (os.environ does).
    import os

    BUDGET = int(os.environ.get("QWEN4_VK_THINKING_BUDGET", "8000"))


    def thinking_open(engine, ids):
        """True when the generation prompt is pre-opened inside <think>: the turn
        has a reasoning block to cap.  With thinking off the template writes
        <think></think>, so injecting a close tag would land in the answer."""
        o = engine.tok.token_to_id("<think>")
        c = engine.tok.token_to_id("</think>")
        return o is not None and o in ids[-4:] and c not in ids[-4:]


    def stream_budgeted(engine, ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed):
        """(kind, val) events for one turn, with the reasoning block capped at BUDGET."""
        close = engine.tok.token_to_id("</think>")
        budget = BUDGET if (close is not None and 0 < BUDGET < max_tokens and thinking_open(engine, ids)) else 0
        if not budget:
            yield from engine.generate_stream(ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed)
            return
        first = min(max_tokens, budget)
        gen = []
        meta = None
        for kind, val in engine.generate_stream(ids, first, temperature, top_p, top_k, presence_penalty, seed):
            if kind == "token":
                gen.append(val)
                yield kind, val
            else:
                meta = val
        if close in gen or len(gen) < first:
            # the model closed its own thinking, or the pass ended on a stop token:
            # the turn was already complete, nothing to inject.
            return
        gen.append(close)
        yield ("token", close)
        rest = max_tokens - len(gen)
        if rest <= 0:
            return
        meta2 = None
        for kind, val in engine.generate_stream(ids + gen, rest, temperature, top_p, top_k, presence_penalty, seed):
            if kind == "token":
                gen.append(val)
                yield kind, val
            else:
                meta2 = val
        merged = dict(meta2 or {})
        merged["generated"] = gen
        merged["prefill_ms"] = (meta or {}).get("prefill_ms", 0.0) + (meta2 or {}).get("prefill_ms", 0.0)
        merged["draft_n"] = (meta or {}).get("draft_n", 0) + (meta2 or {}).get("draft_n", 0)
        merged["draft_n_accepted"] = (meta or {}).get("draft_n_accepted", 0) + (meta2 or {}).get("draft_n_accepted", 0)
        yield ("done", merged)


    def generate_budgeted_meta(engine, ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed):
        """The non-streaming shape: collect the budgeted stream into one meta dict."""
        gen = []
        meta = None
        for kind, val in stream_budgeted(engine, ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed):
            if kind == "token":
                gen.append(val)
            else:
                meta = val
        # The handler downstream reads meta["prefill_ms"] / meta["gen_tps"] /
        # meta["draft_n"] unconditionally.  A meta is missing when the engine's
        # stdout ends without a done line (the engine process died mid-turn — the
        # 2026-12-11 vk lane did exactly that at 1813 tokens), so never hand back
        # a dict that lacks them: a KeyError here is a 500 and a dead lane.
        meta = dict(meta or {})
        meta.setdefault("generated", gen)
        meta.setdefault("prefill_ms", 0.0)
        meta.setdefault("gen_ms", 0.0)
        meta.setdefault("gen_tps", 0.0)
        meta.setdefault("cached_tokens", 0)
        meta.setdefault("draft_n", 0)
        meta.setdefault("draft_n_accepted", 0)
        return meta
    PYEOF
    substituteInPlace server.py \
      --replace-fail 'ROOT = pathlib.Path(__file__).resolve().parent' \
        'ROOT = pathlib.Path(__file__).resolve().parent
    from thinking_budget import generate_budgeted_meta, stream_budgeted' \
      --replace-fail 'for kind, val in engine.generate_stream(ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed):' \
        'for kind, val in stream_budgeted(engine, ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed):' \
      --replace-fail 'meta = engine.generate_ids(ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed)' \
        'meta = generate_budgeted_meta(engine, ids, max_tokens, temperature, top_p, top_k, presence_penalty, seed)'
  '';

  # The Makefile's qwen4_vk target depends on vk_abi.h but doesn't declare it;
  # a single `make all` builds all 45 SPIR-V shaders + the binary anyway.
  makeFlags = [ "CXX=${stdenv.cc.targetPrefix}c++" ];

  installPhase = ''
    runHook preInstall

    # server.py resolves its engine binary as ROOT/qwen4_vk (ROOT = the
    # script's own directory), so the binary, the compiled shaders and the
    # python scripts must share one directory — that is $out/share/qwen4-vk.
    install -Dm755 qwen4_vk $out/share/qwen4-vk/qwen4_vk
    install -Dm644 -t $out/share/qwen4-vk/shaders shaders/*.spv
    install -Dm644 -t $out/share/qwen4-vk *.py

    mkdir -p $out/bin
    ln -s ../share/qwen4-vk/qwen4_vk $out/bin/qwen4_vk

    runHook postInstall
  '';

  meta = {
    description = "Pure-Vulkan Qwen4-35B-A3B engine (NVFP4 MoE + FP8 dense + DFlash2), measured 130 tok/s B=1 / 174 tok/s with DFlash2 on an R9700";
    homepage = "https://github.com/harsha-gouru/qwen4-vk";
    license = lib.licenses.mit;
    mainProgram = "qwen4_vk";
  };
})
