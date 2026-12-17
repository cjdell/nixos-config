import { readFileSync } from "node:fs"
import { Model, Plugin, Provider } from "@opencode/plugin"

// Unified dynamic-provider plugin: ONE plugin, given a LIST of OpenAI-compatible
// servers, registers every model each server advertises — no per-endpoint
// plugin files.
//
// For each entry in SERVERS (below) it probes that server's `/models` endpoint
// and adds one OpenCode model per reported entry, using the server-advertised
// ID, `meta.n_ctx` (or `max_model_len` when the server omits it) as the
// context limit, and `architecture.{input,output}_modalities` as
// capabilities (or the entry's static `input`/`output` when it omits those).
// Adding or removing a model on any server, or changing n_ctx, is picked up
// on the next poll with no opencode.json edits and no model or context size
// hardcoded here.
//
// Adding an endpoint = one entry in SERVERS. If it needs a bearer key, point
// `secretFile` at a sops secret (materialised at /run/secrets/<name> by
// common/sops.nix) and/or `apiKeyEnv` at an env var; the key is never written
// in this file. A server with neither registers keyless (requests 401) rather
// than failing to load — the same graceful degradation as the brave MCP server
// on hosts without sops.
//
// One entry may set `setDefault: true` (and optionally a `stableID` alias that
// always tracks that server's currently-loaded model); that provider becomes
// the catalog default. Exactly one should — the local strata lane.
//
// Options (object form in opencode.json `plugins`, all optional):
//   servers:      override the built-in SERVERS list (array of the same shape)
//   pollSeconds:  re-probe interval in seconds (default 60)

type ServerEntry = {
  id: string
  nCtx?: number
  input?: string[]
  output?: string[]
  loaded: boolean
}

type ModelsResponse = {
  data?: Array<{
    id?: string
    meta?: { n_ctx?: number }
    // llama-server dialect: no `meta.n_ctx`, but `max_model_len` carries the
    // live `-c` value — used as the context fallback.
    max_model_len?: number
    architecture?: { input_modalities?: string[]; output_modalities?: string[] }
    status?: { value?: string }
  }>
}

type ServerConfig = {
  providerID: string
  endpoint: string
  endpointEnv?: string
  secretFile?: string
  apiKeyEnv?: string
  stableID?: string
  setDefault?: boolean
  // Static capability fallback for servers that omit `architecture` from
  // /v1/models (e.g. llama-server with --mmproj: it has vision but says so
  // nowhere the plugin can read). The server's own answer wins when present.
  input?: string[]
  output?: string[]
}

// The given list. Endpoints are not secret; keys are read from secretFile /
// apiKeyEnv at runtime, never stored here.
const SERVERS: ServerConfig[] = [
  {
    // Local Strata lane — the catalog default, with a stable alias that always
    // tracks the loaded model. No bearer key.
    providerID: "strata",
    endpoint: "https://strata.ai.chrisdell.info/v1",
    endpointEnv: "STRATA_ENDPOINT",
    stableID: "qwen3.8-flash-next-ud-iq4-xs",
    setDefault: true,
  },
  {
    // leighhack LLM endpoint — additional selectable provider, never default.
    // Key comes from the sops secret (common/sops.nix), overridable by env.
    providerID: "leighhack",
    endpoint: "https://llm.leighhack.org/v1",
    endpointEnv: "LEIGHHACK_ENDPOINT",
    secretFile: "/run/secrets/leighhack_api_key",
    apiKeyEnv: "LEIGHHACK_API_KEY",
  },
  {
    // kabylakeitx-nixos RTX 2060 (ik_llama.cpp, Qwen4-35B-A3B UD-IQ2_XS,
    // :8181). Lease-managed — `gpu-mode llm` on that box must be running or
    // the probe stays down and the provider never registers. No bearer key.
    providerID: "rtx2060",
    endpoint: "http://192.168.49.55:8181/v1",
    endpointEnv: "RTX2060_ENDPOINT",
    // llama-server /v1/models reports neither meta.n_ctx (-> max_model_len
    // fallback above) nor architecture (-> static input below: the server
    // runs --mmproj, so it accepts images).
    input: ["text", "image"],
  },
]

const resolveEndpoint = (s: ServerConfig): string =>
  (s.endpointEnv && process.env[s.endpointEnv]) || s.endpoint

const resolveKey = (s: ServerConfig): string => {
  if (s.apiKeyEnv && process.env[s.apiKeyEnv]) return process.env[s.apiKeyEnv]!.trim()
  if (s.secretFile) {
    try {
      const v = readFileSync(s.secretFile, "utf8").trim()
      if (v) return v
    } catch {
      // No secret file on this host (e.g. no sops) — register keyless.
    }
  }
  return ""
}

