import { readFileSync } from "node:fs"
import { Model, Plugin, Provider } from "@opencode/plugin"

// Auto-detect models and context windows for the leighhack OpenAI-compatible
// server (https://llm.leighhack.org/), keyed off its API key.
//
// This is the leighhack sibling of ./auto-context.ts (which registers the
// local `strata` provider and makes it the catalog default). It follows the
// exact same contract — the provider itself plus one OpenCode model per entry
// the server's `/v1/models` endpoint reports, using the server-advertised ID,
// `meta.n_ctx` as the context limit, and `architecture.{input,output}_modalities`
// as capabilities — so adding or removing models on the server, or changing
// n_ctx, is picked up on the next poll with no opencode.json edits and no
// model or context size ever hardcoded here.
//
// Unlike auto-context, this provider is never made the catalog default and
// carries no stable alias: `strata` stays the default on every host, and
// leighhack is simply an additional selectable provider.
//
// Options (via the object form in opencode.json `plugins`; all optional):
//   endpoint:    server root, default "https://llm.leighhack.org/v1"
//                (or the LEIGHHACK_ENDPOINT environment variable)
//   providerID:  catalog provider ID, default "leighhack"
//   apiKey:      bearer token override. Otherwise the key is read from the
//                sops secret /run/secrets/leighhack_api_key (declared in
//                common/sops.nix, 0440 root:wheel), then the LEIGHHACK_API_KEY
//                environment variable. There is no plaintext default: on hosts
//                without sops the provider registers keyless (requests 401),
//                the same graceful degradation as the brave MCP server.
//   pollSeconds: re-probe interval in seconds (default 60)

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
    architecture?: { input_modalities?: string[]; output_modalities?: string[] }
    status?: { value?: string }
  }>
}

export default Plugin.define({
  id: "leighhack",
  async setup(ctx) {
    const providerID =
      typeof ctx.options.providerID === "string" ? ctx.options.providerID : "leighhack"
    const endpoint =
      (typeof ctx.options.endpoint === "string" ? ctx.options.endpoint : undefined) ??
      process.env.LEIGHHACK_ENDPOINT ??
      "https://llm.leighhack.org/v1"
    // The bearer key is never hardcoded: prefer an explicit option, then the
    // LEIGHHACK_API_KEY env var, then the sops secret file (0440 root:wheel,
    // readable by cjdell who is in wheel). Absent file (hosts without sops)
    // yields "" — the provider still registers, requests just 401.
    const readSecretFile = (): string | undefined => {
      try {
        const v = readFileSync("/run/secrets/leighhack_api_key", "utf8").trim()
        return v.length > 0 ? v : undefined
      } catch {
        return undefined
      }
    }
    const apiKey =
      (typeof ctx.options.apiKey === "string" ? ctx.options.apiKey : undefined) ??
      process.env.LEIGHHACK_API_KEY ??
      readSecretFile() ??
      ""
    const pollMs = Math.max(5, Number(ctx.options.pollSeconds ?? 60)) * 1000
    const modelsURL = `${endpoint.replace(/\/+$/, "")}/models`

    // providerID -> detected inventory. Mutated in place; read synchronously
    // by the transform below.
    const detected = new Map<string, ServerEntry[]>()

    const toInfo = (id: string, entry: ServerEntry) => {
      const info = Model.Info.default(Provider.ID.make(providerID), Model.ID.make(id)) as any
      info.name = entry.id
      info.capabilities = {
        ...info.capabilities,
        tools: true,
        input: entry.input ?? ["text"],
        output: entry.output ?? ["text"],
      }
      if (entry.nCtx !== undefined) info.limit.context = entry.nCtx
      return info
    }

    const modelsFor = (entries: readonly ServerEntry[]) =>
      entries.map((entry) => toInfo(entry.id, entry))

    const probe = async (): Promise<boolean> => {
      let changed = false
      try {
        const response = await fetch(modelsURL, {
          headers: { Authorization: `Bearer ${apiKey}` },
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
              : {}),
            ...(Array.isArray(entry.architecture?.input_modalities)
              ? { input: entry.architecture?.input_modalities }
              : {}),
            ...(Array.isArray(entry.architecture?.output_modalities)
              ? { output: entry.architecture?.output_modalities }
              : {}),
            loaded: entry.status?.value === "loaded",
          }))
        if (entries.length === 0) return false
        const previous = detected.get(providerID)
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
          detected.set(providerID, entries)
          changed = true
        }
      } catch {
        // Server unreachable right now; keep the last known inventory and retry next poll.
      }
      return changed
    }

    await ctx.provider.transform((editor) => {
      const entries = detected.get(providerID)
      if (!entries) return
      editor.add({
        info: {
          ...Provider.Info.empty(Provider.ID.make(providerID)),
          name: providerID,
          activation: "enabled",
          package: "@opencode/ai/providers/openai-compatible",
          settings: { baseURL: endpoint, provider: providerID, apiKey },
        } as any,
        models: modelsFor(entries) as any,
      })
    })

    // Force one registry rebuild so the transform runs at least once (it
    // registers the detected inventory).
    await ctx.model.list()

    const apply = async () => {
      if (await probe()) {
        await ctx.provider.reload()
        await ctx.model.reload()
      }
    }

    // The first probe can fail while the plugin runtime is still activating,
    // so retry quickly (bounded) until the server reports models.
    let retries = 0
    let fast: ReturnType<typeof setInterval> | undefined
    const applyOrRetry = () => {
      void apply().finally(() => {
        if (detected.size === 0 && ++retries < 10 && fast) return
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
