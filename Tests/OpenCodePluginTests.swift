import Foundation
import Synchronization
import Testing
@testable import SwarmBar

/// Runs the OpenCode plugins as they ship, in node, against a stand-in for
/// OpenCode that calls their hooks with the payloads OpenCode 1.18 and 2.2
/// really send. OpenCode itself runs them in Bun, which loads the same
/// modules the same way.
enum OpenCodePluginRig {
    static let node: String? = {
        let onPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/node" }
        return (["/opt/homebrew/bin/node", "/usr/local/bin/node"] + onPath)
            .first(where: FileManager.default.isExecutableFile)
    }()

    /// Plays a job's steps in order: a call starting, ending or failing,
    /// and a permission request naming one. OpenCode 2 hands its events over
    /// on a stream, so each request there waits until the plugin has come
    /// back for the next event. Ends once every request is answered, and
    /// prints what the plugin told OpenCode.
    static let driver = """
    import { readFileSync } from "node:fs"
    setTimeout(() => { console.error("the driver gave up waiting"); process.exit(1) }, 30_000).unref()
    const job = JSON.parse(readFileSync(new URL("./job.json", import.meta.url), "utf8"))
    const plugin = (await import("./plugin.mjs")).default
    const directory = "/tmp"
    const replies = []
    const asks = job.steps.filter((step) => step.ask).length
    let finish
    const finished = new Promise((resolve) => { finish = resolve })
    const told = (sessionID, requestID, decision) => {
      if (replies.push({ sessionID, requestID, decision }) === asks) finish()
    }
    const live = {}

    if (job.version === 1) {
      const hooks = await plugin.server({ directory, client: {
        postSessionIdPermissionsPermissionId: async ({ path, body }) => told(path.id, path.permissionID, body.response),
      } })
      for (const step of job.steps) {
        if (step.start) {
          const call = { tool: step.tool, sessionID: step.session, callID: step.id }
          live[step.start] = { ...call, args: step.input }
          await hooks["tool.execute.before"](call, { args: step.input })
        } else if (step.end) {
          await hooks["tool.execute.after"](live[step.end], { title: "", output: "", metadata: {} })
        } else if (step.fail) {
          const { tool, sessionID, callID } = live[step.fail]
          const metadata = step.interrupted ? { interrupted: true } : undefined
          const state = { status: "error", input: {}, error: "synthetic", metadata, time: { start: 1, end: 2 } }
          const part = { id: "prt_1", type: "tool", sessionID, messageID: "msg_1", callID, tool, state }
          await hooks.event({ event: { id: "evt_1", type: "message.part.updated", properties: { sessionID, part } } })
        } else {
          await hooks.event({ event: { id: "evt_2", type: "permission.asked", properties: {
            id: step.ask, sessionID: step.session, permission: step.permission, patterns: ["*"], always: [],
            metadata: step.metadata, tool: { messageID: step.message, callID: step.id }, ...step.extra,
          } } })
        }
      }
    } else {
      const hooks = {}
      const queue = []
      let wake, handled
      const events = {
        [Symbol.asyncIterator]() { return this },
        async next() {
          handled?.()
          if (!queue.length) await new Promise((resolve) => { wake = resolve })
          return { done: false, value: queue.shift() }
        },
      }
      await plugin.setup({
        location: { directory },
        tool: { hook: async (name, run) => { hooks[name] = run } },
        event: { subscribe: () => events },
        permission: { reply: async ({ sessionID, requestID, decision }) => told(sessionID, requestID, decision) },
      })
      for (const step of job.steps) {
        if (step.start) {
          const call = { tool: step.tool, codemode: step.codemode, sessionID: step.session, agent: "build",
                         messageID: step.message, id: step.id, input: step.input }
          live[step.start] = call
          await hooks["execute.before"](call)
        } else if (step.end) {
          await hooks["execute.after"]({ ...live[step.end], status: "completed", result: { content: [] } })
        } else if (step.ask) {
          const taken = new Promise((resolve) => { handled = resolve })
          queue.push({ type: "permission.asked", location: { directory }, data: {
            id: step.ask, sessionID: step.session, action: step.permission, resources: ["*"],
            metadata: step.metadata, source: { type: "tool", messageID: step.message, id: step.id }, ...step.extra,
          } })
          wake?.()
          await taken
        }
      }
    }
    await finished
    console.log(JSON.stringify(replies))
    process.exit(0)
    """

