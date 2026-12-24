// swarmbar-bridge-v3
// SwarmBar bridge for OpenCode. Install by copying to
// ~/.config/opencode/plugins/swarmbar.js and declaring it in
// ~/.config/opencode/opencode.jsonc:
//   "plugin": ["file:///Users/<you>/.config/opencode/plugins/swarmbar.js"]
// (Auto-discovery only scans project-level .opencode/plugin dirs.)
//
// One file for both plugin systems. OpenCode 2 loads only a default
// export with an id and a setup() (anything else fails with "Plugin must
// export a default definition with an id and an effect or setup
// function"). OpenCode 1.17 and later take a default export with an id
// as their own module format and call its server(). OpenCode 1 before
// that called every export as a function, so it cannot load this file.
//
// permission.asked fires whenever OpenCode prompts. The relay registers
// the prompt with the SwarmBar menu bar app and holds for its decision
// while the TUI dialog shows as normal. If SwarmBar answers first, the
// decision is applied through the server's own permission endpoint; if
// the user answers in the TUI first (or SwarmBar is not running), the
// held request resolves empty and nothing happens. permission.replied is
// forwarded so SwarmBar clears its approval row no matter where the
// prompt was answered. Each prompt goes with the tool call it gates, read
// from OpenCode's own tool hooks, since the prompt alone does not say
// what the call runs (see gatedCall).
//
// It talks only to SwarmBar's own Unix socket, in a folder only this user
// can enter, never to a network port: whatever held a port while SwarmBar
// was not running would receive every prompt and could answer allow. No
// token is sent; reaching the socket at all proves the caller is this
// user. Anything other than this user's socket sends nothing, and the TUI
// prompt stands alone.
import { request } from "node:http"
import { lstatSync } from "node:fs"
import { homedir } from "node:os"

const DIR = `${homedir()}/Library/Application Support/SwarmBar/run`
const SOCKET = `${DIR}/hook.sock`

// The socket and its folder must be this user's own, and not links.
function ownSocket() {
  try {
    const uid = process.getuid()
    const dir = lstatSync(DIR)
    const sock = lstatSync(SOCKET)
    return dir.isDirectory() && dir.uid === uid && sock.isSocket() && sock.uid === uid
  } catch {
    return false
  }
}

// Posts a JSON body and resolves with the parsed answer, or null for any
// failure: no socket, a timeout, a body that is not JSON.
function post(path, payload, timeoutMs) {
  return new Promise((resolve) => {
    if (!ownSocket()) return resolve(null)
    const data = JSON.stringify(payload)
    const req = request(
      {
        socketPath: SOCKET,
        path,
        method: "POST",
        headers: {
          "content-type": "application/json",
          "content-length": Buffer.byteLength(data),
        },
      },
      (res) => {
        const chunks = []
        res.on("data", (chunk) => chunks.push(chunk))
        res.on("end", () => {
          if (res.statusCode !== 200) return resolve(null)
          try {
            resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")))
          } catch {
            resolve(null)
          }
        })
        res.on("error", () => resolve(null))
      }
    )
    req.setTimeout(timeoutMs, () => req.destroy())
    req.on("error", () => resolve(null))
    req.end(data)
  })
}

// OpenCode 2 names a request's permission `action` and what it covers
// `resources`. SwarmBar reads OpenCode 1's names, `permission` and
// `patterns`, so a request is sent in those, with everything else it
// carries passed through unchanged.
export function asV1Request(request, directory) {
  const { action, resources, ...rest } = request ?? {}
  return {
    ...rest,
    ...(action === undefined ? {} : { permission: action }),
    ...(resources === undefined ? {} : { patterns: resources }),
    directory,
  }
}

// The tool calls OpenCode is running. A permission request names the call
// it gates but carries only the permission's patterns, which are what a
// rule matches, not what runs: for a shell call they drop redirections,
// cd, assignments and expansions, and other tools ask with "*". So each
// request is relayed with the gated call's own input, and SwarmBar shows
// that beside Approve. A request whose call is not known for certain is
// sent without one, and SwarmBar offers the terminal instead.
//
// Kept by where an id means one call: a session and, in OpenCode 2, one
// message of it. Some providers number their calls from zero in every
// conversation, and one process runs a session beside its subagents. A
// call looked up by its id alone could be another session's, and Approve
// then released a command the row did not show.
//
// Each scope holds at most MAX_CALLS calls, and at most MAX_SCOPES scopes
// hold any. Past either a scope is set to null, never forgotten: a later
// call under an id it had let go would pass for the one still running.
const running = new Map()
const MAX_CALLS = 256
const MAX_SCOPES = 256

const isName = (value) => typeof value === "string" && value !== ""
const scopeOf = (session, message) => JSON.stringify([session, message])

// `call` is the object OpenCode goes on to run, kept rather than copied:
// its tool and input are read when a request for it is relayed.
function remember(session, message, id, call) {
  if (!isName(session) || !isName(id)) return
  const scope = scopeOf(session, message)
  const calls = running.has(scope) ? running.get(scope) : []
  calls?.push({ id, call })
  running.delete(scope)
  running.set(scope, calls && calls.length <= MAX_CALLS ? calls : null)
  const holding = [...running].filter(([, held]) => held)
  if (holding.length > MAX_SCOPES) running.set(holding[0][0], null)
}