export default Plugin.define({
  id: "auto-context",
  async setup(ctx) {
    const configured: ServerConfig[] = Array.isArray(ctx.options.servers)
      ? (ctx.options.servers as ServerConfig[])
      : SERVERS
    const pollMs = Math.max(5, Number(ctx.options.pollSeconds ?? 60)) * 1000

    const servers = configured.map((s) => {
      const endpoint = resolveEndpoint(s)
      return {
        ...s,
        endpoint,
        apiKey: resolveKey(s),
        modelsURL: `${endpoint.replace(/\/+$/, "")}/models`,
      }
    })

    // providerID -> detected inventory. Mutated in place; read synchronously by
    // the transforms below.
    const detected = new Map<string, ServerEntry[]>()

    const toInfo = (providerID: string, id: string, entry: ServerEntry, stableID?: string) => {
      const info = Model.Info.default(Provider.ID.make(providerID), Model.ID.make(id)) as any
      // The alias keeps its catalog ID but sends requests as the loaded model.
      info.modelID = entry.id
      if (id !== stableID) info.name = entry.id
      info.capabilities = {
        ...info.capabilities,
        tools: true,
        input: entry.input ?? ["text"],
        output: entry.output ?? ["text"],
      }
      if (entry.nCtx !== undefined) info.limit.context = entry.nCtx
      return info
    }

    const modelsFor = (s: (typeof servers)[number]) => {
      const entries = detected.get(s.providerID) ?? []
      const models: any[] = entries.map((entry) => toInfo(s.providerID, entry.id, entry, s.stableID))
      const primary = entries.find((entry) => entry.loaded) ?? entries[0]
      if (s.stableID && primary && !entries.some((entry) => entry.id === s.stableID)) {
        models.push(toInfo(s.providerID, s.stableID, primary, s.stableID))
      }
      return models
    }

    const probe = async (s: (typeof servers)[number]): Promise<boolean> => {
      let changed = false
      try {
        const response = await fetch(s.modelsURL, {
          ...(s.apiKey ? { headers: { Authorization: `Bearer ${s.apiKey}` } } : {}),
          signal: AbortSignal.timeout(5000),
        })
        if (!response.ok) return false
        const body = (await response.json()) as ModelsResponse
        const entries: ServerEntry[] = (body.data ?? [])
          .filter((entry) => typeof entry?.id === "string" && entry.id.length > 0)
          .map((entry) => ({
            id: entry.id as string,
            ...(typeof entry.meta?.n_ctx === "number" && entry.meta.n_ctx > 0
              ? { nCtx: Math.floor(entry.meta.n_ctx) }
              : typeof entry.max_model_len === "number" && entry.max_model_len > 0
                ? { nCtx: Math.floor(entry.max_model_len) }
                : {}),
            ...(Array.isArray(entry.architecture?.input_modalities)
              ? { input: entry.architecture?.input_modalities }
              : s.input
                ? { input: s.input }
                : {}),
            ...(Array.isArray(entry.architecture?.output_modalities)
              ? { output: entry.architecture?.output_modalities }
              : s.output
                ? { output: s.output }
                : {}),
            loaded: entry.status?.value === "loaded",
          }))
        if (entries.length === 0) return false
        const previous = detected.get(s.providerID)
        const same =
          previous !== undefined &&
          previous.length === entries.length &&
          previous.every(
            (old, i) =>
              old.id === entries[i].id &&
              old.nCtx === entries[i].nCtx &&
              old.loaded === entries[i].loaded,
          )
        if (!same) {
          detected.set(s.providerID, entries)
          changed = true
        }
      } catch {
        // Server unreachable right now; keep the last known inventory and retry next poll.
      }
      return changed
    }

    await ctx.provider.transform((editor) => {
      for (const s of servers) {
        const entries = detected.get(s.providerID)
        if (!entries) continue
        editor.add({
          info: {
            ...Provider.Info.empty(Provider.ID.make(s.providerID)),
            name: s.providerID,
            activation: "enabled",
            package: "@opencode/ai/providers/openai-compatible",
            settings: { baseURL: s.endpoint, provider: s.providerID, apiKey: s.apiKey },
          } as any,
          models: modelsFor(s) as any,
        })
      }
    })

    await ctx.model.transform((editor) => {
      const def = servers.find((s) => s.setDefault)
      if (!def) return
      const models = editor.list(def.providerID)
      if (models.length === 0) return
      const target = models.find((model) => model.id === def.stableID) ?? models[0]
      const current = editor.default.get()
      if (current?.providerID === def.providerID && current.modelID === target.id) return
      editor.default.set(def.providerID, target.id)
    })

    // Force one registry rebuild so the transforms run at least once (they
    // register the detected inventory and set the default).
    await ctx.model.list()

    const apply = async () => {
      let changed = false
      for (const s of servers) {
        if (await probe(s)) changed = true
      }
      if (changed) {
        await ctx.provider.reload()
        await ctx.model.reload()
      }
    }

    // The first probe can fail while the plugin runtime is still activating, so
    // retry quickly (bounded) until every server has reported models.
    const allDetected = () => servers.every((s) => detected.has(s.providerID))
    let retries = 0
    let fast: ReturnType<typeof setInterval> | undefined
    const applyOrRetry = () => {
      void apply().finally(() => {
        if (!allDetected() && ++retries < 10 && fast) return
        if (fast !== undefined) {
          clearInterval(fast)
          fast = undefined
        }
      })
    }
    fast = setInterval(applyOrRetry, 2000)
    applyOrRetry()

    const timer = setInterval(() => void apply(), pollMs)
    return () => {
      clearInterval(timer)
      if (fast !== undefined) clearInterval(fast)
    }
  },
})
