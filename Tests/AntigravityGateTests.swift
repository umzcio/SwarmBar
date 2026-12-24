import Foundation
import SQLite3
import Testing
@testable import SwarmBar

/// Protobuf fields as agy writes them.
enum AgyProto {
    static func varint(_ value: Int) -> Data {
        var value = value, out = Data()
        repeat {
            out.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0))
            value >>= 7
        } while value > 0
        return out
    }

    static func field(_ number: Int, _ value: Int) -> Data { varint(number << 3) + varint(value) }

    static func field(_ number: Int, _ bytes: Data) -> Data { varint(number << 3 | 2) + varint(bytes.count) + bytes }

    static func field(_ number: Int, _ text: String) -> Data { field(number, Data(text.utf8)) }

    /// A request for permission: `action` on `target`, and what else agy
    /// says of it.
    static func permission(_ action: String, _ target: String, _ more: Data = Data()) -> Data {
        field(21, field(1, field(1, action) + field(2, target)) + more)
    }

    /// The states a step was in, and since when.
    static func changes(_ changes: [(status: Int, at: Date)]) -> Data {
        changes.map { change in
            let seconds = Int(change.at.timeIntervalSince1970.rounded(.down))
            let nanoseconds = Int((change.at.timeIntervalSince1970 - Double(seconds)) * 1e9)
            return field(1, field(1, change.status) + field(2, field(1, seconds) + field(2, nanoseconds)))
        }.reduce(Data(), +)
    }

    typealias Question = (text: String, options: [String], isMulti: Bool)

    static func questions(_ questions: [Question]) -> Data {
        field(22, questions.map { question in
            field(1, field(1, question.text) + question.options.enumerated().map { index, option in
                field(2, field(1, "\(index)") + field(2, option))
            }.reduce(Data(), +) + (question.isMulti ? field(3, 1) : Data()))
        }.reduce(Data(), +))
    }
}

/// One step of a conversation, as agy 1.6 keeps it.
struct AgyStep {
    /// WAITING, unless a test says otherwise. Nil is no state at all.
    var status: Int? = 9
    /// The call it holds, if any.
    var tool: String?
    var arguments = "{}"
    /// What it asks: field 56 of the payload, which agy sets with WAITING.
    var asks: Data?
    /// Since when it is in this state, where agy's list of them says so.
    var since: Date?

    static let command = AgyStep(
        tool: "run_command", arguments: #"{"CommandLine":"make test","Cwd":"/work/p"}"#,
        asks: AgyProto.permission("command", "make test"))
    static let commandShown = ApprovalPrompt("run_command make test\nCwd: /work/p")

    func at(_ status: Int?) -> AgyStep {
        var step = self
        step.status = status
        return step
    }

    func asking(_ asks: Data?) -> AgyStep {
        var step = self
        step.asks = asks
        return step
    }

    func since(_ since: Date?) -> AgyStep {
        var step = self
        step.since = since
        return step
    }

    /// When it was made, then the call, then its states.
    var metadata: Data {
        AgyProto.field(1, AgyProto.field(1, 1_790_000_000))
            + (tool.map { AgyProto.field(4, agyCall($0, arguments)) } ?? Data())
            + (since.map {
                AgyProto.field(26, AgyProto.changes([(1, $0 - 60), (2, $0 - 30), (status ?? 0, $0)]))
            } ?? Data())
    }

    var payload: Data {
        AgyProto.field(1, 132) + AgyProto.field(4, status ?? 0) + AgyProto.field(5, metadata)
            + (asks.map { AgyProto.field(56, $0) } ?? Data()) + AgyProto.field(159, AgyProto.field(1, 132))
    }
}

/// A live conversation on disk, read as this Mac's and as a host's.
struct AgyConversation {
    static let id = "c1"
    static let host = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!

