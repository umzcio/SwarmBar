import Foundation
import Testing
@testable import SwarmBar

/// A request can carry one argument under two spellings of its name that
/// something on the way to the row takes for one. Whatever reads it then
/// keeps one value and drops the other, the row shows what was kept, and
/// Approve releases a call the agent reads with both. None of these may be
/// offered for approval, and none may cost an honest call its Approve.

// MARK: - Shared

/// A JSON object with its names in the order given, repeats included, which
/// no Swift dictionary could write. Values are JSON text.
private func object(_ members: [(name: String, value: String)]) -> String {
    "{" + members.map { "\"\($0.name)\":\($0.value)" }.joined(separator: ",") + "}"
}

/// Two names that are one key to a Swift dictionary and two to everything
/// that receives the call.
private struct Twins: Sendable, CustomTestStringConvertible {
    let first: String
    let second: String
    let testDescription: String

    /// Both orders of each pair: which of the two a dictionary keeps
    /// depends on it.
    static let all: [Twins] = [
        ("\u{212A}ey", "Key", "Kelvin sign and K"),
        ("caf\u{E9}", "cafe\u{301}", "composed and decomposed"),
    ].flatMap { a, b, name in
        [Twins(first: a, second: b, testDescription: name),
         Twins(first: b, second: a, testDescription: name + ", reversed")]
    }

    /// A call's arguments with the twins at the top, inside an object, and
    /// inside an object in a list.
    var arguments: [String] {
        let twins = [(first, "\"decoy\""), (second, "\"real\"")]
        return [
            object([("path", "\"/tmp/p\"")] + twins),
            object([("path", "\"/tmp/p\""), ("options", object(twins))]),
            object([("path", "\"/tmp/p\""), ("items", "[1,[" + object(twins) + "]]")]),
        ]
    }
}

/// Names no two of which are alike, in scripts a person might really use.
private let honestArguments = object([
    ("caf\u{E9}", "\"one\""), ("\u{540D}\u{524D}", "\"two\""), ("K", "\"three\""),
    ("na\u{EF}ve", object([("caf\u{E9}", "1"), ("K", "2")])),
])
private let honestLines = ["caf\u{E9}: one", "\u{540D}\u{524D}: two", "K: three"]

// MARK: - Hooks and Grok

