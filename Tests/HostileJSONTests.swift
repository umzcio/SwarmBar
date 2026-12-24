import Foundation
import Testing
@testable import SwarmBar

/// JSON that an agent, or an account on a watched host, wrote is read on
/// threads with little stack, ahead of everyone else's sessions, and some of
/// it on the main actor. What reading it costs has to follow from its size.
/// A 3 KB hook could end the app, and one name in a file could hold up every
/// home after it for half a minute.
@MainActor
struct HostileJSONTests {
    /// Every way a call's arguments reach an approval row through a parser
    /// of this app's own.
    enum Source: CaseIterable {
        case hook, openCodeHook, relayedHook, grok, antigravity
    }

    private final class Replier: RemoteHookReplying, @unchecked Sendable {
        private let lock = NSLock()
        private var _replies: [(rid: String, body: JSONValue)] = []
        var replies: [(rid: String, body: JSONValue)] { lock.withLock { _replies } }
        func sendHookReply(rid: String, body: JSONValue, to generation: Int) async throws {
            lock.withLock { _replies.append((rid, body)) }
        }
    }

    private struct Host {
        let store: SessionStore
        let server: HookServer
        let relay: RemoteHookRelay
        let replier: Replier
        let mirror: RemoteMirror
        let id = UUID()
    }

    /// A host whose helper relays what it is given, over an empty mirror.
    private func host() throws -> Host {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostile-json-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = SessionStore(defaults: TestPreferences())
        store.localAnswerObserver = { _, _ in }
        let server = HookServer(store: store, localHome: root)
        store.approvalResponder = server
        let mirror = RemoteMirror(root: root), replier = Replier()
        let relay = RemoteHookRelay(
            hostID: UUID(), hostName: "example-host", mirror: mirror,
            events: AsyncStream { $0.finish() }, replier: replier, hookServer: server, approvalsOff: { [] })
        return Host(store: store, server: server, relay: relay, replier: replier, mirror: mirror)
    }