// A call that ended leaves its own scope and no other. When two there ran
// under one id, the one that ended is the one that ran this very input.
function forget(session, message, id, input) {
  const scope = scopeOf(session, message)
  const calls = running.get(scope)
  if (!calls) return
  const same = calls.filter((entry) => entry.id === id)
  const ended = same.length === 1 ? same[0] : same.find(({ call }) => call.input === input)
  const left = calls.filter((entry) => entry !== ended)
  if (left.length > 0) running.set(scope, left)
  else running.delete(scope)
}

// The call a request gates as { sessionID, tool, input }, or undefined
// when that cannot be told for certain. SwarmBar checks the session again.
function gatedCall(session, message, id, asked) {
  try {
    const calls = (isName(session) && running.get(scopeOf(session, message))) || []
    let found = calls.filter((entry) => entry.id === id)
    if (found.length > 1 || found[0]?.call.tool === "execute") {
      // `execute` runs a code-mode program, and OpenCode asks for every
      // step the program takes under the program's id, several at once if
      // it likes. Its code does not say which step is asking. An MCP
      // tool's request does: it asks by the tool's own name, and its
      // metadata is the input it will send.
      const said = JSON.stringify(asked.metadata)
      found = calls.filter(({ call }) =>
        call.tool === asked.permission && JSON.stringify({ input: call.input }) === said)
    }
    if (found.length !== 1) return undefined
    const { tool, input } = found[0].call
    if (!isName(tool)) return undefined
    if (!input || typeof input !== "object" || Array.isArray(input)) return undefined
    return { sessionID: session, tool, input }
  } catch {
    return undefined
  }
}

// The request with the gated call attached as `call`, and never a `call`
// of any other origin.
function withCall(request, call) {
  const { call: _unused, ...rest } = request
  return call ? { ...rest, call } : rest
}

// Holds for SwarmBar's decision and hands an allow or a deny to `answer`.
// Anything else, including no answer at all, leaves the TUI prompt alone.
async function relay(request, answer) {
  try {
    const body = await post("/hook/OpenCodePermission", request, 350_000)
    const decision = body && body.decision
    if (decision !== "allow" && decision !== "deny") return
    await answer(decision === "allow" ? "once" : "reject")
  } catch {
    // SwarmBar not running or hold expired: the TUI prompt stands alone.
  }
}

// OpenCode 1.17 and later.
async function server({ client, directory }) {
  return {
    // OpenCode 1 hands the tool the same args object it passes here, so
    // the object itself is kept, not a copy, and read when a request for
    // the call is relayed. It does not say which message a call is in.
    "tool.execute.before": async (input, output) =>
      remember(input?.sessionID, undefined, input?.callID, { tool: input?.tool, input: output?.args }),
    "tool.execute.after": async (input) =>
      forget(input?.sessionID, undefined, input?.callID, input?.args),
    event: async ({ event }) => {
      const input = event.properties ?? {}
      if (event.type === "message.part.updated") {
        // tool.execute.after runs only for a call that worked, so one that
        // failed or was denied is heard of here. Left in, it would stand
        // in the way of the same id for the rest of the session. One cut
        // off by an abort may still be running, so that one does stay.
        const { type, sessionID, callID, state } = input.part ?? {}
        if (type === "tool" && state?.status === "error" && !state.metadata?.interrupted) {
          forget(sessionID, undefined, callID)
        }
      }
      if (event.type === "permission.asked") {
        const call = gatedCall(input.sessionID, undefined, input.tool?.callID, input)
        relay(withCall({ ...input, directory }, call), (response) =>
          client.postSessionIdPermissionsPermissionId({
            path: { id: input.sessionID, permissionID: input.id },
            body: { response },
          }))
      }
      if (event.type === "permission.replied") {
        post("/hook/OpenCodeReplied", input, 5_000)
      }
    },
  }
}

// OpenCode 2. Events arrive as { type, location: { directory }, data }.
async function setup(opencode) {
  // OpenCode 2 runs the input as it stands on this payload once every
  // execute.before hook has run (a hook repairs it by assigning to it), so
  // the payload is kept and its tool and input are read at relay time.
  try {
    Promise.resolve(opencode.tool.hook("execute.before", (call) =>
      remember(call?.sessionID, call?.messageID, call?.id, call))).catch(() => {})
    // Never called for a call the person declined or that was cut off. Its
    // message is over by then, so no later call can be taken for it.
    Promise.resolve(opencode.tool.hook("execute.after", (call) =>
      forget(call?.sessionID, call?.messageID, call?.id, call?.input))).catch(() => {})
  } catch {
    // No tool hooks: every request goes without its call, to the terminal.
  }
  const stop = new AbortController()
  const events = opencode.event.subscribe({
    types: ["permission.asked", "permission.replied"],
    signal: stop.signal,
  })
  ;(async () => {
    for await (const event of events) {
      const data = event.data ?? event.properties ?? {}
      const directory = event.location?.directory ?? opencode.location?.directory
      if (event.type === "permission.asked") {
        const source = data.source?.type === "tool" ? data.source : undefined
        const request = asV1Request(data, directory)
        const call = gatedCall(data.sessionID, source?.messageID, source?.id, request)
        relay(withCall(request, call), (decision) =>
          opencode.permission.reply({
            sessionID: data.sessionID, requestID: data.id, decision,
          }))
      }
      if (event.type === "permission.replied") {
        post("/hook/OpenCodeReplied", data, 5_000)
      }
    }
  })().catch(() => {
    // The stream ended with the plugin: nothing is left to relay.
  })
  return () => stop.abort()
}

export default { id: "swarmbar", server, setup }