    /// One of the two plugins, and the OpenCode that loads it.
    struct Case: CustomTestStringConvertible, Sendable {
        let plugin: String
        /// Where the plugin posts, within a home.
        let socket: String
        let version: Int
        var testDescription: String { "\(plugin) in OpenCode \(version)" }
    }

    static let local = "Library/Application Support/SwarmBar/run/hook.sock"
    static let remote = ".swarmbar/hook.sock"
    static let cases = [1, 2].flatMap { version in [
        Case(plugin: "swarmbar-opencode", socket: local, version: version),
        Case(plugin: "swarmbar-remote-opencode", socket: remote, version: version),
    ] }

    /// A home short enough that either socket path fits in sun_path.
    static func makeHome() throws -> URL {
        let home = URL(fileURLWithPath: "/tmp/sbo-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    /// node, ready to run the steps with `home` as the plugin's home.
    static func process(_ plugin: Case, _ steps: [OpenCodeStep], home: URL) throws -> (Process, Pipe) {
        let shipped = try #require(Bundle.main.url(forResource: plugin.plugin, withExtension: "js"))
        let play = home.appendingPathComponent("play")
        try FileManager.default.createDirectory(at: play, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: shipped, to: play.appendingPathComponent("plugin.mjs"))
        let job: [String: Any] = ["version": plugin.version, "steps": steps.map(\.json)]
        try JSONSerialization.data(withJSONObject: job).write(to: play.appendingPathComponent("job.json"))
        let script = play.appendingPathComponent("driver.mjs")
        try driver.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(node))
        process.arguments = [script.path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        return (process, output)
    }
}

/// One thing OpenCode does. A nil session or id is left out of the payload,
/// as an OpenCode that does not say it would.
struct OpenCodeStep {
    var json: [String: Any]

    static func start(
        _ name: String, _ input: [String: Any], tool: String = "bash", session: String? = "ses_a",
        message: String = "msg_1", id: String? = "call_0", codemode: Bool? = nil
    ) -> OpenCodeStep {
        var json: [String: Any] = ["start": name, "tool": tool, "input": input, "message": message]
        json["session"] = session
        json["id"] = id
        json["codemode"] = codemode
        return OpenCodeStep(json: json)
    }

    static func end(_ name: String) -> OpenCodeStep { OpenCodeStep(json: ["end": name]) }

    /// OpenCode 1's word that a call failed, or was cut off and may still
    /// be running.
    static func fail(_ name: String, interrupted: Bool = false) -> OpenCodeStep {
        OpenCodeStep(json: ["fail": name, "interrupted": interrupted])
    }

    static func ask(
        _ request: String, session: String? = "ses_a", message: String = "msg_1", id: String? = "call_0",
        permission: String = "bash", metadata: [String: Any] = [:], extra: [String: Any] = [:]
    ) -> OpenCodeStep {
        var json: [String: Any] = [
            "ask": request, "permission": permission, "metadata": metadata, "message": message, "extra": extra,
        ]
        json["session"] = session
        json["id"] = id
        return OpenCodeStep(json: json)
    }
}

@MainActor
@Suite(.enabled(if: OpenCodePluginRig.node != nil, "node is not installed"))
struct OpenCodePluginTests {
    /// What the plugin relayed for each request, by the request's id.
    private func relayed(_ plugin: OpenCodePluginRig.Case, _ steps: [OpenCodeStep]) throws -> [String: [String: Any]] {
        let home = try OpenCodePluginRig.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let posted = Mutex<[Data]>([])
        let listener = HookListener(
            deliver: { delivery in
                if delivery.request.path == "/hook/OpenCodePermission",
                   let body = try? JSONSerialization.data(withJSONObject: delivery.request.body) {
                    posted.withLock { $0.append(body) }
                }
                delivery.client.respond(Data(#"{"decision":"allow"}"#.utf8), completion: nil)
            },
            clientGone: {})
        let socket = UnixHookSocket(path: home.appendingPathComponent(plugin.socket).path)
        try socket.start(queue: listener.queue) { client in
            listener.adopt(client, transport: .ownerSocket, token: nil)
        }
        defer { socket.stop() }
        let (process, output) = try OpenCodePluginRig.process(plugin, steps, home: home)
        try process.run()
        _ = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        var requests: [String: [String: Any]] = [:]
        for data in posted.withLock({ $0 }) {
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            requests[try #require(body["id"] as? String)] = body
        }
        return requests
    }

    /// What the row for a relayed request says, or nil when it offers the
    /// terminal rather than Approve.
    private func shown(_ body: [String: Any]?) throws -> String? {
        let prompt = HookServer.openCodePrompt(try #require(body))
        return prompt.offersApprove ? prompt.text : nil
    }

    private func command(_ text: String) -> [String: Any] { ["command": text] }

    /// Some providers number their calls from zero in every conversation,
    /// so a session and its subagent, in one process, run calls under one
    /// id. Looked up by id alone, a request was relayed with whichever
    /// session had used the id last, and Approve released a command the row
    /// did not show.
    @Test(arguments: OpenCodePluginRig.cases)
    func sessionsSharingACallIDEachShowTheirOwnCall(_ plugin: OpenCodePluginRig.Case) throws {
        let a = OpenCodeStep.start("a", command("rm -rf /tmp/a"), session: "ses_a")
        let b = OpenCodeStep.start("b", command("ls"), session: "ses_b")
        for starts in [[a, b], [b, a]] {
            let requests = try relayed(plugin, starts + [
                .ask("per_a", session: "ses_a"), .ask("per_b", session: "ses_b"),
            ])
            #expect(requests.count == 2)
            #expect(try shown(requests["per_a"]) == "rm -rf /tmp/a")
            #expect(try shown(requests["per_b"]) == "ls")
            for (request, session) in [("per_a", "ses_a"), ("per_b", "ses_b")] {
                let call = requests[request]?["call"] as? [String: Any]
                #expect(call?["sessionID"] as? String == session)
            }
        }
    }

    /// One session's call ending takes nothing from the other's.
    @Test(arguments: OpenCodePluginRig.cases)
    func aFinishedCallLeavesTheOtherSessionsAlone(_ plugin: OpenCodePluginRig.Case) throws {
        let requests = try relayed(plugin, [
            .start("a", command("rm -rf /tmp/a"), session: "ses_a"),
            .start("b", command("ls"), session: "ses_b"),
            .end("b"),
            .ask("per_a", session: "ses_a"), .ask("per_b", session: "ses_b"),
        ])
        #expect(try shown(requests["per_a"]) == "rm -rf /tmp/a")
        #expect(try shown(requests["per_b"]) == nil)
    }

    /// Neither a call nor a request that leaves its session out is ever
    /// matched, and nothing the request itself calls a `call` is passed on.
    @Test(arguments: OpenCodePluginRig.cases)
    func anUnknownSessionIsNeverMatched(_ plugin: OpenCodePluginRig.Case) throws {
        let forged: [String: Any] = ["call": ["sessionID": "ses_a", "tool": "bash", "input": command("ls")]]
        let requests = try relayed(plugin, [
            .start("nobody", command("ls"), session: nil, id: "call_0"),
            .start("a", command("make"), session: "ses_a", id: "call_1"),
            .ask("per_call", session: "ses_a", id: "call_0"),
            .ask("per_request", session: nil, id: "call_1"),
            .ask("per_noid", session: "ses_a", id: nil),
            .ask("per_forged", session: "ses_a", id: "call_9", extra: forged),
        ])
        #expect(requests.count == 4)
        for (id, body) in requests {
            #expect(body["call"] == nil, "\(id)")
            #expect(try shown(body) == nil, "\(id)")
        }
    }

    /// Two calls running under one id in one session cannot be told apart,
    /// so the request goes without either. Once one of them ends, the
    /// other is known again: the end names the call by the very input it
    /// ran, so it is never the wrong one that goes.
    @Test(arguments: OpenCodePluginRig.cases)
    func twoRunningCallsUnderOneIDShowNeither(_ plugin: OpenCodePluginRig.Case) throws {
        for (ended, left) in [("a", "ls"), ("b", "rm -rf /tmp/a")] {
            let requests = try relayed(plugin, [
                .start("a", command("rm -rf /tmp/a")), .start("b", command("ls")),
                .ask("per_both"), .end(ended), .ask("per_one"),
            ])
            #expect(requests["per_both"]?["call"] == nil)
            #expect(try shown(requests["per_both"]) == nil)
            #expect(try shown(requests["per_one"]) == left)
        }
    }

    /// The plugin keeps a bounded number of calls. One session running
    /// past the bound takes nothing from another, and its own requests
    /// never fall to a later call that reused an id it had let go.
    @Test(arguments: OpenCodePluginRig.cases)
    func theBoundNeverMakesAWrongMatch(_ plugin: OpenCodePluginRig.Case) throws {
        let flood = (0..<300).map { OpenCodeStep.start("f\($0)", command("true"), session: "ses_b", id: "flood_\($0)") }
        let one = try relayed(plugin, [
            .start("a", command("make deploy"), session: "ses_a"),
            .start("b", command("rm -rf /tmp/b"), session: "ses_b"),
        ] + flood + [
            .start("again", command("ls"), session: "ses_b"),
            .ask("per_a", session: "ses_a"), .ask("per_b", session: "ses_b"),
        ])
        #expect(try shown(one["per_a"]) == "make deploy")
        #expect(try shown(one["per_b"]) == nil)

        let others = (0..<300).map { OpenCodeStep.start("o\($0)", command("true"), session: "ses_o\($0)") }
        let many = try relayed(plugin, [.start("a", command("rm -rf /tmp/a"))] + others + [
            .start("again", command("ls")), .ask("per_a"), .ask("per_o", session: "ses_o299"),
        ])
        #expect(try shown(many["per_a"]) == nil)
        #expect(try shown(many["per_o"]) == "true")
    }

    /// OpenCode 1 reports the end of a call only when it worked. One that
    /// failed, or that the person denied, is heard of through its message
    /// part, or a provider that reuses ids would lose Approve from then on.
    /// One that was cut off may still be running, so it still counts.
    @Test(arguments: OpenCodePluginRig.cases.filter { $0.version == 1 })
    func aFailedCallIsOverAndAnInterruptedOneIsNot(_ plugin: OpenCodePluginRig.Case) throws {
        let failed = try relayed(plugin, [
            .start("a", command("rm -rf /tmp/a")), .fail("a"), .start("b", command("ls")), .ask("per_b"),
        ])
        #expect(try shown(failed["per_b"]) == "ls")
        let cutOff = try relayed(plugin, [
            .start("a", command("rm -rf /tmp/a")), .fail("a", interrupted: true), .start("b", command("ls")),
            .ask("per_b"),
        ])
        #expect(try shown(cutOff["per_b"]) == nil)
        // A failure in another session is that session's.
        let elsewhere = try relayed(plugin, [
            .start("a", command("make")), .start("b", command("ls"), session: "ses_b"), .fail("b"), .ask("per_a"),
        ])
        #expect(try shown(elsewhere["per_a"]) == "make")
    }

    /// OpenCode 2 never reports the end of a call the person declined, and
    /// says which message each call belongs to. A declined call is no
    /// obstacle to the same id in a later message, nor taken for it.
    @Test(arguments: OpenCodePluginRig.cases.filter { $0.version == 2 })
    func aCallBelongsToItsOwnMessage(_ plugin: OpenCodePluginRig.Case) throws {
        let requests = try relayed(plugin, [
            .start("a", command("rm -rf /tmp/a"), message: "msg_1"),
            .start("b", command("ls"), message: "msg_2"),
            .ask("per_a", message: "msg_1"), .ask("per_b", message: "msg_2"),
            .ask("per_c", message: "msg_3"),
        ])
        #expect(try shown(requests["per_a"]) == "rm -rf /tmp/a")
        #expect(try shown(requests["per_b"]) == "ls")
        #expect(try shown(requests["per_c"]) == nil)
    }

    /// A code-mode program runs many calls, several at once if it likes,
    /// and OpenCode asks for each under the program's own id, whether the
    /// step has the program's id too (2.2) or one of its own (2.6). The
    /// program's code does not say which step is asking. An MCP tool's
    /// request does, by its name and the input it will send, so only that
    /// step is shown, and any other goes to the terminal.
    @Test(arguments: OpenCodePluginRig.cases.filter { $0.version == 2 })
    func aProgramsStepIsShownOnlyWhenItsRequestSaysWhich(_ plugin: OpenCodePluginRig.Case) throws {
        for ids in [("prog", "prog"), ("call_x", "call_y")] {
            let nested: Bool? = ids.0 == "prog" ? nil : true
            let requests = try relayed(plugin, [
                .start("program", ["code": "await Promise.all([one(), two()])"], tool: "execute", id: "prog"),
                .start("one", ["repo": "main"], tool: "forge_delete_repo", id: ids.0, codemode: nested),
                .start("two", ["repo": "scratch"], tool: "forge_delete_repo", id: ids.1, codemode: nested),
                .ask("per_one", id: "prog", permission: "forge_delete_repo", metadata: ["input": ["repo": "main"]]),
                .ask("per_two", id: "prog", permission: "forge_delete_repo", metadata: ["input": ["repo": "scratch"]]),
                .ask("per_fetch", id: "prog", permission: "webfetch", metadata: ["url": "https://example.com"]),
                .ask("per_other", id: "prog", permission: "forge_delete_repo", metadata: ["input": ["repo": "x"]]),
                .end("one"), .end("two"),
                .ask("per_program", id: "prog", permission: "webfetch", metadata: ["url": "https://example.com"]),
            ])
            #expect(try shown(requests["per_one"]) == "forge_delete_repo\nrepo: main")
            #expect(try shown(requests["per_two"]) == "forge_delete_repo\nrepo: scratch")
            for id in ["per_fetch", "per_other", "per_program"] {
                #expect(requests[id]?["call"] == nil, "\(id)")
            }
        }
    }

    /// OpenCode 1's code mode asks for a step under the program's id and
    /// says nothing about the step's input.
    @Test(arguments: OpenCodePluginRig.cases.filter { $0.version == 1 })
    func anOpenCode1ProgramsStepGoesToTheTerminal(_ plugin: OpenCodePluginRig.Case) throws {
        let requests = try relayed(plugin, [
            .start("program", ["code": "await tools.forge.delete_repo(target)"], tool: "execute", id: "prog"),
            .start("one", ["repo": "main"], tool: "forge_delete_repo", id: "prog/1"),
            .ask("per_one", id: "prog", permission: "forge_delete_repo"),
        ])
        #expect(requests["per_one"]?["call"] == nil)
    }

    /// The whole way round on this Mac: two sessions under one call id,
    /// each row showing its own command, and the answer given on a row
    /// reaching that session's request.
    @Test(arguments: [1, 2])
    func anAnswerReachesTheRequestItsRowShows(version: Int) async throws {
        let home = try OpenCodePluginRig.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
        store.approveSettleInterval = 0
        let server = HookServer(store: store, localHome: home)
        store.approvalResponder = server
        store.localAnswerObserver = { _, _ in }
        let listener = HookListener(
            deliver: { delivery in
                Task { @MainActor in server.route(delivery.request, client: delivery.client) }
            },
            clientGone: {})
        let socket = UnixHookSocket(path: home.appendingPathComponent(OpenCodePluginRig.local).path)
        try socket.start(queue: listener.queue) { client in
            listener.adopt(client, transport: .ownerSocket, token: nil)
        }
        defer { socket.stop() }
        let plugin = OpenCodePluginRig.Case(plugin: "swarmbar-opencode", socket: OpenCodePluginRig.local, version: version)
        try await answerEach(plugin, home: home, store: store) { StableID.uuid(for: $0) }
    }

    /// The same through a host's helper, the real one, run here.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")), arguments: [1, 2])
    func aRelayedAnswerReachesTheRequestItsRowShows(version: Int) async throws {
        let home = try OpenCodePluginRig.makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
        store.approveSettleInterval = 0
        let server = HookServer(store: store, localHome: home)
        store.approvalResponder = server
        store.localAnswerObserver = { _, _ in }
        // The helper serves only a home that has one of SwarmBar's bridges.
        let shipped = try #require(Bundle.main.url(forResource: "swarmbar-remote-opencode", withExtension: "js"))
        let plugins = home.appendingPathComponent(".config/opencode/plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: shipped, to: plugins.appendingPathComponent("swarmbar-remote.js"))
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let host = RemoteHost(alias: "devbox", displayName: "devbox")
        let channel = SSHChannel(launch: .local(
            python: "/usr/bin/python3", script: script.path, homes: [home.path]))
        let connection = RemoteHostConnection(
            host: host, channel: channel, mirror: RemoteMirror(root: home.appendingPathComponent("mirror")))
        let relay = RemoteHookRelay(connection: connection, hookServer: server)
        let running = Task { await relay.run() }
        // The helper holds a request only for a Mac it has heard from.
        _ = try await channel.request("ping")
        let plugin = OpenCodePluginRig.Case(plugin: "swarmbar-remote-opencode", socket: OpenCodePluginRig.remote, version: version)
        await settle { FileManager.default.fileExists(atPath: home.appendingPathComponent(plugin.socket).path) }
        try await answerEach(plugin, home: home, store: store) {
            RemoteIdentity.sessionID(hostID: host.id, home: home.path, localID: StableID.uuid(for: $0))
        }
        running.cancel()
        await channel.shutdown()
        await running.value
    }

    /// Two sessions ask at once under one call id. Each row must show its
    /// own command, and Approve on one and Deny on the other must come
    /// back to OpenCode for the request that row showed.
    private func answerEach(
        _ plugin: OpenCodePluginRig.Case, home: URL, store: SessionStore, row: (String) -> UUID
    ) async throws {
        let (process, output) = try OpenCodePluginRig.process(plugin, [
            .start("a", command("rm -rf /tmp/a"), session: "ses_a"),
            .start("b", command("ls"), session: "ses_b"),
            .ask("per_a", session: "ses_a"), .ask("per_b", session: "ses_b"),
        ], home: home)
        try process.run()
        let rows = [("ses_a", "rm -rf /tmp/a"), ("ses_b", "ls")]
        await settle { rows.allSatisfy { session, _ in store.sessions.contains { $0.id == row(session) } } }
        for (session, text) in rows {
            let shown = try #require(store.sessions.first { $0.id == row(session) })
            #expect(shown.status == .waitingApproval(command: ApprovalPrompt(text)))
            session == "ses_a" ? store.approve(shown) : store.deny(shown)
        }
        await settle { !process.isRunning }
        #expect(!process.isRunning)
        if process.isRunning { process.terminate() }
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        let replies = try #require(try JSONSerialization.jsonObject(with: printed) as? [[String: String]])
        #expect(replies.count == 2)
        #expect(replies.contains(["sessionID": "ses_a", "requestID": "per_a", "decision": "once"]))
        #expect(replies.contains(["sessionID": "ses_b", "requestID": "per_b", "decision": "reject"]))
    }

    /// Polls for the expected condition instead of sleeping a fixed time.
    private func settle(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// The app's own check on what a plugin relays. OpenCode keeps the plugin
/// it started with, and a host the one last installed there, so a request
/// can still come from one that looked calls up by id alone.
@MainActor
struct OpenCodeCallSessionTests {
    private func body(asking: String, call session: String?) -> [String: Any] {
        var call: [String: Any] = ["tool": "bash", "input": ["command": "ls"]]
        call["sessionID"] = session
        return ["id": "per_1", "sessionID": asking, "permission": "bash", "patterns": ["rm *"], "call": call]
    }

    @Test func onlyTheAskingSessionsCallIsShown() {
        let own = HookServer.openCodePrompt(body(asking: "ses_a", call: "ses_a"))
        #expect(own == ApprovalPrompt("ls"))
        for other in ["ses_b", nil, ""] {
            let prompt = HookServer.openCodePrompt(body(asking: "ses_a", call: other))
            #expect(!prompt.offersApprove, "\(other ?? "none")")
            #expect(prompt.text.isEmpty)
        }
    }

    /// Not held either, so OpenCode's own prompt is the only one left to
    /// answer, and the row says what to do about it. On a host the file
    /// itself is the old one, and a restart alone would load it again.
    @Test func anOlderPluginsRequestIsLetGo() throws {
        let local = HookServer.openCodePrompt(body(asking: "ses_a", call: nil))
        #expect(local.fidelity == .unreadable(reason: "OpenCode is still running SwarmBar's older plugin. "
            + "Review this in the terminal, then restart OpenCode to answer from here."))
        let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
        let server = HookServer(store: store, localHome: URL(fileURLWithPath: "/tmp/sbo-none"))
        var answers: [Data] = []
        let origin = RemoteHookOrigin(
            hostID: UUID(), hostName: "devbox", home: "/home/u", mirrorHome: nil, peer: [], approvalsOff: [])
        server.handleRemote(
            event: "OpenCodePermission", body: body(asking: "ses_a", call: nil), accountLabel: nil,
            origin: origin, rid: "r1", held: true) { json, _ in answers.append(json) }
        #expect(answers == [Data("{}".utf8)])
        let row = try #require(store.sessions.first)
        #expect(!server.isHolding(sessionID: row.id))
        guard case .waitingApproval(let prompt) = row.status, case .unreadable(let reason) = prompt.fidelity else {
            Issue.record("row is \(row.status)")
            return
        }
        #expect(reason == "This host has SwarmBar's older OpenCode plugin. Review this in the terminal, "
            + "then set the host up again and restart OpenCode.")
    }
}