    /// Three thousand bytes, nested deep enough to run JSONSerialization out
    /// of the stack a task has, and not so deep that it gives up before.
    private static let bottomless = String(repeating: #"{"a":"#, count: 500) + "1" + String(repeating: "}", count: 500)

    @Test func aTranscriptLineNestedDeepDoesNotEndTheApp() async throws {
        let tail = #"{"type":"user","timestamp":"2026-08-01T10:00:00.000Z","message":{"content":"hi"}}"#
            + "\n" + Self.bottomless + "\n"
        let now = try #require(ClaudeSessionParser.date("2026-08-01T10:00:05Z"))
        let parsed = await Task.detached { ClaudeSessionParser.parse(tail: tail, now: now) }.value
        #expect(parsed?.status == .working(activity: "Thinking…"))
    }

    @Test func aSessionRecordNestedDeepDoesNotEndTheApp() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hostile-record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent(".claude/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        try Self.bottomless.write(to: sessions.appendingPathComponent("1.json"), atomically: true, encoding: .utf8)
        try #"{"sessionId":"\#(id)","pid":77}"#
            .write(to: sessions.appendingPathComponent("2.json"), atomically: true, encoding: .utf8)
        let found = await Task.detached {
            TerminalFocuser.claudePidsBySession(home: home, isLive: { _, _ in true })
        }.value
        #expect(found == [id: 77])
    }

    /// Linux says of no file when it was made, so the first lines of every
    /// transcript there are read for it as the snapshot is written.
    @Test func aHostsFirstLineNestedDeepDoesNotEndTheApp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hostile-head-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let text = Data((Self.bottomless + "\n" + #"{"type":"user","timestamp":"2026-08-01T10:00:00.000Z"}"# + "\n").utf8)
        let path = "/home/u/.claude/projects/-home-u-demo/\(UUID().uuidString.lowercased()).jsonl"
        let snapshot = RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "example-host", system: "Linux", now: 0,
            homes: [RemoteHome(path: "/home/u", user: "u")],
            files: [RemoteFileRecord(
                path: path, size: text.count, mtime: Date.now.timeIntervalSince1970, created: nil, reset: true,
                chunks: [RemoteChunk(offset: 0, data: text)])],
            dirs: [], omitted: [], warnings: [], processes: [], processesFailed: false)
        let mirror = RemoteMirror(root: root)
        _ = try await Task.detached { try mirror.apply(snapshot) }.value
        let written = try FileManager.default.attributesOfItem(atPath: try #require(mirror.local(path)).path)
        #expect(written[.creationDate] as? Date == ClaudeSessionParser.date("2026-08-01T10:00:00.000Z"))
    }

    private func relayed(_ body: String, held: Bool = true) -> HelperEvent {
        HelperEvent(name: "hook", payload: Data("""
            {"event":"hook","rid":"r1","home":"/home/a","path":"/hook/PermissionRequest",\
            "peer":["curl","sh","claude"],"held":\(held),"body":\(body)}
            """.utf8))
    }

    private func permission(_ session: UUID, tool: String = "mcp__store__put", _ arguments: String) -> String {
        "{\"session_id\":\"\(session.uuidString)\",\"tool_name\":\"\(tool)\",\"tool_input\":\(arguments)}"
    }

    private func grokCall(_ arguments: String, id: String = "c1", title: String = "use_tool") -> String {
        "{\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"\(id)\",\"title\":\"\(title)\",\"rawInput\":\(arguments)}}}"
    }

    /// On a dispatch queue, as the listener reads a hook.
    private func onAQueue(_ read: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { done in
            DispatchQueue(label: "test.listener").async { done.resume(returning: read()) }
        }
    }

    /// Whether a call with these arguments would be offered for approval,
    /// read where the app reads it.
    private func offersApprove(_ source: Source, _ arguments: String) async throws -> Bool {
        switch source {
        case .hook, .openCodeHook:
            let body = source == .hook ? permission(UUID(), arguments)
                : "{\"sessionID\":\"ses_1\",\"call\":{\"sessionID\":\"ses_1\",\"tool\":\"store_put\",\"input\":\(arguments)}}"
            let text = "POST /hook/x HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
            return await onAQueue {
                guard case .complete(let request) = HookServer.parseRequest(Data(text.utf8)) else { return false }
                return (source == .hook ? HookServer.approvalPrompt(request.body) : HookServer.openCodePrompt(request.body))
                    .offersApprove
            }
        case .relayedHook:
            let host = try host(), event = relayed(permission(host.id, arguments))
            let attribution = await RemoteHookRelay.attribute(event, mirror: host.mirror)
            host.relay.handle(event, attribution: attribution)
            defer { host.server.cancelRemote(rid: "r1") }
            guard case .waitingApproval(let prompt)? = host.store.sessions.first?.status else { return false }
            return prompt.offersApprove
        case .grok:
            let tail = grokCall(arguments)
            return await Task.detached {
                _ = GrokUpdatesParser.parse(tail: tail)
                return GrokUpdatesParser.pendingToolCall(tail: tail, tool: "use_tool", callID: "c1", fromStart: true).prompt
                    .offersApprove
            }.value
        case .antigravity:
            let metadata = agyCall("mcp-store.put", arguments)
            return await Task.detached {
                AntigravityConversation.pending(inMetadata: metadata)?.prompt.offersApprove == true
            }.value
        }
    }

    // MARK: - Nesting

    private func nested(_ levels: Int) -> String {
        String(repeating: "{\"a\":", count: levels) + "1" + String(repeating: "}", count: levels)
    }

    /// The parser recurses and gives up only past 512 levels, but the stack
    /// of a queue or a task is spent some 40 short of that, and the app with
    /// it. Lists nest as well as objects do, and a value that never closes
    /// is still nested.
    @Test(arguments: Source.allCases) func aDeeplyNestedCallNeverReachesTheParser(source: Source) async throws {
        #expect(try await offersApprove(source, nested(StrictJSONObject.maxDepth)))
        for levels in [StrictJSONObject.maxDepth + 1, 100, 300, 470, 500, 511, 600, 30_000] {
            #expect(try await !offersApprove(source, nested(levels)), "\(levels) levels")
            let list = "{\"a\":" + String(repeating: "[", count: levels) + String(repeating: "]", count: levels) + "}"
            #expect(try await !offersApprove(source, list), "\(levels) lists")
            #expect(try await !offersApprove(source, "{\"a\":" + String(repeating: "[", count: levels)), "\(levels) open")
        }
    }

    /// The same in the envelope a hook comes in, and in the file a relayed
    /// hook's tool is looked up in.
    @Test func nestingAnywhereElseIsNotReadEither() async throws {
        let id = UUID().uuidString
        let body = "{\"session_id\":\"\(id)\",\"x\":\(nested(500))}"
        let text = "POST /hook/Stop HTTP/1.1\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        #expect(await onAQueue {
            if case .malformed = HookServer.parseRequest(Data(text.utf8)) { true } else { false }
        })
        let host = try host()
        #expect(await RemoteHookRelay.attribute(relayed(body), mirror: host.mirror) == nil)

        let home = try #require(host.mirror.local("/home/a"))
        let grok = home.appendingPathComponent(".grok")
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        try Data("[{\"session_id\":\"\(id)\",\"x\":\(nested(500))}]".utf8)
            .write(to: grok.appendingPathComponent("active_sessions.json"))
        // Not read, so Grok's session directories decide, as for a file
        // that is not JSON at all.
        #expect(await Task.detached { HookServer.originTool(rawSessionID: id, home: home) }.value == .claudeCode)
    }

