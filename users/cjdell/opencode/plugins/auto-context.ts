import { readFileSync } from "node:fs"
import { spawn } from "node:child_process"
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
// A lease-managed endpoint (one whose service only runs on demand) needs two
// extra fields:
//   staticModels  — the models it will serve, spelled out here so the provider
//                   still registers while the server is down. Without it a dead
//                   probe means the model never appears in the picker at all.
//   wake          — a local shell command that brings the lane up (for the
//                   RTX 2060 that is `ssh ... 'sudo gpu-mode llm'`, which stops
//                   folding@home and loads the model). It is awaited on the
//                   FIRST model request to that provider and deduplicated, so
//                   the card is claimed exactly once per cold start; the 3-8
//                   min cold load lands inside that first request.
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
  // Only set by staticModels; the picker shows it as the model's description.
  description?: string
}

type ModelsResponse = {
  data?: Array<{
    id?: string
    meta?: { n_ctx?: number }
    // llama-server dialect: no `meta.n_ctx`, but `max_model_len` carries the
    // live `-c` value — used as the context fallback.
    max_model_len?: number
    architecture?: { input_modalities?: string[]; output_modalities?: string[] }
    // Radiance reports image support here instead of architecture.
    capabilities?: { image?: boolean }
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
  // Inventory to register when the server is not answering (see the header):
  // without it a down lease-managed lane is simply not selectable.
  staticModels?: Array<{ id: string; context?: number; input?: string[]; output?: string[]; description?: string }>
  // Command (run locally, via bash) that wakes a lease-managed lane. Awaited
  // before the first model request to this provider; `gpu-mode llm` itself
  // waits for /health, so the command blocks until the model is loaded.
  wake?: { command: string; timeoutSeconds?: number }
  // Defaults to <endpoint without /v1>/health.
  healthURL?: string
  // Additional provider settings passed through to OpenCode. In particular,
  // headerTimeout/chunkTimeout are milliseconds, or false to disable them.
  settings?: Record<string, unknown>
}

// The given list. Endpoints are not secret; keys are read from secretFile /
// apiKeyEnv at runtime, never stored here.
const SERVERS: ServerConfig[] = [
  {
    // Local default lane — Radiance Breadchonk Nano. ai.defaultSwapEngine makes
    // it the target of both `gpu-mode llm` and a cold `r9700-current` request;
    // the looped Flash-Next lane remains the Strata primary/fallback. No bearer
    // key. The shim also advertises `r9700-current`, which never triggers a
    // swap when another model is already resident.
    providerID: "strata",
    endpoint: "https://strata.ai.chrisdell.info/v1",
    endpointEnv: "STRATA_ENDPOINT",
    stableID: "breadchonk-nano",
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
    // :8181). Lease-managed: nothing loads at boot, so the probe is down until
    // something claims the card. `wake` claims it on the first request —
    // `gpu-mode llm` stops folding@home, starts llama-qwen4 and blocks until
    // /health answers (3-8 min cold: 24.5 GB through DDR4). Text-only since
    // 2026-12-20 (-c 131072; dropping --mmproj freed the vision encoder for
    // the load-bearing 768 MiB expert cache at 131K). Prefill is PCIe-bound
    // at ~94 t/s, so a cold full-131K prompt is ~23 min — the lane is for
    // deep reuse, not bulk ingest.
    // The lane then STAYS up: only `gpu-mode fah` / `gpu-mode off` gives the
    // card back. No bearer key.
    providerID: "rtx2060",
    endpoint: "http://192.168.49.55:8181/v1",
    endpointEnv: "RTX2060_ENDPOINT",
    // llama-server /v1/models reports neither meta.n_ctx (-> max_model_len
    // fallback above) nor architecture (-> static input below).
    input: ["text"],
    // Must match hosts/kabylakeitx-nixos/llm.nix: --alias qwen4-35b-a3b, -c 131072.
    staticModels: [
      {
        id: "qwen4-35b-a3b",
        context: 131072,
        description: "RTX 2060 lane (kabylakeitx-nixos) — first request wakes it, ~3-8 min cold load; 131K text",
      },
    ],
    wake: {
      // SSH key for cjdell@.55 is the default id_ed25519 on this fleet; wheel
      // sudo is passwordless on kabylakeitx-nixos (common/system.nix).
      command: "ssh -o BatchMode=yes -o ConnectTimeout=8 cjdell@192.168.49.55 'sudo gpu-mode llm'",
      timeoutSeconds: 1500,
    },
  },
  {
    // The same RTX 2060's alternate Dory2 lane (patched llama.cpp, DMix
    // Q4_K_M, :8080). It shares the card lease with rtx2060: waking either
    // provider stops the other model. The launcher advertises --alias dory-q4
    // and -c 131072. No bearer key.
    providerID: "rtx2060-dory",
    endpoint: "http://192.168.49.55:8080/v1",
    endpointEnv: "RTX2060_DORY_ENDPOINT",
    input: ["text"],
    output: ["text"],
    // This lane has one server slot. A 131K prompt can occupy it for many
    // minutes, and queued requests then wait for response headers too. OpenCode's
    // default five-minute header timeout would cancel those requests and retry
    // them into the same queue, so let this local lane wait without that limit.
    settings: { headerTimeout: false },
    staticModels: [
      {
        id: "dory-q4",
        context: 131072,
        description: "RTX 2060 Dory2 lane (kabylakeitx-nixos) — first request wakes it; 131K text",
      },
    ],
    wake: {
      command: "ssh -o BatchMode=yes -o ConnectTimeout=8 cjdell@192.168.49.55 'sudo gpu-mode dory'",
      timeoutSeconds: 900,
    },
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

// Radiance's Pixtral tower rejects images beyond one encoder pass. Direct API
// probes put the square boundary between 896 and 900 pixels for this lane.
const IMAGE_LIMIT = 896
const IMAGE_MIMES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"])

const decodeBase64 = (value: string): Buffer | undefined => {
  const compact = value.replace(/\s/g, "")
  if (!compact || !/^[A-Za-z0-9+/\-_]*={0,2}$/.test(compact)) return undefined
  const normalized = compact.replace(/-/g, "+").replace(/_/g, "/")
  if (normalized.length % 4 === 1) return undefined
  const padded = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, "=")
  const bytes = Buffer.from(padded, "base64")
  if (bytes.length === 0) return undefined
  // Buffer decoding is permissive; require a canonical round trip so malformed
  // payloads are omitted instead of being sent to the provider. Accept unpadded
  // base64 too, since providers and data URLs commonly omit the padding.
  if (bytes.toString("base64").replace(/=+$/, "") !== normalized.replace(/=+$/, "")) return undefined
  return bytes
}

const imageDimensions = (mime: string, bytes: Buffer): { width: number; height: number } | undefined => {
  if (mime === "image/png" && bytes.length >= 24 && bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) {
    return { width: bytes.readUInt32BE(16), height: bytes.readUInt32BE(20) }
  }
  if (mime === "image/gif" && bytes.length >= 10 && /^GIF8[79]a$/.test(bytes.toString("ascii", 0, 6))) {
    return { width: bytes.readUInt16LE(6), height: bytes.readUInt16LE(8) }
  }
  if (mime === "image/jpeg" && bytes.length >= 4 && bytes[0] === 0xff && bytes[1] === 0xd8) {
    const sof = new Set([0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf])
    for (let offset = 2; offset + 3 < bytes.length; ) {
      if (bytes[offset] !== 0xff) return undefined
      while (bytes[offset] === 0xff) offset++
      const marker = bytes[offset++]
      if (marker === 0xd8 || marker === 0xd9 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue
      if (offset + 2 > bytes.length) return undefined
      const length = bytes.readUInt16BE(offset)
      if (length < 2 || offset + length > bytes.length) return undefined
      if (sof.has(marker)) {
        if (length < 7) return undefined
        return { width: bytes.readUInt16BE(offset + 5), height: bytes.readUInt16BE(offset + 3) }
      }
      if (marker === 0xda) return undefined
      offset += length
    }
    return undefined
  }
  if (mime === "image/webp" && bytes.length >= 20 && bytes.toString("ascii", 0, 4) === "RIFF" && bytes.toString("ascii", 8, 12) === "WEBP") {
    const chunk = bytes.toString("ascii", 12, 16)
    if (chunk === "VP8X" && bytes.length >= 30) {
      return { width: 1 + bytes.readUIntLE(24, 3), height: 1 + bytes.readUIntLE(27, 3) }
    }
    if (chunk === "VP8 " && bytes.length >= 30) {
      return { width: bytes.readUInt16LE(26) & 0x3fff, height: bytes.readUInt16LE(28) & 0x3fff }
    }
    if (chunk === "VP8L" && bytes.length >= 25 && bytes[20] === 0x2f) {
      const bits = (bytes[21] | (bytes[22] << 8) | (bytes[23] << 16) | (bytes[24] << 24)) >>> 0
      return { width: (bits & 0x3fff) + 1, height: ((bits >>> 14) & 0x3fff) + 1 }
    }
  }
  return undefined
}

const imageMime = (value: unknown): string => String(value ?? "").split(";", 1)[0].trim().toLowerCase()

/** Return why an inline image cannot be used, or undefined when it should pass through. */
const imageSourceProblem = (mimeValue: unknown, source: any): string | undefined => {
  const url = source?.type === "url" ? String(source.url ?? "") : ""
  const comma = url.indexOf(",")
  const header = comma < 0 ? "" : url.slice(5, comma)
  const urlMime = /^data:/i.test(url) && comma >= 0 ? header.split(";", 1)[0] : ""
  const declared = imageMime(mimeValue ?? source?.mediaType)
  // An asset without a declared type gets application/octet-stream; a data URL
  // can still tell us that this is an image.
  const mime = declared === "application/octet-stream" && urlMime ? imageMime(urlMime) : declared || imageMime(urlMime)
  if (!mime.startsWith("image/")) return undefined
  if (!IMAGE_MIMES.has(mime)) return "unsupported image type"
  // These lanes require inline media. A provider-side reference cannot be
  // replayed by OpenCode's OpenAI-compatible adapter, so omit it rather than
  // aborting every later turn; URL sources may still carry inline data URLs.
  if (source?.type === "ref") return "provider image reference cannot be replayed"
  if (source?.type === "url") {
    if (!url) return "invalid or empty image payload"
    if (!/^data:/i.test(url)) return "remote image URL cannot be replayed"
    if (comma < 0 || !/(?:^|;)base64(?:;|$)/i.test(header)) return "invalid or empty image payload"
    return imageSourceProblem(mime, { type: "base64", data: url.slice(comma + 1), mediaType: mime })
  }
  if (!source || (source.type !== "base64" && source.type !== "bytes")) return "invalid or empty image payload"

  let bytes: Buffer | undefined
  if (source.type === "base64") {
    if (typeof source.data !== "string") return "invalid or empty image payload"
    bytes = decodeBase64(source.data)
  } else if (source.data instanceof Uint8Array) {
    bytes = Buffer.from(source.data)
  }
  if (!bytes || bytes.length === 0) return "invalid or empty image payload"

  const dimensions = imageDimensions(mime, bytes)
  if (!dimensions || dimensions.width <= 0 || dimensions.height <= 0) return "invalid image encoding"
  if (dimensions.width > IMAGE_LIMIT || dimensions.height > IMAGE_LIMIT) return `image exceeds ${IMAGE_LIMIT}-pixel limit`
  return undefined
}

const imageProblem = (part: any): string | undefined =>
  part?.type === "media" ? imageSourceProblem(part.media?.mediaType, part.media?.source) : undefined

// The read tool returns images as file items in a tool result's content array, rather than as
// top-level media parts. Validate their data URLs (and bare base64) with the same checks.
const fileImageProblem = (item: any): string | undefined => {
  if (item?.type !== "file") return undefined
  const mime = imageMime(item.mime)
  if (!mime.startsWith("image/")) return undefined
  if (!IMAGE_MIMES.has(mime)) return "unsupported image type"
  if (typeof item.uri !== "string" || item.uri.length === 0) return "invalid or empty image payload"
  // These lanes accept inline data URLs only; remote and file URLs cannot be
  // replayed by the provider and would otherwise reject the whole request.
  if (/^[a-z][a-z0-9+.-]*:\/\//i.test(item.uri) && !/^data:/i.test(item.uri)) return "remote image URL cannot be replayed"

  let data: string
  if (/^data:/i.test(item.uri)) {
    const comma = item.uri.indexOf(",")
    const header = comma < 0 ? "" : item.uri.slice(5, comma)
    if (comma < 0 || !/(?:^|;)base64(?:;|$)/i.test(header)) return "invalid or empty image payload"
    data = item.uri.slice(comma + 1)
  } else {
    data = item.uri
  }
  return imageSourceProblem(mime, { type: "base64", data, mediaType: mime })
}

const omitBadImages = (messages: any[], sessionID: string): number => {
  let omitted = 0
  const note = (problem: string) => {
    omitted++
    return { type: "text", text: `[Image attachment omitted: ${problem}.]` }
  }
  for (const message of messages) {
    if (!Array.isArray(message?.content)) continue
    message.content = message.content.map((part: any) => {
      const problem = imageProblem(part)
      if (problem !== undefined) return note(problem)
      if (part?.type === "tool-result" && part.result?.type === "content" && Array.isArray(part.result.value)) {
        part.result = {
          ...part.result,
          value: part.result.value.map((item: any) => {
            const problem = fileImageProblem(item)
            return problem === undefined ? item : note(problem)
          }),
        }
      }
      return part
    })
  }
  if (omitted > 0) console.warn(`auto-context: omitted ${omitted} unusable image(s) for session ${sessionID}`)
  return omitted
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
        healthURL: s.healthURL ?? `${endpoint.replace(/\/+$/, "").replace(/\/v1$/, "")}/health`,
      }
    })

    // providerID -> detected inventory. Mutated in place; read synchronously by
    // the transforms below.
    const detected = new Map<string, ServerEntry[]>()

    // A lease-managed lane is not up at boot, so its models are declared here
    // rather than discovered. The live probe below replaces them the moment the
    // server answers, and a later probe failure keeps the last known inventory.
    for (const s of servers) {
      if (s.staticModels?.length) {
        detected.set(
          s.providerID,
          s.staticModels.map((m) => ({
            id: m.id,
            ...(m.context ? { nCtx: m.context } : {}),
            input: m.input ?? s.input,
            output: m.output ?? s.output,
            loaded: false,
            ...(m.description ? { description: m.description } : {}),
          })),
        )
      }
    }

    // Wake a lease-managed lane: awaited before that provider's model request
    // and deduplicated per provider, so a cold start runs exactly one wake even
    // if several sessions ask at once. `gpu-mode llm` blocks until /health
    // answers, so the first request simply takes the load time.
    const isHealthy = async (s: (typeof servers)[number]): Promise<boolean> => {
      try {
        return (await fetch(s.healthURL, { signal: AbortSignal.timeout(4000) })).ok
      } catch {
        return false
      }
    }

    // Plain node child_process: the plugin runtime is not guaranteed to expose
    // Bun's spawn, and gpu-mode itself blocks until /health answers, so the
    // timeout is only a guard against a hung ssh.
    const runShell = (command: string, timeoutMs: number): Promise<{ rc: number; out: string }> =>
      new Promise((resolve) => {
        const proc = spawn("bash", ["-c", command], { stdio: ["ignore", "pipe", "pipe"] })
        let out = ""
        proc.stdout?.on("data", (d: Buffer) => (out += d.toString()))
        proc.stderr?.on("data", (d: Buffer) => (out += d.toString()))
        const timer = setTimeout(() => {
          proc.kill("SIGTERM")
          out += "\n[wake command timed out]"
        }, timeoutMs)
        proc.on("close", (rc) => {
          clearTimeout(timer)
          resolve({ rc: rc ?? -1, out })
        })
      })

    const wakes = new Map<string, Promise<boolean>>()
    // A failed wake is not retried every request — ssh + a 24 GB load would
    // otherwise pile up behind OpenCode's own retry loop.
    let lastWakeFailure = 0
    const wake = async (s: (typeof servers)[number]): Promise<boolean> => {
      if (!s.wake) return true
      if (await isHealthy(s)) return true
      const running = wakes.get(s.providerID)
      if (running) return running
      if (Date.now() - lastWakeFailure < 60_000) return false
      const run = (async () => {
        try {
          const { rc, out } = await runShell(s.wake!.command, (s.wake!.timeoutSeconds ?? 1500) * 1000)
          if (rc !== 0) console.error(`auto-context: wake of ${s.providerID} failed (rc ${rc}): ${out.trim()}`)
          else console.log(`auto-context: woke ${s.providerID}: ${out.trim()}`)
          const ok = rc === 0 && (await isHealthy(s))
          if (!ok) lastWakeFailure = Date.now()
          return ok
        } catch (e) {
          console.error(`auto-context: wake of ${s.providerID} errored:`, e instanceof Error ? e.message : e)
          lastWakeFailure = Date.now()
          return false
        } finally {
          wakes.delete(s.providerID)
        }
      })()
      wakes.set(s.providerID, run)
      return run
    }

    const toInfo = (providerID: string, id: string, entry: ServerEntry, stableID?: string) => {
      const info = Model.Info.default(Provider.ID.make(providerID), Model.ID.make(id)) as any
      // The alias keeps its catalog ID but sends requests as the loaded model.
      info.modelID = entry.id
      if (id !== stableID) info.name = entry.id
      if (entry.description) info.description = entry.description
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
              : entry.capabilities?.image === true
                ? { input: ["text", "image"] }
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
              old.loaded === entries[i].loaded &&
              JSON.stringify(old.input) === JSON.stringify(entries[i].input) &&
              JSON.stringify(old.output) === JSON.stringify(entries[i].output),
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
            settings: {
              baseURL: s.endpoint,
              provider: s.providerID,
              apiKey: s.apiKey,
              ...s.settings,
            },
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

    // Fail soft on bad or oversized historical images. OpenCode's media limits
    // handle new attachments; this also covers images saved before the limit
    // existed. Replace only the bad media part, leaving text and valid images
    // untouched, and apply the same filtering to compaction requests.
    for (const kind of ["context", "compaction"] as const) {
      await ctx.session.hook(
        kind,
        (event) => {
          if (event.model.providerID !== "strata") return
          if (event.model.id !== "breadchonk-nano" && event.model.id !== "r9700-current") return
          omitBadImages(event.messages, event.sessionID)
        },
        { providerID: "strata" },
      )
    }

    // Lease-managed providers: claim the card on the first request that names
    // them. Title generations do not wake a lane — they should not cost a
    // 3-8 min cold load.
    for (const s of servers) {
      if (!s.wake) continue
      await ctx.session.hook(
        "model.request",
        async (event) => {
          if (event.kind === "title") return
          await wake(s)
        },
        { providerID: s.providerID },
      )
    }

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
