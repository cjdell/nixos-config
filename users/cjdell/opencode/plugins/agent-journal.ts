import { appendFileSync, mkdirSync } from "node:fs"
import { resolve } from "node:path"
import { Plugin } from "@opencode/plugin"

const MAX_FIELD_CHARS = 1200

const brief = (value: unknown): string => {
  if (value === undefined || value === null) return ""
  if (typeof value === "string") return value.slice(0, MAX_FIELD_CHARS)
  try {
    const json = JSON.stringify(value, (_key, item) =>
      typeof item === "string" ? item.slice(0, MAX_FIELD_CHARS) : item,
    )
    return (json ?? String(value)).slice(0, MAX_FIELD_CHARS)
  } catch {
    return String(value).slice(0, MAX_FIELD_CHARS)
  }
}

export default Plugin.define({
  id: "agent-journal",
  async setup(ctx: any) {
    // A fleet-wide plugin can serve sessions from different checkouts. Resolve
    // each session's checkout once, then append only bounded JSONL records.
    const directories = new Map<string, string>()
    const write = async (entry: Record<string, unknown>) => {
      try {
        const sessionID = String(entry.sessionID)
        let directory = directories.get(sessionID)
        if (!directory) {
          const session = await ctx.session.get({ sessionID })
          directory = session.location?.directory ?? session.data?.location?.directory
          if (!directory) return
          directories.set(sessionID, directory)
        }
        const logDir = resolve(directory, ".agent-logs")
        mkdirSync(logDir, { recursive: true })
        appendFileSync(
          resolve(logDir, "actions.jsonl"),
          `${JSON.stringify({ time: new Date().toISOString(), ...entry })}\n`,
        )
      } catch {
        // Journaling must never interrupt the agent or prevent plugin loading.
      }
    }

    const toolHook = await ctx.tool.hook("execute.after", async (event: any) => {
      if (!event.sessionID) return
      await write({
        kind: "tool",
        sessionID: event.sessionID,
        tool: event.tool,
        status: event.status,
        input: brief(event.input),
        result: event.status === "completed" ? brief(event.result) : undefined,
        error: event.status === "error" ? brief(event.error?.message ?? event.error) : undefined,
      })
    })

    const compactionHook = await ctx.session.hook("compaction", async (event: any) => {
      if (!event.sessionID) return
      await write({
        kind: "compaction-request",
        sessionID: event.sessionID,
        messages: Array.isArray(event.messages) ? event.messages.length : 0,
      })
    })

    const controller = new AbortController()
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({
          signal: controller.signal,
          types: [
            "session.compaction.started",
            "session.compaction.ended",
            "session.compaction.failed",
          ],
        })) {
          const sessionID = event.data?.sessionID
          if (!sessionID) continue
          await write({ kind: "compaction-event", sessionID, event: event.type })
        }
      } catch {
        // The event stream ending during shutdown is expected.
      }
    })()

    return () => {
      controller.abort()
      void toolHook?.dispose?.()
      void compactionHook?.dispose?.()
    }
  },
})