    // MARK: - Combining marks

    /// Ways to write a long run of combining marks into JSON.
    enum Marks: CaseIterable {
        case plain, astral, escaped, escapedAstral, decomposing

        /// Two classes of mark in turn, so putting them in order is work.
        /// The last is of no class of its own and becomes two marks that are.
        func run(_ count: Int) -> String {
            let pair: (String, String) = switch self {
            case .plain: ("\u{301}", "\u{316}")
            case .astral: ("\u{1D165}", "\u{1D16D}")
            case .escaped: ("\\u0301", "\\u0316")
            case .escapedAstral: ("\\uD834\\udd65", "\\ud834\\uDD6D")
            case .decomposing: ("\u{F73}", "\u{F73}")
            }
            return "a" + String(repeating: pair.0 + pair.1, count: count / 2) + (count.isMultiple(of: 2) ? "" : pair.0)
        }
    }

    /// Swift puts a String in its normal form to compare or hash it, which
    /// sorts each run of marks, at a cost that grows with the square of the
    /// run. As a name every reader hashes it, and as a value a tool's name
    /// or a session's id is compared at every turn. A run no writing system
    /// comes near is not read, wherever in the call it is.
    @Test(arguments: Source.allCases, Marks.allCases)
    func aLongRunOfMarksIsNotRead(source: Source, marks: Marks) async throws {
        let limit = StrictJSONObject.maxMarks
        for (run, isRead) in [(limit, true), (limit + 1, false), (5_000, false)] {
            let text = marks.run(run)
            for arguments in [
                "{\"x\":{\"\(text)\":1}}", "{\"x\":[{\"y\":1,\"b\(text)c\":2}]}", "{\"x\":{\"y\":\"\(text)\"}}",
            ] {
                #expect(try await offersApprove(source, arguments) == isRead, "\(run) marks in \(arguments.prefix(24))")
            }
        }
        // Interrupted, the same marks are ordinary, if odd, text.
        let broken = (0..<40).map { "\($0)" + marks.run(limit) }.joined()
        #expect(try await offersApprove(source, "{\"x\":{\"y\":\"\(broken)\"}}"))
    }

    // MARK: - Names

    /// The parser's dictionary hashes a name by at most 96 of its
    /// characters, the same way in every process, so names can be made that
    /// all collide, and each is then compared with every one before it.
    /// What costs is many names in one object, not many objects.
    @Test func anObjectWithTooManyNamesIsNotRead() {
        func object(_ names: Int) -> String {
            "{" + (0..<names).map { "\"n\($0)\":1" }.joined(separator: ",") + "}"
        }
        func isRead(_ text: String) -> Bool { StrictJSONObject.parsed(Data(text.utf8)) != nil }
        let limit = StrictJSONObject.maxNames
        #expect(isRead(object(limit)))
        #expect(!isRead(object(limit + 1)))
        #expect(!isRead("{\"a\":[1,{\"b\":\(object(limit + 1))}]}"))
        #expect(isRead("[" + Array(repeating: object(100), count: 1_000).joined(separator: ",") + "]"))
        #expect(isRead("[" + Array(repeating: object(limit), count: 3).joined(separator: ",") + "]"))
    }

    // MARK: - What is refused costs others nothing

    /// The most each source can be sent, made of what used to be slow. These
    /// held a thread for anything from seconds to hours, and no check made
    /// between one session and the next can interrupt a single comparison.
    @Test(.timeLimit(.minutes(1)), arguments: Source.allCases)
    func theLargestHostileCallIsTurnedAwayAtOnce(source: Source) async throws {
        let bytes = switch source {
        case .hook, .openCodeHook, .relayedHook: HookServer.maxBodyBytes - 1_024
        case .grok: ClaudeCodeMonitor.maxTailBytes
        case .antigravity: AntigravityConversation.maxMetadataBytes - 1_024
        }
        let marks = Marks.plain.run(bytes / 2 - 64)
        let padding = String(repeating: "b", count: 80)
        // Alike wherever CFString's hash looks.
        let alike = (0..<(bytes / 136)).map { "\"\(padding.prefix(34))\(1_000_000 + $0)\(padding)\":1" }
        for arguments in ["{\"\(marks)\":1}", "{\"x\":{\"\(marks)\":1}}", "{\"x\":\"\(marks)\"}",
                          "{\"x\":{\(alike.joined(separator: ","))}}"] {
            #expect(try await !offersApprove(source, arguments))
        }
    }