    var steps: [AgyStep]
    /// Other conversations held open, by their process.
    var others: [(id: String, pid: Int)] = []
    /// Run on the database once it holds the steps.
    var sql = ""
    /// The process's screen, as a host's helper captured it.
    var screen: String?
    /// When it is looked at: by this Mac's clock, and by the host's.
    var now = Date.now
    var hostNow: Date?

    /// What becomes of it: its row, and what waits in it when the row is
    /// answered.
    struct Seen: CustomStringConvertible {
        var row: SessionStatus?
        var press: WaitingCall?
        var hostRow: SessionStatus?
        var hostPress: WaitingCall?

        var description: String { "row \(String(describing: row)), press \(String(describing: press)), on a host \(String(describing: hostRow)), press \(String(describing: hostPress))" }

        /// The row says `status`, here and on a host, and nothing waits.
        func says(_ status: SessionStatus) -> Bool {
            row == status && hostRow == status && press == nil && hostPress == nil
        }

        /// It asks for approval of `prompt`, held to `asked` at the press.
        func asks(_ prompt: ApprovalPrompt, _ asked: AgyPromptScreen.Request?) -> Bool {
            let call = WaitingCall(prompt: prompt, asked: asked.map(WaitingCall.Asked.antigravity))
            return row == .waitingApproval(command: prompt) && hostRow == row && press == call && hostPress == call
        }

        /// It asks, and nobody can tell what: for `reason`.
        func withholds(_ reason: String) -> Bool {
            guard case .waitingApproval(let prompt)? = row else { return false }
            return prompt.fidelity == .unreadable(reason: reason) && asks(prompt, nil)
        }
    }

    func read(budget: SQLiteSnapshot.Budget = SQLiteSnapshot.Budget(seconds: 600)) throws -> Seen {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("agy-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let held = [(id: Self.id, pid: 7)] + others
        func processes(home: String) -> [RemoteProcessRecord] {
            Set(held.map(\.pid)).sorted().map { pid in
                RemoteProcessRecord(
                    pid: pid, ppid: 1, user: "a", comm: "agy", args: "agy", cwd: "/work/p", tty: "pts/1", pane: nil,
                    open: held.filter { $0.pid == pid }.map { "\(home)/.gemini/antigravity-cli/presence/\($0.id).lock" },
                    openFailed: false, screen: screen)
            }
        }
        let session = StableID.uuid(for: Self.id)

        let here = base.appendingPathComponent("here")
        let home = AntigravityReader.defaultHome(userHome: here)
        let database = AntigravityConversation.conversationPath(home: home, conversationID: Self.id)
        try write(to: database)
        let facts = RemoteProcessFacts(processes: processes(home: ""), failed: false, mirror: RemoteMirror(root: here))
        var context = DiscoveryContext(home: here, processes: facts, locate: { URL(fileURLWithPath: $0) })
        context.budget = budget
        let row = AntigravityMonitor.discover(now: now, context: context).first { $0.id == session }?.status

        let mirror = RemoteMirror(root: base.appendingPathComponent("host"))
        let data = try Data(contentsOf: database)
        let snapshot = RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "example-host", system: "Linux",
            now: (hostNow ?? now).timeIntervalSince1970,
            homes: [RemoteHome(path: "/home/a", user: "a"), RemoteHome(path: "/home/b", user: "b")],
            files: [RemoteFileRecord(
                path: "/home/a/.gemini/antigravity-cli/conversations/\(Self.id).db", size: data.count,
                mtime: Date.now.timeIntervalSince1970, created: nil, reset: true, chunks: [RemoteChunk(offset: 0, data: data)])],
            dirs: [], omitted: [], warnings: [], processes: processes(home: "/home/a"), processesFailed: false)
        try mirror.apply(snapshot)
        let onHost = RemoteIdentity.sessionID(hostID: Self.host, home: "/home/a", localID: session)
        let found = RemoteDiscovery.discover(
            snapshot: snapshot, mirror: mirror, hostID: Self.host, hostName: "example-host", now: now,
            budgetPerHome: { budget })
        return Seen(
            row: row,
            press: AntigravityAnswerCheck.waiting(sessionID: session, home: home, processes: facts),
            hostRow: found.sessions[.antigravity]?.first { $0.id == onHost }?.status,
            hostPress: AntigravityAnswerCheck.remoteWaiting(
                sessionID: onHost, hostID: Self.host, homes: ["/home/b", "/home/a"], mirror: mirror))
    }

