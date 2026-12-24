import Foundation
import SQLite3
import Testing
@testable import SwarmBar

/// One agy process, holding the presence lock of conversation `id`.
struct AgyHolds: ProcessFacts {
    let id: String

    func isAlive(_ pid: Int) -> Bool { false }
    func directoryCounts(processNames: [String]) -> [String: Int] { [:] }
    func directoryCounts(processName: String, orCommandPattern: String) -> [String: Int] { [:] }
    func codexPidsBySessionSuffix(sessionsRoot: String) -> [String: Int]? { [:] }
    func heldFiles(processName: String, inDirectory: String) -> [String: Int] { ["\(inDirectory)/\(id).lock": 7] }
    func cwd(pid: Int) -> String? { nil }
    func pid(processNames: [String], cwd: String) -> Int? { nil }
}

/// A waiting request, read from its tool's own record: what the row shows of
/// it, and what its server or its screen is held to.
struct WaitingCallTests {
    // MARK: - Codex

    private static let session = CodexOpenRolloutTests.session
    private static let id = UUID(uuidString: session)!

    /// A call of the session, in a turn that runs in `cwd`.
    private static func rollout(_ call: String, cwd: String? = "/work/app") -> [String] {
        let named = cwd.map { #""cwd":"\#($0)","# } ?? ""
        return [CodexLines.meta(id: session, session: session),
                CodexLines.line("event_msg", #"{"type":"task_started","turn_id":"t1"}"#),
                CodexLines.line("turn_context", "{\(named)\"approval_policy\":\"on-request\",\"approvals_reviewer\":\"user\"}"),
                call]
    }

    private static func plainCall(_ command: String, workdir: String? = nil) -> String {
        let named = workdir.map { #",\"workdir\":\"\#($0)\""# } ?? ""
        return CodexLines.line("response_item", #"{"type":"function_call","name":"exec_command","call_id":"call_1","arguments":"{\"cmd\":\"\#(command)\"\#(named),\"sandbox_permissions\":\"require_escalated\"}"}"#)
    }

    private static func codeModeCall(_ command: String) -> String {
        CodexLines.line("response_item", #"{"type":"custom_tool_call","name":"exec","call_id":"call_1","input":"text(await tools.exec_command({cmd:\"\#(command)\",sandbox_permissions:\"require_escalated\"}))"}"#)
    }

    /// What waits in a home whose one rollout holds `lines`, read as this
    /// Mac's and as a host's.
    private func waiting(_ lines: [String]) throws -> (here: WaitingCall?, onHost: WaitingCall?) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("waiting-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("here")
        try CodexOpenRolloutTests.write([.init(id: Self.session, lines: lines)], in: home)
        let mirror = RemoteMirror(root: root.appendingPathComponent("host"))
        try mirror.apply(Self.snapshot([Self.file(RemoteCodexRolloutTests.parentPath, lines)]))
        return (
            CodexAnswerCheck.waiting(sessionID: Self.id, home: home, processes: CodexHolders([])),
            Self.codexOnHost(mirror))
    }

    private static let host = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!

    private static func codexOnHost(_ mirror: RemoteMirror) -> WaitingCall? {
        CodexAnswerCheck.remoteWaiting(
            sessionID: RemoteIdentity.sessionID(hostID: host, home: "/home/a", localID: id), hostID: host,
            homes: ["/home/b", "/home/a"], mirror: mirror)
    }

    private static func snapshot(
        _ files: [RemoteFileRecord], omitted: [String] = [], processes: [RemoteProcessRecord] = [],
        failed: Bool = false, over: [String]? = nil
    ) -> RemoteSnapshot {
        RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "example-host", system: "Linux", now: 0,
            homes: [RemoteHome(path: "/home/a", user: "a"), RemoteHome(path: "/home/b", user: "b")], files: files,
            dirs: [], omitted: omitted.map { RemoteOmission(path: $0, reason: "ships later") }, warnings: [],
            processes: processes, processesFailed: failed, processesOver: over)
    }

    private static func file(_ path: String, _ data: Data, age: TimeInterval = 0) -> RemoteFileRecord {
        RemoteFileRecord(
            path: path, size: data.count, mtime: Date.now.timeIntervalSince1970 - age, created: nil, reset: true,
            chunks: [RemoteChunk(offset: 0, data: data)])
    }

    private static func file(_ path: String, _ lines: [String], age: TimeInterval = 0) -> RemoteFileRecord {
        file(path, Data((lines.joined(separator: "\n") + "\n").utf8), age: age)
    }

    private func request(_ call: WaitingCall?) -> CodexServer.Request? {
        guard case .codex(let request)? = call?.asked else { return nil }
        return request
    }

    /// The command comes without the line the row adds for the folder, and
    /// the folder is the turn's own, with the call's put to it.
    @Test func aCodexCallComesInItsOwnWords() throws {
        let (here, onHost) = try waiting(Self.rollout(Self.plainCall("make test", workdir: "sub/../lib")))
        for call in [here, onHost] {
            #expect(call?.prompt == ApprovalPrompt("make test\nworkdir: sub/../lib"))
            let request = try #require(self.request(call))
            #expect(request.command == "make test")
            #expect(request.directory == "/work/app/lib")
            #expect(request.callID == "call_1")
            #expect(UUID(uuidString: request.threadID) == Self.id)
        }
        #expect(request(here)?.codexHome.path.hasSuffix("/here/.codex") == true)
        #expect(request(onHost)?.codexHome.path == "/home/a/.codex")
    }

    /// A command can hold what its row spells out and no screen shows: a
    /// tab, a carriage return, an escape sequence, spaces at its end. What
    /// answers it is held to all of that, as Codex has it.
    @Test func aCodexCommandKeepsWhatNoScreenShows() throws {
        let written = #"printf a\\tb\\u001b[2K\\rls\\u200b  \\n"#, command = "printf a\tb\u{1B}[2K\rls\u{200B}  \n"
        for line in [Self.plainCall(written), Self.codeModeCall(written)] {
            let (here, onHost) = try waiting(Self.rollout(line))
            for call in [here, onHost] {
                #expect(call?.prompt == ApprovalPrompt(command))
                #expect(request(call).map { Array($0.command.utf8) } == Array(command.utf8))
            }
        }
    }

    /// In code mode Codex's server gives the command an id of its own, which
    /// the rollout never holds. The cell's would match nothing there.
    @Test func aCodeModeCallHasNoIdToMatch() throws {
        let call = try waiting(Self.rollout(Self.codeModeCall("make test"))).here
        #expect(call?.prompt == ApprovalPrompt("make test"))
        #expect(request(call)?.command == "make test")
        #expect(request(call)?.callID == nil)
    }

    /// Without the turn's own folder nothing says where the command would
    /// run, so the row shows it and nothing is answered for it.
    @Test func aCallWithNoFolderIsNotAnswered() throws {
        let call = try waiting(Self.rollout(Self.plainCall("make test"), cwd: nil)).here
        #expect(call?.prompt == ApprovalPrompt("make test"))
        #expect(call?.asked == nil)
        #expect(call?.isWhat(ApprovalPrompt("make test")) == false)
    }

    /// A host's request comes out of files and processes that one snapshot
    /// read together. A copy that one left as it was may be of the request
    /// before, and says nothing.
    @Test func aHostsRequestIsReadFromOneSnapshot() throws {
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("waiting-\(UUID().uuidString)"))
        defer { try? mirror.reset() }
        let path = RemoteCodexRolloutTests.parentPath, child = RemoteCodexRolloutTests.childPath
        let asked = Self.file(path, Self.rollout(Self.plainCall("make test")))
        #expect(Self.codexOnHost(mirror) == nil)
        try mirror.apply(Self.snapshot([asked]))
        #expect(request(Self.codexOnHost(mirror))?.command == "make test")
        try mirror.apply(Self.snapshot([], omitted: [path]))
        #expect(Self.codexOnHost(mirror) == nil)

        // Nor does one say anything whose processes were not listed.
        for unlisted in [Self.snapshot([asked], failed: true), Self.snapshot([asked], over: ["a"])] {
            try mirror.apply(unlisted)
            #expect(Self.codexOnHost(mirror) == nil)
        }
        try mirror.apply(Self.snapshot([asked], over: ["b"]))
        #expect(Self.codexOnHost(mirror)?.asked != nil)

        // An old thread of the session counts while the home's own Codex has
        // it open, whoever else does.
        let old = Self.file(child, CodexOpenRolloutTests.asking(), age: CodexMonitor.discoveryWindow + 60)
        for (user, answered) in [("a", false), ("b", true)] {
            try mirror.apply(Self.snapshot([asked, old], processes: [
                RemoteCodexRolloutTests.codex(40, open: [path]), RemoteCodexRolloutTests.codex(41, user: user, open: [child]),
            ]))
            let call = try #require(Self.codexOnHost(mirror))
            #expect((call.asked != nil) == answered && call.prompt.offersApprove == answered, "\(user)")
        }
    }

    @Test(arguments: [
        (nil, "/work/app", "/work/app"),
        ("", "/work/app", "/work/app"),
        ("lib", "/work/app", "/work/app/lib"),
        ("./lib//x/", "/work/app", "/work/app/lib/x"),
        ("../../..", "/work/app", "/"),
        ("/private/tmp/x", "/work/app", "/private/tmp/x"),
        ("/private/tmp/../var", nil, "/private/var"),
        // Two spellings of one letter are two folders.
        ("e\u{301}", "/work", "/work/e\u{301}"),
        ("lib", nil, nil),
        ("lib", "work", nil),
        (nil, "work", nil),
    ] as [(String?, String?, String?)])
    func aFolderIsJoinedAsCodexJoinsIt(workdir: String?, cwd: String?, folder: String?) {
        #expect(CodexSessionParser.folder(workdir, in: cwd).map { Array($0.utf8) } == folder.map { Array($0.utf8) })
    }

    // MARK: - What it answers

    private static let codexScreen = """
    • I will build it now.

      Would you like to run the following command?

      $ make test

    › 1. Yes, proceed (y)
      2. No, and tell Codex what to do differently (esc)

      Press enter to confirm or esc to cancel
    """

    private static func codex(_ command: String) -> WaitingCall.Asked {
        .codex(.init(codexHome: URL(fileURLWithPath: "/home/a/.codex"), threadID: session, callID: nil,
                     command: command, directory: "/work/app"))
    }

    /// Each tool's screen is read against its own request, never the row's
    /// text, and a request the record could not give presses nothing.
    @Test func theScreenIsHeldToTheCall() throws {
        let shown = ApprovalPrompt("make test\nworkdir: lib")
        let call = WaitingCall(prompt: shown, asked: Self.codex("make test"))
        #expect(try call.answer(allow: true, screen: Self.codexScreen, columns: 80).get().keys == ["y"])
        #expect(try call.answer(allow: false, screen: Self.codexScreen, columns: 80).get().keys == ["ESC"])
        let others: [WaitingCall.Asked?] = [
            nil, Self.codex("make install"),
            .grok(tool: "run_terminal_command", arguments: #"{"command":"make test"}"#),
            .grok(tool: "run_terminal_command", arguments: "make test"),
            .antigravity(.command("make test")),
        ]
        for asked in others {
            let other = WaitingCall(prompt: shown, asked: asked)
            #expect(throws: PromptScreen.Refusal.self, "\(String(describing: asked))") {
                try other.answer(allow: true, screen: Self.codexScreen, columns: 80).get()
            }
        }
    }

    /// A request that no gate draws whole can never be told from another by
    /// its screen, and a row that offered Approve for one refused every click
    /// for as long as the agent waited. Its row shows it, and points to the
    /// terminal. Codex's server needs no screen, so its requests keep theirs.
    @Test func aRequestNoGateDrawsWholeIsForTheTerminal() throws {
        func offered(_ asked: WaitingCall.Asked) -> Bool { WaitingCall(prompt: "x", asked: asked).prompt.takesAnswerHere }
        #expect(offered(Self.codex("make test")) && offered(Self.codex("make\ttest")))
        #expect(offered(.grok(tool: "run_terminal_command", arguments: #"{"command":"ls","description":"List"}"#)))
        #expect(offered(.antigravity(.command("ls"))))
        for asked: WaitingCall.Asked in [
            .grok(tool: "write", arguments: #"{"file_path":"/work/a","content":"x"}"#),
            .grok(tool: "run_terminal_command", arguments: #"{"command":"ls","description":"List","cwd":"/"}"#),
            .grok(tool: "run_terminal_command", arguments: "ls"),
            // More than any screen holds is not even read.
            .grok(tool: "run_terminal_command",
                  arguments: #"{"command":"\#(String(repeating: "x", count: 1 << 17))","description":"x"}"#),
            .antigravity(.other("edit_file")), .antigravity(.command("ls\npwd")),
        ] {
            let call = WaitingCall(prompt: "x", asked: asked)
            #expect(!call.prompt.takesAnswerHere && call.prompt == "x" && call.asked == asked)
            let reason = try #require(call.prompt.terminalReason)
            #expect(DisplayText.line(reason) == reason && reason.hasSuffix(".") && !reason.contains("\u{2014}"))
        }
        // Read from a tool's own record, for the row as for the answer.
        let write = GrokUpdatesParser.pendingToolCall(
            tail: #"{"params":{"update":{"sessionUpdate":"tool_call","toolCallId":"c1","title":"write","rawInput":{"file_path":"/work/a","content":"x"}}}}"#,
            tool: "write", callID: "c1", fromStart: true).prompt
        #expect(write.isExact && !write.takesAnswerHere)
        let edit = try #require(AntigravityConversation.pending(inMetadata: step(
            "edit_file", #"{"Path":"/work/a","Target":"a","Replacement":"b"}"#)))
        #expect(edit.prompt.isExact && !edit.prompt.takesAnswerHere)
        let question = try #require(AntigravityConversation.pending(inMetadata: step(
            "ask_question", #"{"questions":[{"question":"Ship it?","options":["Approve","Deny"]}]}"#)))
        #expect(question.prompt.takesAnswerHere)
    }

    /// Only the request on the row that was clicked, and only one the row
    /// could show whole.
    @Test func onlyTheRowsRequestIsAnswered() {
        let call = WaitingCall(prompt: "make test", asked: Self.codex("make test"))
        #expect(call.isWhat("make test"))
        #expect(!call.isWhat("make install"))
        #expect(!WaitingCall(prompt: "make test").isWhat("make test"))
        let unread = WaitingCall.unreadable("SwarmBar cannot tell.")
        #expect(!unread.isWhat(unread.prompt))
        // The same words under another name are another request.
        let named = WaitingCall(prompt: "make test", asked: Self.codex("make test"), eventID: "call:1")
        #expect(named.isWhat("make test", eventID: "call:1") && named.isWhat("make test", eventID: nil))
        #expect(!named.isWhat("make test", eventID: "call:2"))
        #expect(call.isWhat("make test", eventID: "call:1"))
        #expect(named != WaitingCall(prompt: "make test", asked: Self.codex("make test"), eventID: "call:2"))
        #expect(!WaitingCall(prompt: unread.prompt, asked: Self.codex("make test")).isWhat(unread.prompt))
    }

    // MARK: - Grok and Antigravity

    private func grokCall(_ rawInput: String) -> String {
        #"{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"c1","title":"run_terminal_command","rawInput":\#(rawInput)}}}"#
    }

    @Test func aGrokCallKeepsItsArguments() throws {
        let call = GrokUpdatesParser.pendingToolCall(
            tail: grokCall(#"{"command":"make test","is_background":false,"timeout":1.5}"#),
            tool: "run_terminal_command", callID: "c1", fromStart: true)
        #expect(call.prompt.text.hasPrefix("make test\n"))
        guard case .grok(let tool, let arguments)? = call.asked else {
            Issue.record("no call was handed over")
            return
        }
        #expect(tool == "run_terminal_command")
        #expect(arguments == #"{"command":"make test","is_background":false,"timeout":1.5}"#)
        // One that cannot be read is no call at all. Nor is one with a number
        // that is read as minus infinity, which nothing can write again.
        for bad in [#""make test""#, #"{"command":"make test","\u00e9":1,"e\u0301":2}"#,
                    #"{"command":"make test","timeout":-1e400}"#, #"{"command":"make test","a":[{"b":-1e400}]}"#] {
            #expect(GrokUpdatesParser.pendingToolCall(
                tail: grokCall(bad), tool: "run_terminal_command", callID: "c1", fromStart: true).asked == nil)
        }
    }

    /// agy's metadata for one step: the framed call it holds.
    private func step(_ tool: String, _ arguments: String) -> Data {
        var length = arguments.utf8.count, varint: [UInt8] = []
        repeat {
            varint.append(UInt8(length & 0x7F) | (length > 0x7F ? 0x80 : 0))
            length >>= 7
        } while length > 0
        return Data([0x0A, 2]) + Data("c1".utf8) + Data([0x12, UInt8(tool.utf8.count)]) + Data(tool.utf8)
            + Data([0x1A] + varint) + Data(arguments.utf8)
    }

    @Test func anAntigravityStepKeepsWhatItsGateMustDraw() throws {
        let question = try #require(AntigravityConversation.pending(inMetadata: step(
            "ask_question", #"{"questions":[{"question":"Ship it?","options":["Approve","Deny"]}]}"#)))
        #expect(question.asked == .question(text: "Ship it?", options: ["Approve", "Deny"]))
        let gate = try #require(AntigravityConversation.pending(inMetadata: step("run_command", #"{"CommandLine":"ls"}"#)))
        #expect(gate.asked != nil)
        let unread = try #require(AntigravityConversation.pending(inMetadata: step("run_command", #"{"CommandLine":"ls""#)))
        #expect(unread.asked == nil)
    }

    /// What one waiting step of a conversation is answered as, read as this
    /// Mac's and as a host's.
    @Test func anAntigravityCallIsReadHereAndOnAHost() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("waiting-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror = RemoteMirror(root: root.appendingPathComponent("host"))
        let state = "/home/a/.gemini/antigravity-cli", id = "c1"
        let here = AntigravityReader.defaultHome(userHome: root.appendingPathComponent("here"))
        let database = AntigravityConversation.conversationPath(home: here, conversationID: id)
        try FileManager.default.createDirectory(
            at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        func agy(of user: String) -> RemoteProcessRecord {
            RemoteProcessRecord(
                pid: 7, ppid: 1, user: user, comm: "agy", args: "agy", cwd: "/work/app", tty: "", pane: nil,
                open: ["\(state)/presence/\(id).lock"], openFailed: false)
        }
        /// The step, the row's request (nil when it cannot be read), and
        /// whether it can be answered.
        let steps: [(Data, String?, Bool)] = [
            (step("run_command", #"{"CommandLine":"ls"}"#), "ls", true),
            (step("ask_question", #"{"questions":[{"question":"Ship it?","options":["Approve","Deny"]}]}"#), "Ship it?", true),
            (step("ask_question", #"{"questions":[{"question":"Which one?","options":["a.js","b.js"]}]}"#), "Which one?", false),
            (step("run_command", #"{"CommandLine":"ls""#), nil, false),
        ]
        for (metadata, text, answered) in steps {
            try? FileManager.default.removeItem(at: database)
            try Self.write(metadata, to: database)
            let session = StableID.uuid(for: id)
            let local = AntigravityAnswerCheck.waiting(sessionID: session, home: here, processes: AgyHolds(id: id))
            let listed = Self.file("\(state)/conversations/\(id).db", try Data(contentsOf: database))
            try mirror.apply(Self.snapshot([listed], processes: [agy(of: "a")]))
            func onHost() -> WaitingCall? {
                AntigravityAnswerCheck.remoteWaiting(
                    sessionID: RemoteIdentity.sessionID(hostID: Self.host, home: "/home/a", localID: session),
                    hostID: Self.host, homes: ["/home/b", "/home/a"], mirror: mirror)
            }
            for call in [local, onHost()] {
                #expect(call?.prompt.offersApprove == (text != nil))
                #expect(text.map { call?.prompt.text.contains($0) == true } ?? true)
                #expect((call?.asked != nil) == answered, "\(text ?? "unreadable")")
            }
            // The copy an omitted file leaves behind may be of an earlier
            // step, and another account's agy is not this home's.
            try mirror.apply(Self.snapshot([], omitted: [listed.path], processes: [agy(of: "a")]))
            #expect(onHost() == nil)
            try mirror.apply(Self.snapshot([listed], processes: [agy(of: "b")]))
            #expect(onHost() == nil)
        }
    }

    /// A conversation's database holding one waiting step.
    private static func write(_ metadata: Data, to path: URL) throws {
        var db: OpaquePointer?
        try #require(sqlite3_open(path.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER, status INTEGER, metadata BLOB);", nil, nil, nil) == SQLITE_OK)
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, "INSERT INTO steps VALUES (0, 9, ?)", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        metadata.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(raw.count), nil)
            #expect(sqlite3_step(statement) == SQLITE_DONE)
        }
    }
}