    /// The parts of a relayed hook that are not arguments, all of them the
    /// host's to write and all of them read on the main actor.
    @Test(.timeLimit(.minutes(1))) func everyPartOfARelayedHookIsHeldToTheSame() async throws {
        let marks = Marks.plain.run(HookServer.maxBodyBytes / 2 - 1_024), id = UUID().uuidString
        for body in [
            permission(UUID(), tool: marks, "{}"),
            "{\"session_id\":\"\(marks)\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}",
            "{\"session_id\":\"\(id)\",\"tool_name\":\"Bash\",\"tool_call_id\":\"\(marks)\"}",
            "{\"session_id\":\"\(id)\",\"\(marks)\":1}",
        ] {
            let host = try host(), event = relayed(body)
            #expect(await RemoteHookRelay.attribute(event, mirror: host.mirror) == nil)
            host.relay.handle(event)
            #expect(host.store.sessions.isEmpty)
        }
    }

    /// A session id is looked for in an index the same account wrote, which
    /// can nearly match it at every turn.
    @Test(.timeLimit(.minutes(1))) func aSessionIDIsNotSearchedForAtAnyLength() async throws {
        let host = try host()
        let dir = try #require(host.mirror.local("/home/a")).appendingPathComponent(".kimi-code")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(String(repeating: "session_", count: ClaudeCodeMonitor.maxTailBytes / 8 - 1).utf8)
            .write(to: dir.appendingPathComponent("session_index.jsonl"))
        let raw = String(repeating: "session_", count: HookServer.maxBodyBytes / 8 - 64) + "x"
        let event = relayed("{\"session_id\":\"\(raw)\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}")
        let attribution = await RemoteHookRelay.attribute(event, mirror: host.mirror)
        #expect(attribution?.tool == nil)
        host.relay.handle(event, attribution: attribution)
        #expect(host.store.sessions.isEmpty)
    }

    /// A request the helper is holding is let go when it cannot be read, so
    /// its agent shows its own prompt rather than waiting out the hold. One
    /// it has already answered gets no reply.
    @Test func aRelayedRequestThatIsNotReadIsLetGo() async throws {
        let host = try host()
        for body in [permission(UUID(), nested(300)), permission(UUID(), "{\"\(Marks.escaped.run(500))\":1}")] {
            host.relay.handle(relayed(body, held: false))
            host.relay.handle(relayed(body))
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while host.replier.replies.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.replier.replies.map(\.rid) == ["r1", "r1"])
        #expect(host.replier.replies.allSatisfy { $0.body == .object([:]) })
        #expect(host.store.sessions.isEmpty)
    }

    /// A line of Grok's that is not read may be the very call it is asking
    /// about, so another call to the same tool must not pass for the only
    /// one. A line from before the last turn ended leaves no doubt, nor one
    /// before a call the prompt names. One after that call may be what a hook
    /// made of it, which is what would run.
    @Test func aGrokLineThatIsNotReadMayBeTheCallWaiting() {
        let shell = GrokUpdatesParser.shellTool
        let hidden = grokCall(nested(300), title: shell)
        let decoy = grokCall("{\"command\":\"ls\"}", id: "c2", title: shell)
        let stop = "{\"params\":{\"update\":{\"sessionUpdate\":\"hook_execution\",\"event_name\":\"stop\"}}}"
        func prompt(_ lines: [String], callID: String? = nil, fromStart: Bool = true) -> ApprovalPrompt {
            GrokUpdatesParser.pendingToolCall(
                tail: lines.joined(separator: "\n"), tool: shell, callID: callID, fromStart: fromStart).prompt
        }
        for unread in [hidden, "{\"params\":{\"upd", "\0\0\0" + decoy] {
            for fromStart in [true, false] {
                #expect(!prompt([stop, unread, decoy], fromStart: fromStart).offersApprove, "\(unread.prefix(20))")
                #expect(!prompt([stop, decoy, unread], fromStart: fromStart).offersApprove, "\(unread.prefix(20))")
                #expect(prompt([unread, stop, decoy], fromStart: fromStart) == "ls", "\(unread.prefix(20))")
            }
            #expect(prompt([unread, decoy], callID: "c2") == "ls")
            #expect(!prompt([decoy, unread], callID: "c2").offersApprove)
        }
        #expect(!prompt([hidden, decoy], callID: "c1").offersApprove)
    }

    // MARK: - Nothing honest is refused