    /// The database, with the columns agy 1.6 gives a step.
    func write(to path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        try #require(sqlite3_open(path.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) throws {
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
        }
        try run("""
            CREATE TABLE steps(idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, has_subtrajectory INTEGER,
              metadata BLOB, error_details BLOB, permissions BLOB, task_details BLOB, render_info BLOB, step_payload BLOB,
              step_format INTEGER);
            """)
        for step in steps {
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(
                db, "INSERT INTO steps(step_type, status, metadata, step_payload) VALUES (132, ?, ?, ?)", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            if let status = step.status { sqlite3_bind_int64(statement, 1, Int64(status)) }
            for (column, blob) in [(2, step.metadata), (3, step.payload)] {
                blob.withUnsafeBytes { bytes in
                    _ = sqlite3_bind_blob(statement, Int32(column), bytes.baseAddress, Int32(bytes.count), SQLiteSnapshot.transient)
                }
            }
            try #require(sqlite3_step(statement) == SQLITE_DONE)
        }
        if !sql.isEmpty { try run(sql) }
    }
}

/// What agy has waiting for a person, which its database says outright: a
/// step's state is one of its own numbers, and what a waiting step asks is
/// in its payload.
@MainActor
struct AntigravityGateTests {
    private typealias Proto = AgyProto
    private static let asked = AgyPromptScreen.Request.command("make test")
    /// What the row falls back to with no transcript to go by.
    private static let atWork = SessionStatus.working(activity: "Working…")

    private func seen(_ steps: AgyStep...) throws -> AgyConversation.Seen { try AgyConversation(steps: steps).read() }

    // MARK: - The state of a step

    /// Every state but DONE once counted as a call that might be waiting,
    /// and a screen was asked whether it was. So a step that failed or was
    /// cancelled, and the ones agy clears out of a long conversation, left
    /// it at "Running tool" for good.
    @Test func aStepWaitsOrGoesOnOrIsOver() throws {
        #expect(try seen(.command).asks(AgyStep.commandShown, Self.asked))
        // PENDING, RUNNING, GENERATING and QUEUED.
        for status in [1, 2, 8, 11] {
            #expect(try seen(.command.at(status)).says(.runningTool(activity: "Run command")), "\(status)")
        }
        // DONE, INVALID, CLEARED, CANCELED, ERROR, HALTED and INTERRUPTED.
        for status in [3, 4, 5, 6, 7, 10, 12] {
            #expect(try seen(.command.at(status)).says(Self.atWork), "\(status)")
        }
        // A state nobody knows may be one that waits, and alerts nobody.
        for status in [nil, 0, 13, 900] {
            #expect(try seen(.command.at(status)).says(.runningTool(activity: "Run command")), "\(status ?? -1)")
        }
        // A step at work on something that is no call, such as an answer.
        #expect(try seen(AgyStep(status: 8)).says(Self.atWork))
    }