/// Claude Code, the Kimi family, OpenCode and Grok, from the bytes each one
/// hands over: a hook body off a socket, a relayed event, a line of Grok's
/// updates. All of them parse with JSONSerialization, which keeps both
/// twins, and are then cast to a Swift dictionary, which does not.
@MainActor
struct EquivalentArgumentNameTests {
    private final class Client: HookClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _responses: [Data] = []
        func start(on queue: DispatchQueue, onData: @escaping @Sendable (Data?, Bool) -> Void) {}
        func respond(_ data: Data, completion: (@Sendable (Bool) -> Void)?) {
            lock.withLock { _responses.append(data) }
            completion?(true)
        }
        func cancel() {}
        var isGone: Bool { false }
        var responses: [Data] { lock.withLock { _responses } }
    }

    @MainActor private final class Replier: RemoteHookReplying {
        var replies: [(rid: String, body: JSONValue)] = []
        func sendHookReply(rid: String, body: JSONValue) async throws { replies.append((rid, body)) }
    }

    /// A store and server that read no real home and drive no terminal.
    private func rig() throws -> (store: SessionStore, server: HookServer, home: URL) {
        let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
        store.approveSettleInterval = 0
        store.localAnswerObserver = { _, _ in }
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("argument-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let server = HookServer(store: store, localHome: home)
        store.approvalResponder = server
        return (store, server, home)
    }

    /// The hook as it arrives, read by the server's own parser.
    private func request(_ event: String, _ json: String) throws -> HookServer.Request {
        let head = "POST /hook/\(event) HTTP/1.1\r\nContent-Length: \(json.utf8.count)\r\n\r\n"
        guard case .complete(let request) = HookServer.parseRequest(Data((head + json).utf8)) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return request
    }

    private func permission(_ session: String, tool: String = "mcp__store__put", _ arguments: String) -> String {
        object([("session_id", "\"\(session)\""), ("tool_name", "\"\(tool)\""),
                ("tool_call_id", "\"call_1\""), ("tool_input", arguments)])
    }

    private func openCodePermission(_ session: String, _ arguments: String) -> String {
        let id = ("sessionID", "\"\(session)\"")
        return object([("id", "\"per_1\""), id, ("permission", "\"store_put\""),
                       ("call", object([id, ("tool", "\"store_put\""), ("input", arguments)]))])
    }

    private func prompt(_ store: SessionStore, _ id: UUID) -> ApprovalPrompt? {
        guard case .waitingApproval(let prompt) = store.sessions.first(where: { $0.id == id })?.status
        else { return nil }
        return prompt
    }

    /// The row names no value at all: neither twin is shown as the request.
    private func expectUnreadable(_ prompt: ApprovalPrompt?, _ what: String) {
        guard let prompt else { Issue.record("\(what): no approval row"); return }
        #expect(!prompt.offersApprove, "\(what)")
        guard case .unreadable(let reason) = prompt.fidelity else { return }
        #expect(reason.contains("cannot read"), "\(what): \(reason)")
        #expect(reason.contains("terminal"), "\(what): \(reason)")
        #expect(!prompt.text.contains("decoy") && !prompt.text.contains("real"), "\(what)")
    }

    /// What the rest of this suite is about: the parser keeps both names
    /// and the cast loses one. Were that ever to change, the check on what
    /// the parser returned would be looking at a call already cut down.
    @Test(arguments: Twins.all) fileprivate func theParserKeepsWhatTheCastDrops(twins: Twins) throws {
        let parsed = try JSONSerialization.jsonObject(with: Data(twins.arguments[0].utf8))
        #expect((parsed as? NSDictionary)?.count == 3)
        #expect((parsed as? [String: Any])?.count == 2)
    }

    @Test(arguments: Twins.all) fileprivate func aClaudeRequestIsReleasedNotHeld(twins: Twins) throws {
        for arguments in twins.arguments {
            let (store, server, _) = try rig()
            let id = UUID(), client = Client()
            server.route(try request("PermissionRequest", permission(id.uuidString, arguments)), client: client)
            expectUnreadable(prompt(store, id), arguments)
            // Let go at once, so Claude Code shows its own prompt.
            #expect(client.responses == [Data("{}".utf8)])
            #expect(!server.isHolding(sessionID: id))
            store.approve(try #require(store.sessions.first { $0.id == id }))
            #expect(client.responses.count == 1)
        }
    }

    /// Kimi and BearCode rows are answered by a digit, bound to the one
    /// request their hooks say is waiting, which must not be one either.
    @Test(arguments: Twins.all) fileprivate func aKimiRequestTakesNoDigit(twins: Twins) throws {
        for arguments in twins.arguments {
            let (store, server, home) = try rig()
            let raw = "session_\(UUID().uuidString)", id = StableID.uuid(for: raw)
            let dir = home.appendingPathComponent(".kimi-code")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data((object([("sessionId", "\"\(raw)\"")]) + "\n").utf8)
                .write(to: dir.appendingPathComponent("session_index.jsonl"))
            // A shell call, the only kind of Kimi row Approve can press.
            let shell = arguments.replacingOccurrences(of: "\"path\":\"/tmp/p\"", with: "\"command\":\"ls\"")
            server.route(try request("PermissionRequest", permission(raw, tool: "Bash", shell)), client: Client())
            #expect(store.sessions.first { $0.id == id }?.tool == .kimiCode)
            expectUnreadable(prompt(store, id), shell)
            #expect(KimiRequests.answerable(id)?.prompt.offersApprove == false)
            KimiRequests.forget(id)
        }
    }

    @Test(arguments: Twins.all) fileprivate func anOpenCodeRequestIsReleasedNotHeld(twins: Twins) throws {
        for arguments in twins.arguments {
            let (store, server, _) = try rig()
            let raw = "ses_\(UUID().uuidString)", id = StableID.uuid(for: raw), client = Client()
            server.route(try request("OpenCodePermission", openCodePermission(raw, arguments)), client: client)
            expectUnreadable(prompt(store, id), arguments)
            #expect(client.responses == [Data("{}".utf8)])
            #expect(!server.isHolding(sessionID: id))
        }
    }

    /// The same two, relayed from a host as its helper writes them.
    @Test(arguments: Twins.all) fileprivate func aRelayedRequestIsReleasedNotHeld(twins: Twins) async throws {
        for arguments in twins.arguments {
            let (store, server, _) = try rig()
            let mirrorRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("argument-names-mirror-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
            let hostID = UUID(), replier = Replier(), claude = UUID(), openCode = "ses_\(UUID().uuidString)"
            let relay = RemoteHookRelay(
                hostID: hostID, hostName: "example-host", mirror: RemoteMirror(root: mirrorRoot),
                events: AsyncStream { $0.finish() }, replier: replier, hookServer: server, approvalsOff: { [] })
            func event(_ rid: String, _ path: String, _ body: String) -> HelperEvent {
                HelperEvent(name: "hook", payload: Data(object([
                    ("event", "\"hook\""), ("rid", "\"\(rid)\""), ("home", "\"/home/a\""), ("path", "\"\(path)\""),
                    ("peer", "[\"curl\",\"sh\",\"claude\"]"), ("held", "true"), ("body", body),
                ]).utf8))
            }
            relay.handle(event("r1", "/hook/PermissionRequest", permission(claude.uuidString, arguments)))
            relay.handle(event("r2", "/hook/OpenCodePermission", openCodePermission(openCode, arguments)))
            for local in [claude, StableID.uuid(for: openCode)] {
                let id = RemoteIdentity.sessionID(hostID: hostID, home: "/home/a", localID: local)
                expectUnreadable(prompt(store, id), arguments)
                #expect(!server.isHolding(sessionID: id))
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while replier.replies.count < 2, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(replier.replies.map(\.rid).sorted() == ["r1", "r2"])
            #expect(replier.replies.allSatisfy { $0.body == .object([:]) })
        }
    }

    private func grokCall(_ arguments: String) -> String {
        object([("method", "\"session/update\""), ("params", object([("update", object([
            ("sessionUpdate", "\"tool_call\""), ("toolCallId", "\"c1\""), ("title", "\"use_tool\""),
            ("rawInput", arguments),
        ]))]))])
    }

    /// Grok's rows are built from its recorded call, and so is the check a
    /// press makes at the last moment.
    @Test(arguments: Twins.all) fileprivate func aGrokCallIsNotReadOrPressed(twins: Twins) {
        for arguments in twins.arguments {
            for callID in ["c1", nil] {
                let pending = GrokUpdatesParser.pendingToolPrompt(
                    tail: grokCall(arguments), tool: "use_tool", callID: callID, fromStart: true)
                expectUnreadable(pending, arguments)
                #expect(!GrokAnswerCheck.mayAnswer(shown: pending, pending: pending))
            }
        }
    }

    /// Read on a background thread, as discovery reads Grok's calls, where
    /// the stack is small. Every level down to the limit is looked at, and
    /// anything deeper is unreadable: writing such a call out for the row
    /// once overflowed that stack and ended the app.
    @Test func aDeeplyNestedCallIsReadToTheLimitAndNoFurther() async {
        func nested(_ levels: Int, around innermost: String) -> String {
            String(repeating: "{\"a\":", count: levels) + innermost + String(repeating: "}", count: levels)
        }
        func read(_ arguments: String) async -> ApprovalPrompt {
            let tail = grokCall(arguments)
            return await Task.detached {
                GrokUpdatesParser.pendingToolPrompt(tail: tail, tool: "use_tool", callID: "c1", fromStart: true)
            }.value
        }
        let twins = object([("K", "1"), ("\u{212A}", "2")]), honest = object([("K", "1"), ("k", "2")])
        let limit = StrictJSONObject.maxDepth
        expectUnreadable(await read(nested(limit - 1, around: twins)), "twins at the limit")
        #expect(await read(nested(limit - 1, around: honest)).offersApprove)
        for levels in [limit, 400] {
            expectUnreadable(await read(nested(levels, around: honest)), "\(levels + 1) levels")
        }
    }

    /// Names that are merely not ASCII, no two alike, are shown whole and
    /// stay approvable from every source.
    @Test func ordinaryNonASCIINamesAreStillApprovable() throws {
        let (store, server, _) = try rig()
        let id = UUID(), client = Client()
        server.route(try request("PermissionRequest", permission(id.uuidString, honestArguments)), client: client)
        #expect(client.responses.isEmpty)
        #expect(server.isHolding(sessionID: id))
        let raw = "ses_\(UUID().uuidString)", openCode = Client()
        server.route(try request("OpenCodePermission", openCodePermission(raw, honestArguments)), client: openCode)
        #expect(openCode.responses.isEmpty)
        #expect(server.isHolding(sessionID: StableID.uuid(for: raw)))
        let grok = GrokUpdatesParser.pendingToolPrompt(
            tail: grokCall(honestArguments), tool: "use_tool", callID: "c1", fromStart: true)
        for shown in [prompt(store, id), prompt(store, StableID.uuid(for: raw)), grok] {
            #expect(shown?.offersApprove == true)
            for line in honestLines { #expect(shown?.text.contains(line) == true, "\(line)") }
        }
        // Answered now, so the hold's timer does not outlive the test.
        store.approve(try #require(store.sessions.first { $0.id == id }))
        #expect(client.responses.count == 1)
        store.deny(try #require(store.sessions.first { $0.id == StableID.uuid(for: raw) }))
    }

    /// These agents match names exactly, so two that differ only in case
    /// are two arguments, and the row lists both.
    @Test func namesThatDifferInCaseAreTwoArgumentsHere() {
        let arguments: [String: Any] = ["path": "/tmp/one", "Path": "/tmp/two"]
        let hook = HookServer.approvalPrompt(["tool_name": "mcp__store__put", "tool_input": arguments])
        #expect(hook == "mcp__store__put\nPath: /tmp/two\npath: /tmp/one")
        let openCode = HookServer.openCodePrompt(["call": ["tool": "store_put", "input": arguments]])
        #expect(openCode == "store_put\nPath: /tmp/two\npath: /tmp/one")
        let grok = GrokUpdatesParser.pendingToolPrompt(
            tail: grokCall(object([("path", "\"/tmp/one\""), ("Path", "\"/tmp/two\"")])),
            tool: "use_tool", callID: "c1", fromStart: true)
        #expect(grok == "use_tool\nPath: /tmp/two\npath: /tmp/one")
    }

    /// Arguments that are not an object were dropped by the same cast, and
    /// the row offered Approve for the tool's name alone. A call with none
    /// at all is its name.
    @Test func argumentsThatAreNotAnObjectAreNotDropped() {
        for input in [["rm", "-rf", "/tmp/p"], "rm -rf /tmp/p", 7] as [Any] {
            expectUnreadable(
                HookServer.approvalPrompt(["tool_name": "mcp__store__put", "tool_input": input]), "\(input)")
        }
        #expect(HookServer.approvalPrompt(["tool_name": "mcp__store__list"]) == "mcp__store__list")
        #expect(HookServer.approvalPrompt(["tool_name": "mcp__store__list", "tool_input": NSNull()])
            == "mcp__store__list")
        #expect(HookServer.approvalPrompt(["tool_name": "mcp__store__list", "tool_input": [String: Any]()])
            == "mcp__store__list")
    }
}