    /// A seeded generator, so a failure can be run again.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Text as people and programs write it, some of it awkward: quotes and
    /// braces inside strings, stacked accents, emoji, other scripts.
    private static let pieces = [
        "a", "Z", "7", " ", "\"", "\\", "/", "{", "}", "[", "]", ":", ",", "\n", "\t", "\r", "\u{8}", "\u{C}", "\u{1F}",
        "\u{E9}", "e\u{301}", "a\u{302}\u{301}\u{323}", "\u{540D}\u{524D}", "\u{1F469}\u{200D}\u{1F680}", "\u{1D165}",
        "\u{2028}", "\u{FEFF}", "\u{0915}\u{094D}\u{0937}", "null", "\\u0041",
    ]

    private func text(_ rng: inout Seeded) -> String {
        (0..<Int.random(in: 0...6, using: &rng)).map { _ in Self.pieces.randomElement(using: &rng)! }.joined()
    }

    private func value(_ depth: Int, _ rng: inout Seeded) -> Any {
        switch Int.random(in: 0..<(depth > 0 ? 7 : 5), using: &rng) {
        case 0: return Int.random(in: -1_000...1_000, using: &rng)
        case 1: return Bool.random(using: &rng)
        case 2: return NSNull()
        case 5: return (0..<Int.random(in: 0...4, using: &rng)).map { _ in value(depth - 1, &rng) }
        case 6:
            return Dictionary((0..<Int.random(in: 0...4, using: &rng)).map { _ in (text(&rng), value(depth - 1, &rng)) },
                              uniquingKeysWith: { $1 })
        default: return text(&rng)
        }
    }

    /// `text` as a JSON string, each character spelled one of the ways JSON
    /// allows for it.
    private func spelled(_ text: String, _ rng: inout Seeded) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            let short: [Unicode.Scalar: String] = [
                "\"": "\\\"", "\\": "\\\\", "/": "\\/", "\u{8}": "\\b", "\u{C}": "\\f", "\n": "\\n", "\r": "\\r", "\t": "\\t",
            ]
            let long = scalar.utf16.map {
                String(format: Bool.random(using: &rng) ? "\\u%04x" : "\\u%04X", $0)
            }.joined()
            let mustEscape = scalar.value < 0x20 || scalar == "\"" || scalar == "\\"
            out += Int.random(in: 0..<4, using: &rng) == 0 ? long
                : (mustEscape || Bool.random(using: &rng) ? short[scalar] : nil)
                    ?? (mustEscape ? long : String(scalar))
        }
        return out
    }

    @Test func ordinaryJSONIsReadAsItEverWas() throws {
        var rng = Seeded(state: 20_261_223)
        for round in 0..<400 {
            let object = ["x": value(5, &rng), "y": value(3, &rng)]
            let options: JSONSerialization.WritingOptions = [[], .prettyPrinted, .withoutEscapingSlashes].randomElement(using: &rng)!
            let data = try JSONSerialization.data(withJSONObject: object, options: options)
            #expect(StrictJSONObject.parsed(data) as? NSDictionary == object as NSDictionary, "round \(round)")
        }
        #expect(StrictJSONObject.parsed(Data("[1,2".utf8)) == nil)
        #expect(StrictJSONObject.parsed(Data()) == nil)
        // The parser would read these, and the look taken first cannot.
        let utf16 = try #require("{\"a\":1}".data(using: .utf16LittleEndian))
        #expect(StrictJSONObject.parsed(utf16) == nil)
    }

    /// Two names are one exactly when the parser reads them so, however each
    /// is spelled.
    @Test func aNameIsComparedAsTheParserReadsIt() throws {
        var rng = Seeded(state: 7)
        var repeats = 0
        for round in 0..<600 {
            let one = text(&rng), other = Bool.random(using: &rng) ? one : text(&rng)
            guard one != "__proto__", other != "__proto__" else { continue }
            let written = "{\"n\":{\"\(spelled(one, &rng))\":1,\"\(spelled(other, &rng))\":2}}"
            let isRead = StrictJSONObject.parse(in: written, from: written.startIndex) != nil
            #expect(isRead == (one != other), "round \(round): \(written)")
            if one == other { repeats += 1 }
        }
        #expect(repeats > 100)
        for bad in ["\\x", "\\u12", "\\u12g4", "\\ud800", "\\udc00", "\\ud800\\u0041", "\\ud800x", "\\"] {
            let written = "{\"n\":{\"\(bad)\":1}}"
            #expect(StrictJSONObject.parse(in: written, from: written.startIndex) == nil, "\(bad)")
        }
    }
}