    /// agy has every call that needs permission wait, and then answers some
    /// by itself, all within some milliseconds: file writes in one mode,
    /// everything in another. A look that fell in between raised an alert for
    /// something nobody was asked. agy's list of a step's states says since
    /// when it waits.
    @Test func aWaitThatHasOnlyBegunAsksNobody() throws {
        let now = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded()), running = SessionStatus.runningTool(activity: "Run command")
        func seen(_ step: AgyStep, hostNow: Date? = nil) throws -> AgyConversation.Seen {
            try AgyConversation(steps: [step], now: now, hostNow: hostNow).read()
        }
        // Ahead of the look is after it began.
        for waited in [0.001, 0.02, 0.4, -3] {
            let seen = try seen(.command.since(now - waited))
            #expect(seen.row == running && seen.hostRow == running, "\(waited) \(seen)")
            // What a row that asked is answered with is read whenever it began.
            #expect(seen.press?.prompt == AgyStep.commandShown && seen.hostPress == seen.press, "\(waited) \(seen)")
        }
        // A person takes longer, and a time that cannot be says nothing.
        for waited in [0.6, 5, 100_000, -120] {
            #expect(try seen(.command.since(now - waited)).asks(AgyStep.commandShown, Self.asked), "\(waited)")
        }
        // A question is asked of nobody else, but waits the same way.
        let question = AgyStep(tool: "ask_question", arguments: #"{"questions":[{"question":"Which one?","options":["a","b"]}]}"#)
        #expect(try seen(question.since(now - 5)).row == .waitingInput(prompt: "Which one?"))
        // Beside one that waits for a person nothing is hidden.
        let both = AgyConversation(steps: [.command.since(now - 60), .command.since(now - 0.01)], now: now)
        #expect(try both.read().withholds(AntigravityConversation.severalReason))

        // A host's steps are timed by its own clock.
        for ahead in [3600.0, -3600] {
            let hostNow = now + ahead
            #expect(try seen(.command.since(hostNow - 0.02), hostNow: hostNow).hostRow == running, "\(ahead)")
            #expect(try seen(.command.since(hostNow - 5), hostNow: hostNow).hostRow == .waitingApproval(command: AgyStep.commandShown), "\(ahead)")
        }
    }

    /// The same through the store: a write that agy allows itself raises no
    /// alert, and one that a person is asked about raises one.
    @Test func aCallAgyAnswersItselfRaisesNoAlert() throws {
        let write = AgyStep(tool: "write_file", arguments: #"{"Path":"/work/p/a","Content":"hi"}"#)
        func alerts(_ steps: [(status: Int, waited: TimeInterval)]) throws -> Int {
            let store = SessionStore(defaults: TestPreferences())
            var alerts = 0
            store.attentionAlertHandler = { _ in alerts += 1 }
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("agy-alert-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: home) }
            // The step before it, whose time is the row's.
            let last = #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"\#(ISO8601DateFormatter().string(from: .now))"}"#
            for (index, step) in steps.enumerated() {
                let now = Date.now.addingTimeInterval(Double(5 * index))
                let database = AntigravityConversation.conversationPath(home: home, conversationID: AgyConversation.id)
                try? FileManager.default.removeItem(at: database)
                try AgyConversation(steps: [write.at(step.status).since(now - step.waited)]).write(to: database)
                store.sync(tool: .antigravity, sessions: AntigravityMonitor.discover(
                    home: home, live: [AgyConversation.id: 7], transcript: { _ in last }, cwd: { _ in "/work/p" }, now: now))
            }
            return alerts
        }
        #expect(try alerts([(2, 1), (9, 0.004), (2, 0.01), (3, 4)]) == 0)
        #expect(try alerts([(2, 1), (9, 0.3), (9, 5.3), (9, 10.3), (3, 1)]) == 1)
    }

    /// A row is as old as what was last written of it. A host lists the
    /// transcript for some hours only, and a session's first prompt is on
    /// record without its id, and then the row's time was that of the look:
    /// every one raised the alert for the same gate again.
    @Test func aGateLeftOvernightAlertsOnce() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agy-night-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try AgyConversation(steps: [.command.since(.now - 60)])
            .write(to: AntigravityConversation.conversationPath(home: home, conversationID: AgyConversation.id))
        let store = SessionStore(defaults: TestPreferences())
        var alerts = 0
        store.attentionAlertHandler = { _ in alerts += 1 }
        for poll in 0..<4 {
            store.sync(tool: .antigravity, sessions: AntigravityMonitor.discover(
                home: home, live: [AgyConversation.id: 7], transcript: { _ in nil }, cwd: { _ in "/work/p" },
                now: .now + Double(10 * poll)))
        }
        #expect(store.sessions.map(\.status) == [.waitingApproval(command: AgyStep.commandShown)] && alerts == 1)
    }

    /// Only what may be waiting too makes it unclear which call the gate is
    /// for. A file read beside it that goes on, or failed, does not.
    @Test func onlyWhatMayWaitTooPutsTheGateInDoubt() throws {
        let other = AgyStep(tool: "read_file", arguments: #"{"Path":"/work/p/a"}"#)
        for status in [1, 2, 8, 11, 3, 4, 5, 6, 7, 10, 12] {
            #expect(try seen(other.at(status), .command).asks(AgyStep.commandShown, Self.asked), "\(status)")
            #expect(try seen(.command, other.at(status)).asks(AgyStep.commandShown, Self.asked), "\(status)")
        }
        for status in [nil, 0, 13] {
            #expect(try seen(.command, other.at(status)).withholds(AntigravityConversation.severalReason), "\(status ?? -1)")
        }
        // Whatever the second one holds, it waits for somebody.
        for second in [other, AgyStep(), .command] {
            #expect(try seen(.command, second).withholds(AntigravityConversation.severalReason), "\(second)")
            #expect(try seen(second, .command).withholds(AntigravityConversation.severalReason), "\(second)")
        }
    }

    /// A step that waits is asking, though SwarmBar cannot read what.
    @Test func aWaitingStepThatCannotBeReadStillAsks() throws {
        let command = AgyStep.command
        for step in [AgyStep(), AgyStep(tool: "run_command", arguments: #"{"CommandLine":"ls""#)] {
            #expect(try seen(step).withholds(AntigravityConversation.unreadableReason), "\(step)")
        }
        let cap = AntigravityConversation.maxMetadataBytes
        let content = String(repeating: "x", count: cap)
        let long = AgyStep(tool: "write_file", arguments: "{\"Path\":\"/work/p/a\",\"Content\":\"\(content)\"}")
        #expect(try seen(long).withholds(AntigravityConversation.unreadableReason))
        // One like it that is still going is only that.
        #expect(try seen(command, long.at(2)).asks(AgyStep.commandShown, Self.asked))
        #expect(try seen(long.at(2)).says(.runningTool(activity: "Tool call")))
        // So is a payload that is too long to look for the request in.
        let padded = AgyConversation(
            steps: [command], sql: "UPDATE steps SET step_payload = CAST(step_payload || zeroblob(\(2 * cap)) AS BLOB)")
        #expect(try padded.read().withholds(AntigravityConversation.unreadableReason))
    }

    /// More steps than a statement hands over, or one too large to look
    /// through for a subagent, may hide what decides. Neither passes for
    /// nothing there.
    @Test func whatIsLeftUnreadMayBeWaiting() throws {
        func look(_ step: AgyStep, _ sql: String) throws -> SQLiteSnapshot.Outcome<AntigravityConversation.State?> {
            let database = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)/c1.db")
            defer { try? FileManager.default.removeItem(at: database.deletingLastPathComponent()) }
            try AgyConversation(steps: [step], sql: sql).write(to: database)
            return AntigravityConversation.look(dbPath: database.path, budget: SQLiteSnapshot.Budget(seconds: 600))
        }
        func reason(_ outcome: SQLiteSnapshot.Outcome<AntigravityConversation.State?>) -> ApprovalPrompt.Fidelity? {
            guard case .asking(let pending)? = outcome.value ?? nil else { return nil }
            return pending.prompt.fidelity
        }
        func more(_ status: Int) -> String {
            """
            WITH RECURSIVE n(i) AS (SELECT 100 UNION ALL SELECT i + 1 FROM n WHERE i < \(100 + SQLiteSnapshot.maxRows))
              INSERT INTO steps(idx, status) SELECT i, \(status) FROM n;
            """
        }
        #expect(reason(try look(.command, more(3))) == .exact)
        #expect(reason(try look(.command, more(2))) == .unreadable(reason: AntigravityConversation.severalReason))
        // With none seen to wait there is no alert either.
        guard case .overBudget = try look(.command.at(2), more(2)) else {
            Issue.record("steps left unread passed for none waiting")
            return
        }
        func huge(_ column: String) -> String {
            "INSERT INTO steps(idx, status, \(column)) VALUES (100, 3, zeroblob(\(SQLiteSnapshot.maxValueBytes + 1)))"
        }
        #expect(reason(try look(.command, huge("metadata"))) == .unreadable(reason: AntigravityConversation.subagentReason))
        #expect(reason(try look(.command, huge("step_payload"))) == .exact)
    }

    /// The terminal once said whether a call was at its gate, and the helper
    /// of a host still captures it for that. It is not asked any more: agy's
    /// own database knows, and what a screen shows the model can write.
    @Test func whatTheScreenShowsDecidesNothing() throws {
        let gate = "Allow this?\n> 1. Yes, allow\n  2. No, deny\n\n  ↑/↓ Navigate · enter Select"
        for screen in [gate, "", nil] {
            #expect(try AgyConversation(steps: [.command.at(2)], screen: screen).read()
                .says(.runningTool(activity: "Run command")))
            #expect(try AgyConversation(steps: [.command], screen: screen).read().asks(AgyStep.commandShown, Self.asked))
        }
    }

    // MARK: - What it asks

    /// What agy's gate must draw for each tool, and what agy itself writes
    /// down that it asks. A gate that does not draw all of a call is known by
    /// the tool's name only, and no key answers it.
    @Test func theRequestAgyRecordsIsTheCalls() throws {
        let edits = #"{"Path":"/work/p/a","Target":"x","Replacement":"y"}"#
        let calls: [(tool: String, arguments: String, action: String, target: String, asked: AgyPromptScreen.Request)] = [
            ("run_command", #"{"CommandLine":"make\ttest \u00e9"}"#, "command", "make\ttest \u{E9}", .command("make\ttest \u{E9}")),
            ("read_file", #"{"Path":"/work/p/a"}"#, "read_file", "/work/p/a", .fileRead(path: "/work/p/a")),
            ("view_file", #"{"AbsolutePath":"/work/p/a","StartLine":1}"#, "read_file", "/work/p/a", .fileRead(path: "/work/p/a")),
            ("list_dir", #"{"DirectoryPath":"/work"}"#, "read_file", "/work", .fileRead(path: "/work")),
            ("write_file", #"{"Path":"/work/p/a","Content":"hi\n"}"#, "write_file", "/work/p/a", .create(path: "/work/p/a", content: "hi\n")),
            ("write_to_file", #"{"TargetFile":"/work/p/a","CodeContent":"hi"}"#, "write_file", "/work/p/a", .create(path: "/work/p/a", content: "hi")),
            ("edit_file", edits, "write_file", "/work/p/a", .other("edit_file")),
            // agy asks for the site, not for the page.
            ("read_url_content", #"{"Url":"https://Docs.Example.com/a?b#c"}"#, "read_url", "docs.example.com", .url("https://Docs.Example.com/a?b#c")),
            ("search_web", #"{"query":"swift"}"#, "custom", "tool:search_web", .other("search_web")),
            ("mcp_my-shell_run.it", #"{"Script":"ls"}"#, "mcp", "my-shell/run.it", .other("mcp_my-shell_run.it")),
            // Its command under a name agy may or may not take for it.
            ("run_command", #"{"commandline":"ls"}"#, "command", "ls", .command("ls")),
        ]
        for call in calls {
            let step = AgyStep(tool: call.tool, arguments: call.arguments)
            // A payload that says nothing of it leaves the call by itself.
            for asks in [nil, Proto.permission(call.action, call.target)] {
                let seen = try seen(step.asking(asks))
                guard case .waitingApproval(let prompt)? = seen.row else { Issue.record("\(call) \(seen)"); continue }
                #expect(prompt.text.hasPrefix(call.tool) && seen.asks(prompt, call.asked), "\(call) \(seen)")
            }
            for asks in [Proto.permission(call.action, call.target + "x"), Proto.permission("execute_url", call.target)] {
                #expect(try seen(step.asking(asks)).withholds(AntigravityConversation.mismatchReason), "\(call)")
            }
        }
    }

    /// What Approve would allow is this call and nothing more. agy's record
    /// can say that one answer covers a whole task, or gives no way to allow
    /// a thing just once, and a kind of request nobody has seen may do
    /// anything.
    @Test func aRequestForMoreThanTheCallIsNotAnswered() throws {
        func asks(_ more: Data) -> Data { Proto.permission("command", "make test", more) }
        // Its reason, what an answer for good would allow, the shell, and
        // which answers there are, "once" among them.
        let harmless = Proto.field(4, "outside workspace") + Proto.field(2, "make") + Proto.field(3, 1) + Proto.field(5, "Run")
            + Proto.field(6, Proto.field(1, 2)) + Proto.field(7, "zsh") + Proto.field(8, Data([1, 2])) + Proto.field(9, 1)
        #expect(try seen(.command.asking(asks(harmless))).asks(AgyStep.commandShown, Self.asked))
        let others: [Data] = [
            asks(Proto.field(8, Data([2]))), asks(Proto.field(10, 1)), asks(Proto.field(11, "w")),
            asks(Proto.field(12, "d")), asks(Proto.field(13, "l")), asks(Proto.field(14, "new")),
            // Another kind, two at once, none, and one that is cut short.
            Proto.field(3, Proto.field(1, "make test")), asks(Data()) + asks(Data()), Data(), asks(Data()).dropLast(),
            Proto.field(21, Data()), Proto.field(21, Proto.field(1, Proto.field(1, "command"))),
            asks(Proto.field(1, Proto.field(1, "command") + Proto.field(2, "make test"))), asks(Data([0x0B])),
        ]
        for (index, asks) in others.enumerated() {
            #expect(try seen(.command.asking(asks)).withholds(AntigravityConversation.mismatchReason), "\(index)")
        }
        // A second request beside the first, and a payload that ends early.
        for sql in ["step_payload || x'C20300'", "step_payload || x'0A7F00'", "substr(step_payload, 1, octet_length(step_payload) - 1)"] {
            let conversation = AgyConversation(steps: [.command], sql: "UPDATE steps SET step_payload = CAST(\(sql) AS BLOB)")
            #expect(try conversation.read().withholds(AntigravityConversation.mismatchReason), "\(sql)")
        }
    }

    /// A question is answered here when it is the only one asked, takes one
    /// of its options, and those include Approve and Deny.
    @Test func onlyOneQuestionWithOneAnswerIsAnswered() throws {
        func step(_ questions: [Proto.Question], asks: [Proto.Question]? = nil) -> AgyStep {
            let written = questions.map { question -> [String: Any] in
                ["question": question.text, "options": question.options, "is_multi_select": question.isMulti]
            }
            let arguments = String(decoding: try! JSONSerialization.data(withJSONObject: ["questions": written]), as: UTF8.self)
            return AgyStep(tool: "ask_question", arguments: arguments, asks: Proto.questions(asks ?? questions))
        }
        let ship: Proto.Question = ("Ship it?", ["Approve", "Deny"], false)
        #expect(try seen(step([ship])).asks("Ship it?", .question(text: "Ship it?", options: ["Approve", "Deny"])))
        #expect(try seen(step([ship]).asking(nil)).asks("Ship it?", .question(text: "Ship it?", options: ["Approve", "Deny"])))

        // Answered in words, or in the terminal: the row asks and has no
        // Approve, and no press goes ahead.
        let several: [[Proto.Question]] = [
            [ship, ("Delete the rest?", ["Approve", "Deny"], false)], [("Ship it?", ["Approve", "Deny"], true)],
            [("Ship it?", ["Today", "Tomorrow"], false)],
        ]
        for questions in several {
            let seen = try seen(step(questions))
            #expect(seen.row == .waitingInput(prompt: "Ship it?") && seen.hostRow == seen.row, "\(seen)")
            #expect(seen.press == WaitingCall(prompt: "Ship it?") && seen.hostPress == seen.press, "\(seen)")
        }
        // Names are matched whatever their case, in a question too.
        let hidden = #"{"questions":[{"question":"Ship it?","options":["Approve","Deny"],"Is_Multi_Select":true}]}"#
        #expect(try seen(AgyStep(tool: "ask_question", arguments: hidden)).row == .waitingInput(prompt: "Ship it?"))

        // What agy says it asks is something else.
        let others: [[Proto.Question]] = [
            [("Delete it?", ["Approve", "Deny"], false)], [("Ship it?", ["Deny", "Approve"], false)],
            [("Ship it?", ["Approve"], false)], [("Ship it?", ["Approve", "Deny", "Later"], false)],
            [("Ship it?", ["Approve", "Deny"], true)], [ship, ship], [],
        ]
        for asks in others {
            #expect(try seen(step([ship], asks: asks)).withholds(AntigravityConversation.mismatchReason), "\(asks)")
        }
        #expect(try seen(step([ship]).asking(Proto.permission("command", "Ship it?")))
            .withholds(AntigravityConversation.mismatchReason))
    }

    // MARK: - Whose prompt is on the screen

    /// A subagent's prompt is drawn in the terminal of the conversation that
    /// started it, in the place its own gate leaves, and its database is
    /// nowhere listed. So a conversation that ever started one offers no
    /// Approve, whether that step is over or not.
    @Test func aConversationWithASubagentOffersNoApprove() throws {
        for tool in ["invoke_subagent", "browser_subagent", "run_workflow", "swarm"] {
            for status in [2, 3, 5] {
                let started = AgyStep(status: status, tool: tool, arguments: #"{"Prompt":"look around"}"#)
                #expect(try seen(started, .command).withholds(AntigravityConversation.subagentReason), "\(tool) \(status)")
            }
        }
        let started = AgyStep(status: 3, tool: "invoke_subagent")
        let question = #"{"questions":[{"question":"Ship it?","options":["Approve","Deny"]}]}"#
        #expect(try seen(started, AgyStep(tool: "ask_question", arguments: question))
            .withholds(AntigravityConversation.subagentReason))
        // A question answered in words stays one, and work is only work.
        let words = #"{"questions":[{"question":"Which one?","options":["a","b"]}]}"#
        #expect(try seen(started, AgyStep(tool: "ask_question", arguments: words)).row == .waitingInput(prompt: "Which one?"))
        #expect(try seen(started, .command.at(2)).says(.runningTool(activity: "Run command")))
        // Only a call starts one, not a word about it.
        let talk = #"{"CommandLine":"grep -r invoke_subagent /work/p"}"#
        let asks = Proto.permission("command", "grep -r invoke_subagent /work/p")
        #expect(try seen(AgyStep(status: 3, tool: "run_command", arguments: talk), AgyStep(tool: "run_command", arguments: talk, asks: asks))
            .asks("run_command grep -r invoke_subagent /work/p", .command("grep -r invoke_subagent /work/p")))
    }

    /// One process that holds two conversations shows one of them, and the
    /// lock does not say which.
    @Test func aProcessWithTwoConversationsAnswersForNeither() throws {
        func seen(_ step: AgyStep, _ others: [(String, Int)]) throws -> AgyConversation.Seen {
            try AgyConversation(steps: [step], others: others.map { (id: $0.0, pid: $0.1) }).read()
        }
        #expect(try seen(.command, [("c2", 7)]).withholds(AntigravityConversation.sharedReason))
        #expect(try seen(.command, [("c2", 8), ("c3", 8)]).asks(AgyStep.commandShown, Self.asked))
        #expect(try seen(.command.at(2), [("c2", 7)]).says(.runningTool(activity: "Run command")))
    }
}
