import Foundation
import Network
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// Hook events relayed from a host by the helper. Every case here is one
/// where the wrong answer is silent: a Grok prompt held long enough to read
/// as consent, an Approve button that can no longer answer anything, or a
/// row that never stops asking.
@MainActor
struct RemoteHookRelayTests {
    private let hostID = UUID()
    private let home = "/home/u"

    /// A mirror under a temp dir, so the Grok and Kimi lookups read
    /// synthetic state and never a real home.
    private func makeMirror() throws -> RemoteMirror {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-hook-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return RemoteMirror(root: root)
    }

    private func origin(
        mirror: RemoteMirror, peer: [String] = ["curl", "bash", "claude"],
        approvalsOff: Set<AgentTool> = []
    ) -> RemoteHookOrigin {
        RemoteHookOrigin(
            hostID: hostID, hostName: "devbox", home: home,
            mirrorHome: mirror.local(home), peer: peer, approvalsOff: approvalsOff)
    }

    private func permissionBody(_ sessionID: String) -> [String: Any] {
        [
            "session_id": sessionID,
            "tool_name": "Bash",
            "tool_input": ["command": "git push"],
            "cwd": "/home/u/proj",
        ]
    }

    private func rowID(_ raw: String) -> UUID {
        RemoteIdentity.sessionID(
            hostID: hostID, home: home,
            localID: UUID(uuidString: raw) ?? StableID.uuid(for: raw))
    }

    private func decode(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? ["unparsed": true]
    }

    private func isEmptyAnswer(_ data: Data) -> Bool {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return object?.isEmpty == true
    }

    /// Suite defaults, never the real ones, and a local home under a temp
    /// dir, so the local path's Grok and Kimi lookups read nothing real.
    private func rig(remoteHold: Duration = .seconds(350)) -> (SessionStore, HookServer) {
        let store = SessionStore(defaults: TestPreferences())
        store.approveSettleInterval = 0
        let localHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-hook-local-\(UUID().uuidString)", isDirectory: true)
        let server = HookServer(store: store, remoteDecisionHold: remoteHold, localHome: localHome)
        store.approvalResponder = server
        // Nothing here may ever drive this Mac's terminal.
        store.localAnswerObserver = { _, _ in }
        return (store, server)
    }

    // MARK: - Held approvals

    @Test func claudePermissionIsHeldAndResolved() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []

        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: "work",
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }

        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        #expect(row.status == .waitingApproval(command: "git push"))
        #expect(row.host == "devbox")
        #expect(row.tool == .claudeCode)
        #expect(row.accountLabel == "work")
        // A remote path, kept as given rather than checked against this Mac.
        #expect(row.projectPath?.path == "/home/u/proj")
        #expect(answers.isEmpty)
        #expect(server.isHolding(sessionID: row.id))

        store.approve(row)
        #expect(answers.count == 1)
        let output = decode(answers[0])["hookSpecificOutput"] as? [String: Any]
        #expect(output?["hookEventName"] as? String == "PermissionRequest")
        #expect((output?["decision"] as? [String: Any])?["behavior"] as? String == "allow")
        #expect(!server.isHolding(sessionID: row.id))
    }

    @Test func denySendsTheDenyBehavior() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }

        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        store.deny(row)
        let output = decode(try #require(answers.first))["hookSpecificOutput"] as? [String: Any]
        #expect((output?["decision"] as? [String: Any])?["behavior"] as? String == "deny")
    }

    @Test func openCodePermissionIsHeldAndDenied() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        var answers: [Data] = []
        let body: [String: Any] = [
            "id": "per_1", "sessionID": "ses_abc", "permission": "bash",
            "patterns": ["ls -la"], "directory": "/home/u/web",
            "call": ["sessionID": "ses_abc", "tool": "bash", "input": ["command": "ls -la"]],
        ]
        server.handleRemote(
            event: "OpenCodePermission", body: body, accountLabel: nil,
            origin: origin(mirror: mirror, peer: []), rid: "r2", held: true) { json, _ in answers.append(json) }

        let id = RemoteIdentity.sessionID(
            hostID: hostID, home: home, localID: StableID.uuid(for: "ses_abc"))
        let row = try #require(store.sessions.first { $0.id == id })
        #expect(row.tool == .openCode)
        #expect(row.host == "devbox")
        #expect(answers.isEmpty)

        store.deny(row)
        #expect(decode(try #require(answers.first))["decision"] as? String == "deny")
    }

    /// An older plugin, or one that could not find the gated call, sends
    /// only the permission's patterns. The row cannot show what Approve
    /// would release, so the request is let go at once, failing open to
    /// OpenCode's own prompt, and the row offers the terminal.
    @Test func anOpenCodeRequestWithoutItsCallIsNotHeld() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        var answers: [Data] = []
        let body: [String: Any] = [
            "id": "per_1", "sessionID": "ses_abc", "permission": "bash",
            "patterns": ["echo hi"], "metadata": [String: String](), "directory": "/home/u/web",
        ]
        server.handleRemote(
            event: "OpenCodePermission", body: body, accountLabel: nil,
            origin: origin(mirror: mirror, peer: []), rid: "r3", held: true) { json, _ in answers.append(json) }

        let id = RemoteIdentity.sessionID(
            hostID: hostID, home: home, localID: StableID.uuid(for: "ses_abc"))
        #expect(!server.isHolding(sessionID: id))
        #expect(answers.count == 1)
        #expect(answers.first.map(isEmptyAnswer) == true)
        let row = try #require(store.sessions.first { $0.id == id })
        guard case .waitingApproval(let prompt) = row.status else {
            Issue.record("row is \(row.status)")
            return
        }
        #expect(!prompt.offersApprove)
    }

    /// A second held request for a session that is already holding one,
    /// too long to show and so not held itself, replaces the row. The
    /// first hold must end then, failing open to the agent's own prompt,
    /// or it waits out the whole hold with nothing on screen to answer it.
    @Test func anUnshowableRequestEndsTheHoldItReplaces() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var first: [Data] = []
        var second: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in first.append(json) }
        #expect(server.isHolding(sessionID: rowID(raw)))

        var huge = permissionBody(raw)
        huge["tool_input"] = ["command": String(repeating: "x", count: ApprovalPrompt.maxScalars + 1)]
        server.handleRemote(
            event: "PermissionRequest", body: huge, accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r2", held: true) { json, _ in second.append(json) }

        #expect(first.count == 1)
        #expect(first.first.map(isEmptyAnswer) == true)
        #expect(second.count == 1)
        #expect(second.first.map(isEmptyAnswer) == true)
        #expect(!server.isHolding(sessionID: rowID(raw)))
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        guard case .waitingApproval(let prompt) = row.status else {
            Issue.record("row is \(row.status)")
            return
        }
        #expect(!prompt.offersApprove)
    }

    @Test func anUnshowableOpenCodeRequestEndsTheHoldItReplaces() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        var first: [Data] = []
        var second: [Data] = []
        let body: [String: Any] = [
            "id": "per_1", "sessionID": "ses_abc", "permission": "bash",
            "patterns": ["ls -la"], "directory": "/home/u/web",
            "call": ["sessionID": "ses_abc", "tool": "bash", "input": ["command": "ls -la"]],
        ]
        server.handleRemote(
            event: "OpenCodePermission", body: body, accountLabel: nil,
            origin: origin(mirror: mirror, peer: []), rid: "r1", held: true) { json, _ in first.append(json) }
        let id = RemoteIdentity.sessionID(
            hostID: hostID, home: home, localID: StableID.uuid(for: "ses_abc"))
        #expect(server.isHolding(sessionID: id))

        var huge = body
        huge["id"] = "per_2"
        huge["call"] = ["sessionID": "ses_abc", "tool": "bash", "input": [
            "command": String(repeating: "x", count: ApprovalPrompt.maxScalars + 1)]]
        server.handleRemote(
            event: "OpenCodePermission", body: huge, accountLabel: nil,
            origin: origin(mirror: mirror, peer: []), rid: "r2", held: true) { json, _ in second.append(json) }

        #expect(first.count == 1)
        #expect(second.count == 1)
        #expect(!server.isHolding(sessionID: id))
        let row = try #require(store.sessions.first { $0.id == id })
        guard case .waitingApproval(let prompt) = row.status else {
            Issue.record("row is \(row.status)")
            return
        }
        #expect(!prompt.offersApprove)
    }

    /// OpenCode says when a request was answered, wherever that was. The row
    /// stops asking then, as it does for the other tools, and not only once
    /// a poll comes round.
    @Test func anOpenCodeRequestAnsweredElsewhereStopsAsking() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        var answers: [Data] = []
        let body: [String: Any] = [
            "id": "per_1", "sessionID": "ses_abc", "permission": "bash", "directory": "/home/u/web",
            "call": ["sessionID": "ses_abc", "tool": "bash", "input": ["command": "ls -la"]],
        ]
        func send(_ event: String, held: Bool) {
            server.handleRemote(
                event: event, body: body, accountLabel: nil, origin: origin(mirror: mirror, peer: []),
                rid: "r1", held: held) { json, _ in answers.append(json) }
        }
        let id = RemoteIdentity.sessionID(hostID: hostID, home: home, localID: StableID.uuid(for: "ses_abc"))
        send("OpenCodePermission", held: true)
        #expect(store.attention.map(\.id) == [id])
        send("OpenCodeReplied", held: false)
        #expect(!server.isHolding(sessionID: id))
        #expect(answers.map(isEmptyAnswer) == [true])
        #expect(store.attention.isEmpty)
        #expect(store.sessions.first { $0.id == id }?.status == .working(activity: "Working…"))

        // Approved from here, the row already says what is running.
        send("OpenCodePermission", held: true)
        store.approve(try #require(store.sessions.first { $0.id == id }))
        send("OpenCodeReplied", held: false)
        #expect(store.sessions.first { $0.id == id }?.status == .runningTool(activity: "Running ls"))
    }

    // MARK: - Never held

    @Test func grokPeerIsNeverHeld() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror, peer: ["curl", "bash", "grok", "claude"]),
            rid: "r1", held: true) { json, _ in answers.append(json) }

        // Answered before handleRemote returned, so the helper lets go at once.
        #expect(answers.count == 1)
        #expect(isEmptyAnswer(answers[0]))
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(store.sessions.first { $0.id == rowID(raw) }?.status
            == .waitingApproval(command: "git push"))
    }

    @Test func grokSessionFromMirrorIsNeverHeld() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        let grok = try #require(mirror.local(home + "/.grok"))
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [["session_id": raw]])
            .write(to: grok.appendingPathComponent("active_sessions.json"))

        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }

        #expect(answers.count == 1)
        #expect(isEmptyAnswer(answers[0]))
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(store.sessions.first { $0.id == rowID(raw) }?.tool == .grokBuild)
        // Grok sends no hook when a prompt is answered at its terminal, so
        // a pin that never expired kept offering Approve for a prompt long
        // gone. It lasts until the next poll can read Grok's own record.
        let pin = try #require(store.hookOverrides[rowID(raw)])
        #expect(!pin.sticky)
    }

    @Test func approvalsOffAnswersEmptyButShowsStatus() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror, approvalsOff: [.claudeCode]),
            rid: "r1", held: true) { json, _ in answers.append(json) }

        #expect(answers.count == 1)
        #expect(isEmptyAnswer(answers[0]))
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(store.sessions.first { $0.id == rowID(raw) }?.status
            == .waitingApproval(command: "git push"))

        var openCodeAnswers: [Data] = []
        server.handleRemote(
            event: "OpenCodePermission",
            body: ["sessionID": "ses_off", "permission": "bash", "patterns": ["ls"]],
            accountLabel: nil, origin: origin(mirror: mirror, peer: [], approvalsOff: [.openCode]),
            rid: "r2", held: true) { json, _ in openCodeAnswers.append(json) }
        #expect(openCodeAnswers.count == 1)
        #expect(isEmptyAnswer(openCodeAnswers[0]))
    }

    /// `held: false` means the helper already answered {}. Nothing waits on
    /// a reply, so sending one would be answering a request that is over.
    @Test func notHeldByTheHelperIsNeverHeldOrAnswered() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: false) { json, _ in answers.append(json) }

        #expect(answers.isEmpty)
        #expect(!server.isHolding(sessionID: rowID(raw)))
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        #expect(row.status == .waitingApproval(command: "git push"))
        #expect(server.resolveApproval(sessionID: row.id, allow: true) == false)
        #expect(answers.isEmpty)
    }

    @Test func statusEventsUpdateTheRowWithoutAnswering() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "UserPromptSubmit", body: ["session_id": raw, "cwd": "/home/u/proj"],
            accountLabel: nil, origin: origin(mirror: mirror), rid: "r1", held: false
        ) { json, _ in answers.append(json) }
        #expect(answers.isEmpty)
        #expect(store.sessions.first { $0.id == rowID(raw) }?.status
            == .working(activity: "Thinking…"))
    }

    /// A Kimi session id the mirrored home's index names, so its events
    /// read as Kimi Code's.
    private func kimiSession(in mirror: RemoteMirror) throws -> String {
        let raw = "session_\(UUID().uuidString)"
        let dir = try #require(mirror.local(home)).appendingPathComponent(".kimi-code")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data((#"{"sessionId":"\#(raw)","sessionDir":"/home/u/.kimi-code/sessions/x"}"# + "\n").utf8)
            .write(to: dir.appendingPathComponent("session_index.jsonl"))
        return raw
    }

    /// find_014cCa2Cdku9Bj5LWjxM2uNP: a relayed Kimi prompt binds its row
    /// to the process the helper found above its bridge. One that names no
    /// process unbinds it, so keys never go by an old binding, and the end
    /// of the session forgets it.
    @Test func aKimiPromptBindsItsRowToItsOwnProcess() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = try kimiSession(in: mirror)
        let id = rowID(raw)
        var asking = origin(mirror: mirror, peer: ["curl", "sh", "kimi-code"])
        asking.agent = .init(pid: 4242, name: "kimi-code", start: "t0")
        func send(_ event: String, _ origin: RemoteHookOrigin, rid: String) {
            server.handleRemote(
                event: event, body: permissionBody(raw), accountLabel: nil,
                origin: origin, rid: rid, held: false) { _, _ in }
        }

        send("PermissionRequest", asking, rid: "k1")
        #expect(store.sessions.first { $0.id == id }?.tool == .kimiCode)
        #expect(RemoteProcessBinding.bound(id) == .init(hostID: hostID, home: home, agent: asking.agent!))

        send("PermissionRequest", origin(mirror: mirror, peer: ["curl", "sh", "kimi-code"]), rid: "k2")
        #expect(RemoteProcessBinding.bound(id) == nil)

        send("PermissionRequest", asking, rid: "k3")
        send("SessionEnd", origin(mirror: mirror), rid: "k4")
        #expect(RemoteProcessBinding.bound(id) == nil)
    }

    @Test func theRelayCarriesTheAgentProcess() async throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let raw = try kimiSession(in: mirror)
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: FakeReplier(), hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }
        sink.yield(try hookLine(
            rid: "k1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["curl", "sh", "kimi"], held: false,
            agent: ["pid": 4343, "name": "kimi", "start": "1234"]))
        await settle { RemoteProcessBinding.bound(rowID(raw)) != nil }
        #expect(RemoteProcessBinding.bound(rowID(raw))?.agent == .init(pid: 4343, name: "kimi", start: "1234"))
    }

    /// A home the mirror refuses cannot say which tool a session belongs
    /// to, so nothing is held and no row is invented for it.
    @Test func unmappableHomeIsReleasedAndShowsNothing() throws {
        let (store, server) = rig()
        let raw = UUID().uuidString
        var answers: [Data] = []
        let origin = RemoteHookOrigin(
            hostID: hostID, hostName: "devbox", home: "/home/../etc",
            mirrorHome: nil, peer: ["claude"], approvalsOff: [])
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin, rid: "r1", held: true) { json, _ in answers.append(json) }
        #expect(answers.count == 1)
        #expect(isEmptyAnswer(answers[0]))
        #expect(store.sessions.isEmpty)
    }

    // MARK: - Ending a hold

    @Test func resolvedElsewhereClearsRow() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }
        #expect(server.isHolding(sessionID: rowID(raw)))

        server.cancelRemote(rid: "r1")
        #expect(!server.isHolding(sessionID: rowID(raw)))
        // Settled elsewhere, so the row stops asking for approval.
        #expect(store.sessions.first { $0.id == rowID(raw) }?.status
            == .working(activity: "Working…"))
        // Answered on the host, so nothing is sent back for it.
        #expect(answers.isEmpty)
        #expect(server.resolveApproval(sessionID: rowID(raw), allow: true) == false)
        #expect(answers.isEmpty)
    }

    @Test func holdExpiresAndReleasesTheRow() async throws {
        let (store, server) = rig(remoteHold: .milliseconds(50))
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }
        #expect(server.isHolding(sessionID: rowID(raw)))

        let deadline = ContinuousClock.now + .seconds(2)
        while server.isHolding(sessionID: rowID(raw)) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!server.isHolding(sessionID: rowID(raw)))
        // The helper gave up at 345 s, so there is nothing to answer.
        #expect(answers.isEmpty)
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        // Claude shows its own prompt once the helper lets go, so the row
        // must not claim the agent is working.
        #expect(row.status == .waitingApproval(command: "git push"))
        #expect(server.resolveApproval(sessionID: row.id, allow: true) == false)
    }

    /// A follower that reconnects to its owner replays every open hold. The
    /// same rid must not supersede itself, which would answer it {}.
    @Test func aReplayedRidIsNotAnsweredEmpty() throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        for _ in 0..<2 {
            server.handleRemote(
                event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
                origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }
        }
        #expect(answers.isEmpty)
        #expect(server.isHolding(sessionID: rowID(raw)))
    }

    @Test func droppingAHostReleasesItsHoldsWithoutAnswering() throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "r1", held: true) { json, _ in answers.append(json) }
        server.dropRemote(hostID: hostID)
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(answers.isEmpty)
    }

    // MARK: - The relay

    @MainActor private final class FakeReplier: RemoteHookReplying {
        var replies: [(rid: String, body: JSONValue, generation: Int)] = []
        var fails = false
        func sendHookReply(rid: String, body: JSONValue, to generation: Int) async throws {
            replies.append((rid, body, generation))
            if fails { throw SSHChannelError.closed("synthetic") }
        }
    }

    private func hookLine(
        rid: String, path: String, body: [String: Any], peer: [String], held: Bool,
        generation: Int = 0, agent: [String: Any]? = nil
    ) throws -> HelperEvent {
        var object: [String: Any] = [
            "event": "hook", "rid": rid, "home": home, "user": "u", "path": path,
            "account": NSNull(), "peer": peer, "body": body, "held": held,
        ]
        if let agent { object["agent"] = agent }
        return HelperEvent(
            name: "hook", payload: try JSONSerialization.data(withJSONObject: object),
            generation: generation)
    }

    private func settle(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func relayHoldsThenRepliesWithTheDecision() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "abc", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["curl", "bash", "claude"], held: true))
        await settle { server.isHolding(sessionID: rowID(raw)) }
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        #expect(row.host == "devbox")

        store.approve(row)
        await settle { !replier.replies.isEmpty }
        #expect(replier.replies.first?.rid == "abc")
        guard case .object(let body)? = replier.replies.first?.body,
              case .object(let output)? = body["hookSpecificOutput"],
              case .object(let decision)? = output["decision"]
        else {
            Issue.record("reply body is not a hookSpecificOutput decision")
            return
        }
        #expect(decision["behavior"] == .string("allow"))
    }

    /// find_01L2yVWxi9SbaLkSZJz9Fqap: a row a relayed hook creates names
    /// its home and that home's owner, from the newest snapshot's `homes`,
    /// exactly as the row discovery would find.
    @Test func aRowARelayedHookCreatesNamesItsOwner() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let home = home
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: FakeReplier(), hookServer: server, approvalsOff: { [] },
            ownerOf: { $0 == home ? "u" : nil })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "o1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["curl", "bash", "claude"], held: false))
        await settle { store.sessions.contains { $0.id == rowID(raw) } }
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        #expect(row.remoteHome == home)
        #expect(row.remoteOwner == "u")
        #expect(RemoteRowLabel.badge(for: row) == "u@devbox")
    }

    /// Whose session an event names is told from its home's mirrored state,
    /// and a home that shares its directory here with another's has none
    /// that is its own. Its event is let go at once, so the agent shows its
    /// own prompt, while another home's is held as ever.
    @Test func anEventFromAHomeThatIsNotReadIsLetGo() async throws {
        let mirror = try makeMirror()
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        func listing(_ homes: [String]) -> RemoteSnapshot {
            RemoteSnapshot(
                ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
                homes: homes.map { RemoteHome(path: $0, user: "u") }, files: [], dirs: [], omitted: [],
                warnings: [], processes: [], processesFailed: false)
        }
        func relay(_ home: String) async throws -> (rows: Int, replies: Int) {
            let (store, server) = rig()
            let replier = FakeReplier()
            let relay = RemoteHookRelay(
                hostID: hostID, hostName: "devbox", mirror: mirror,
                events: AsyncStream { $0.finish() }, replier: replier, hookServer: server, approvalsOff: { [] })
            let event = HelperEvent(name: "hook", payload: try JSONSerialization.data(withJSONObject: [
                "event": "hook", "rid": "r1", "home": home, "path": "/hook/PermissionRequest", "held": true,
                "peer": ["curl", "bash", "claude"], "body": permissionBody(UUID().uuidString),
            ]))
            relay.handle(event, attribution: await RemoteHookRelay.attribute(event, mirror: mirror))
            await settle { !replier.replies.isEmpty || !store.sessions.isEmpty }
            return (store.sessions.count, replier.replies.count)
        }
        try mirror.apply(listing(["/home/ann", "/home/Ann", "/home/v"]))
        for home in ["/home/ann", "/home/Ann"] {
            #expect(try await relay(home) == (rows: 0, replies: 1))
        }
        #expect(try await relay("/home/v") == (rows: 1, replies: 0))
        // Alone again, it is read again.
        try mirror.apply(listing(["/home/ann", "/home/v"]))
        #expect(try await relay("/home/ann") == (rows: 1, replies: 0))
    }

    /// The owner a relayed event's row is given comes from the connection's
    /// newest snapshot, under the same rule as discovery's: an account name
    /// or "unknown user", never the helper's raw text. Two homes whose
    /// paths are only canonically equal are two accounts' homes.
    @Test func aRelayedRowsOwnerIsNamedAsDiscoveryNamesIt() async throws {
        let raw = "root\n\u{202E}" + String(repeating: "x", count: 1 << 20)
        let composed = "/home/caf\u{E9}", decomposed = "/home/cafe\u{301}"
        for (home, owner) in [
            ("/home/a", RemoteHome.unnamedOwner), ("/home/b", "b"),
            (composed, "composed"), (decomposed, "decomposed"),
        ] {
            let (store, server) = rig()
            let connection = RemoteHostConnection(
                host: RemoteHost(alias: "devbox"),
                channel: SSHChannel(launch: .local(python: "/usr/bin/false", script: "", homes: [])),
                mirror: try makeMirror())
            defer { try? FileManager.default.removeItem(at: connection.mirror.root) }
            connection.noteApplied(RemoteSnapshot(
                ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
                homes: [RemoteHome(path: "/home/a", user: raw), RemoteHome(path: "/home/b", user: "b"),
                        RemoteHome(path: composed, user: "composed"),
                        RemoteHome(path: decomposed, user: "decomposed")],
                files: [], dirs: [], omitted: [], warnings: [], processes: [], processesFailed: false))
            let relay = RemoteHookRelay(connection: connection, hookServer: server)
            let payload = try JSONSerialization.data(withJSONObject: [
                "event": "hook", "rid": "o1", "home": home, "path": "/hook/PermissionRequest", "held": false,
                "peer": ["curl", "bash", "claude"], "body": permissionBody(UUID().uuidString),
            ])
            relay.handle(HelperEvent(name: "hook", payload: payload))
            let row = try #require(store.sessions.first)
            #expect(row.remoteOwner == owner)
            #expect(RemoteRowLabel.badge(for: row) == "\(owner)@devbox")
        }
    }

    @Test func relayRepliesEmptyAtOnceWhenTheMacDeclines() async throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        let grok = try #require(mirror.local(home + "/.grok"))
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [["session_id": raw]])
            .write(to: grok.appendingPathComponent("active_sessions.json"))

        sink.yield(try hookLine(
            rid: "g1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["curl", "bash", "claude"], held: true))
        await settle { !replier.replies.isEmpty }
        #expect(replier.replies.count == 1)
        #expect(replier.replies.first?.rid == "g1")
        #expect(replier.replies.first?.body == .object([:]))
        #expect(!server.isHolding(sessionID: rowID(raw)))
    }

    @Test func relayNeverRepliesToAnUnheldEvent() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "n1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["curl", "bash", "claude"], held: false))
        await settle { store.sessions.contains { $0.id == rowID(raw) } }
        try await Task.sleep(for: .milliseconds(50))
        #expect(replier.replies.isEmpty)
        #expect(!server.isHolding(sessionID: rowID(raw)))
    }

    @Test func relayClearsTheHoldOnHookResolved() async throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "x1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true))
        await settle { server.isHolding(sessionID: rowID(raw)) }
        sink.yield(HelperEvent(
            name: "hook_resolved", payload: Data(#"{"event":"hook_resolved","rid":"x1"}"#.utf8)))
        await settle { !server.isHolding(sessionID: rowID(raw)) }
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(replier.replies.isEmpty)
    }

    /// Approval switches are read per event, so turning one off in Settings
    /// takes effect for the next prompt without restarting the host.
    @Test func relayReadsApprovalsOffLive() async throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        var off: Set<AgentTool> = []
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { off })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        off = [.claudeCode]
        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "o1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true))
        await settle { !replier.replies.isEmpty }
        #expect(replier.replies.first?.body == .object([:]))
        #expect(!server.isHolding(sessionID: rowID(raw)))
    }

    /// Declined at once, let go unread, and answered by a person: each goes
    /// to the process that asked, whatever one runs by then.
    @Test func everyReplyGoesToTheProcessThatAsked() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror,
            events: AsyncStream { $0.finish() }, replier: replier, hookServer: server, approvalsOff: { [] })
        relay.handle(try hookLine(
            rid: "declined", path: "/hook/PermissionRequest", body: permissionBody(UUID().uuidString),
            peer: ["sh"], held: true, generation: 7))
        await settle { replier.replies.count == 1 }

        let marks = String(repeating: "\u{301}", count: 200)
        relay.handle(try hookLine(
            rid: "unread", path: "/hook/PermissionRequest", body: ["session_id": UUID().uuidString, "x": "e" + marks],
            peer: ["claude"], held: true, generation: 8))
        await settle { replier.replies.count == 2 }

        let raw = UUID().uuidString
        relay.handle(try hookLine(
            rid: "asked", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true, generation: 9))
        // Another says something before the person has decided.
        relay.handle(try hookLine(
            rid: "later", path: "/hook/Stop", body: ["session_id": UUID().uuidString],
            peer: [], held: false, generation: 10))
        store.approve(try #require(store.sessions.first { $0.id == rowID(raw) }))
        await settle { replier.replies.count == 3 }
        #expect(replier.replies.map(\.rid) == ["declined", "unread", "asked"])
        #expect(replier.replies.map(\.generation) == [7, 8, 9])
    }

    // MARK: - Review round 1

    /// The helper that held the request is gone, so no reply can land.
    /// Approve must go away at once and pressing it must not claim success.
    @Test func relayDropsHoldsWhenTheHelperExits() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "e1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true, generation: 3))
        await settle { server.isHolding(sessionID: rowID(raw)) }
        #expect(server.isHolding(sessionID: rowID(raw)))

        sink.yield(HelperEvent(name: HelperEvent.helperExited, payload: Data(), generation: 3))
        await settle { !server.isHolding(sessionID: rowID(raw)) }
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(server.resolveApproval(sessionID: rowID(raw), allow: true) == false)
        // The agent falls back to its own prompt, which the row keeps.
        #expect(store.sessions.first { $0.id == rowID(raw) }?.status
            == .waitingApproval(command: "git push"))

        // A line the dead process said before it went, drained late, must
        // not bring the hold back.
        let other = UUID().uuidString
        sink.yield(try hookLine(
            rid: "e2", path: "/hook/PermissionRequest", body: permissionBody(other),
            peer: ["claude"], held: true, generation: 3))
        // A marker from the next process, to know the stale line was seen.
        let marker = UUID().uuidString
        sink.yield(try hookLine(
            rid: "e3", path: "/hook/UserPromptSubmit", body: ["session_id": marker],
            peer: [], held: false, generation: 4))
        await settle { store.sessions.contains { $0.id == rowID(marker) } }
        #expect(!server.isHolding(sessionID: rowID(other)))
        #expect(!store.sessions.contains { $0.id == rowID(other) })
        #expect(replier.replies.isEmpty)
    }

    @Test func relayDropsHoldsWhenTheStreamEnds() async throws {
        let (_, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "s1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true))
        await settle { server.isHolding(sessionID: rowID(raw)) }
        sink.finish()
        await running.value
        #expect(!server.isHolding(sessionID: rowID(raw)))
        #expect(replier.replies.isEmpty)
    }

    /// The mirror read happens in `attribute`, which is nonisolated: called
    /// here from a detached task, it never needs the main actor.
    @Test func attributionIsReadFromTheMirrorOffTheMainActor() async throws {
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        let grok = try #require(mirror.local(home + "/.grok"))
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [["session_id": raw]])
            .write(to: grok.appendingPathComponent("active_sessions.json"))
        let event = try hookLine(
            rid: "a1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true)
        let attribution = await Task.detached {
            await RemoteHookRelay.attribute(event, mirror: mirror)
        }.value
        #expect(attribution == RemoteHookOrigin.Attribution(rawSessionID: raw, tool: .grokBuild))
        let resolved = HelperEvent(name: "hook_resolved", payload: Data(#"{"rid":"a1"}"#.utf8))
        #expect(await RemoteHookRelay.attribute(resolved, mirror: mirror) == nil)
    }

    /// What was read ahead is what the row gets: the main actor does not
    /// read the mirror a second time, so an empty mirror here changes
    /// nothing.
    @Test func aReadAheadAttributionIsUsedAsIs() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror,
            events: AsyncStream { $0.finish() }, replier: FakeReplier(),
            hookServer: server, approvalsOff: { [] })
        relay.handle(
            try hookLine(
                rid: "a2", path: "/hook/PermissionRequest", body: permissionBody(raw),
                peer: ["claude"], held: false),
            attribution: .init(rawSessionID: raw, tool: .grokBuild))
        #expect(store.sessions.first { $0.id == rowID(raw) }?.tool == .grokBuild)
    }

    /// Through the run loop, end to end: a Grok session named in the
    /// mirror is still never held.
    @Test func theRunLoopAttributesBeforeHandling() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        let grok = try #require(mirror.local(home + "/.grok"))
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [["session_id": raw]])
            .write(to: grok.appendingPathComponent("active_sessions.json"))
        let replier = FakeReplier()
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }
        sink.yield(try hookLine(
            rid: "a3", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["curl", "bash", "claude"], held: true))
        await settle { !replier.replies.isEmpty }
        #expect(store.sessions.first { $0.id == rowID(raw) }?.tool == .grokBuild)
        #expect(!server.isHolding(sessionID: rowID(raw)))
    }

    @Test func aReplyThatFailsSaysSoOnTheRow() async throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let replier = FakeReplier()
        replier.fails = true
        let (events, sink) = AsyncStream.makeStream(of: HelperEvent.self)
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: mirror, events: events,
            replier: replier, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }

        let raw = UUID().uuidString
        sink.yield(try hookLine(
            rid: "f1", path: "/hook/PermissionRequest", body: permissionBody(raw),
            peer: ["claude"], held: true))
        await settle { server.isHolding(sessionID: rowID(raw)) }
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        store.approve(row)
        let undelivered = SessionStatus.waitingApproval(
            command: .unreadable(SessionStore.undeliveredReason))
        await settle { store.sessions.first { $0.id == rowID(raw) }?.status == undelivered }
        #expect(replier.replies.count == 1)
        #expect(store.sessions.first { $0.id == rowID(raw) }?.status == undelivered)
    }

    @Test func aDisabledToolIsNeverHeld() throws {
        let (store, server) = rig()
        store.setToolEnabled(.claudeCode, false)
        store.setToolEnabled(.openCode, false)
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "d1", held: true) { json, _ in answers.append(json) }
        server.handleRemote(
            event: "OpenCodePermission", body: ["sessionID": "ses_d", "permission": "bash"],
            accountLabel: nil, origin: origin(mirror: mirror, peer: []), rid: "d2", held: true
        ) { json, _ in answers.append(json) }
        #expect(answers.count == 2)
        #expect(answers.allSatisfy(isEmptyAnswer))
        #expect(store.sessions.isEmpty)

        // The local socket takes the same path.
        let connection = NWConnection(host: .ipv4(.loopback), port: 9, using: .tcp)
        defer { connection.cancel() }
        let local = UUID()
        server.route(.init(
            path: "/hook/PermissionRequest", accountLabel: nil, token: nil,
            body: ["session_id": local.uuidString, "tool_name": "Bash",
                   "tool_input": ["command": "ls"]]), connection: connection)
        #expect(!server.isHolding(sessionID: local))
    }

    @Test func pathLikeIdsAreNoTool() throws {
        let mirror = try makeMirror()
        let home = try #require(mirror.local(self.home))
        let longest = String(repeating: "a", count: Int(NAME_MAX))
        for raw in ["../x", "a/b", ".", "..", "/etc/passwd", "", longest + "a"] {
            #expect(HookServer.originTool(rawSessionID: raw, home: home) == nil, "\(raw)")
        }
        #expect(HookServer.originTool(rawSessionID: UUID().uuidString, home: home) == .claudeCode)
        #expect(HookServer.originTool(rawSessionID: longest, home: home) == .claudeCode)

        let (store, server) = rig()
        var answers: [Data] = []
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody("../../etc"), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "p1", held: true) { json, _ in answers.append(json) }
        #expect(answers.count == 1)
        #expect(isEmptyAnswer(answers[0]))
        #expect(store.sessions.isEmpty)
    }

    /// Approve and Deny on a remote row must never fall through to the
    /// routes that drive a terminal on this Mac.
    @Test func remoteApproveNeverReachesTheLocalTerminal() {
        let (store, _) = rig()
        var routed: [AgentSession] = []
        store.localAnswerObserver = { session, _ in routed.append(session) }
        let remote = AgentSession(
            tool: .kimiCode, projectName: "proj",
            projectPath: URL(fileURLWithPath: "/home/u/proj"),
            status: .waitingApproval(command: "ls"), host: "devbox")
        store.upsert(remote)
        store.approve(remote)
        store.deny(remote)
        #expect(routed.isEmpty)
        #expect(store.sessions.first { $0.id == remote.id }?.status
            == .waitingApproval(command: "ls"))

        // The seam does see a local row, so the empty list above means
        // something.
        let local = AgentSession(
            tool: .kimiCode, projectName: "proj", projectPath: URL(fileURLWithPath: "/tmp"),
            status: .waitingApproval(command: "ls"))
        store.upsert(local)
        store.approve(local)
        #expect(routed.map(\.id) == [local.id])
    }

    /// The local socket path: a held request whose client goes away can no
    /// longer be answered.
    @Test func localHoldEndsWhenItsConnectionDoes() async throws {
        let (_, server) = rig()
        let connection = NWConnection(host: .ipv4(.loopback), port: 9, using: .tcp)
        defer { connection.cancel() }
        let id = UUID()
        server.route(.init(
            path: "/hook/PermissionRequest", accountLabel: nil, token: nil,
            body: ["session_id": id.uuidString, "tool_name": "Bash",
                   "tool_input": ["command": "ls"]]), connection: connection)
        #expect(server.isHolding(sessionID: id))

        // A connection's state only moves once it has a queue, so it is
        // started here, after routing, and closed at once.
        connection.start(queue: .main)
        connection.cancel()
        await settle { !server.isHolding(sessionID: id) }
        #expect(!server.isHolding(sessionID: id))
        #expect(server.resolveApproval(sessionID: id, allow: true) == false)
    }

    // MARK: - Rows relayed hooks make (find_01MgrgZCZ67bnTxNG6psMz7K)

    private func origin(home: String, host: String = "devbox", mirror: RemoteMirror) -> RemoteHookOrigin {
        RemoteHookOrigin(
            hostID: hostID, hostName: host, home: home, mirrorHome: mirror.local(home),
            peer: ["curl", "bash", "claude"], approvalsOff: [])
    }

    /// One home posting requests for fresh session ids makes a bounded
    /// number of rows, pins and holds; every request past the bound is let
    /// go at once with nothing made for it. Another home on the same host
    /// still shows.
    @Test func aFloodOfFreshSessionsFromOneHomeMakesBoundedRows() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        var released = 0
        for index in 0..<200 {
            server.handleRemote(
                event: "PermissionRequest", body: permissionBody(UUID().uuidString), accountLabel: nil,
                origin: origin(mirror: mirror), rid: "f\(index)", held: true) { json, _ in
                    if isEmptyAnswer(json) { released += 1 }
                }
        }
        let cap = SessionStore.maxHookRowsPerHome
        let rows = store.sessions.filter { $0.host == "devbox" }
        #expect(rows.count == cap)
        #expect(store.hookOverrides.count == cap)
        #expect(rows.filter { server.isHolding(sessionID: $0.id) }.count == cap)
        #expect(released == 200 - cap)

        let raw = UUID().uuidString
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(home: "/home/v", mirror: mirror), rid: "v1", held: true) { _, _ in }
        let other = RemoteIdentity.sessionID(hostID: hostID, home: "/home/v", localID: UUID(uuidString: raw)!)
        #expect(store.sessions.contains { $0.id == other })
    }

    /// The same bound per host and in all, so many homes, or many hosts,
    /// cannot add up to an unbounded store either.
    @Test func hookRowsAreBoundedPerHostAndInAll() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        for host in 0..<6 {
            for home in 0..<10 {
                for index in 0..<SessionStore.maxHookRowsPerHome {
                    server.handleRemote(
                        event: "PreToolUse", body: permissionBody(UUID().uuidString), accountLabel: nil,
                        origin: origin(home: "/home/h\(home)", host: "host\(host)", mirror: mirror),
                        rid: "p\(host)-\(home)-\(index)", held: false) { _, _ in }
                }
            }
            #expect(store.sessions.filter { $0.host == "host\(host)" }.count <= SessionStore.maxHookRowsPerHost)
        }
        #expect(store.sessions.count == SessionStore.maxHookRows)
        #expect(store.hookOverrides.count == SessionStore.maxHookRows)
    }

    /// A pinned request nothing holds, for a session the host's discovery
    /// never lists, is let go after a bounded time with no further event,
    /// and its row leaves. Its place is then free for another.
    @Test func anUnheldPinNoDiscoveryVouchesForIsLetGo() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "u1", held: false) { _, _ in }
        let id = rowID(raw)
        #expect(store.hookOverrides[id]?.sticky == true)

        store.unvouchedPinLifetimeInterval = 3600
        store.sync(tool: .claudeCode, host: "devbox", sessions: [])
        #expect(store.sessions.contains { $0.id == id })

        store.unvouchedPinLifetimeInterval = 0
        store.sync(tool: .claudeCode, host: "devbox", sessions: [])
        #expect(!store.sessions.contains { $0.id == id })
        #expect(store.hookOverrides[id] == nil)
    }

    /// A held request keeps its row and pin until the hold ends, as before,
    /// and so does a pin on a session discovery lists.
    @Test func aHeldOrDiscoveredPinIsKept() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        store.unvouchedPinLifetimeInterval = 0

        let heldRaw = UUID().uuidString
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(heldRaw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "h1", held: true) { _, _ in }
        let held = rowID(heldRaw)
        store.sync(tool: .claudeCode, host: "devbox", sessions: [])
        #expect(store.sessions.contains { $0.id == held })
        #expect(server.isHolding(sessionID: held))

        let seenRaw = UUID().uuidString
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(seenRaw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "s1", held: false) { _, _ in }
        let seen = try #require(store.sessions.first { $0.id == rowID(seenRaw) })
        store.sync(tool: .claudeCode, host: "devbox", sessions: [seen])
        store.sync(tool: .claudeCode, host: "devbox", sessions: [seen])
        #expect(store.hookOverrides[seen.id]?.sticky == true)
        #expect(store.sessions.first { $0.id == seen.id }?.status == .waitingApproval(command: "git push"))
    }

    /// A row only a hook made is not handed to a frozen home to keep, or
    /// keeping it would make it a discovered row, outside the bound and
    /// the expiry. Once discovery lists it, it is a discovered row.
    @Test func onlyDiscoveredRowsAreOfferedToAFrozenHome() throws {
        let (store, server) = rig()
        let mirror = try makeMirror()
        let raw = UUID().uuidString
        server.handleRemote(
            event: "PermissionRequest", body: permissionBody(raw), accountLabel: nil,
            origin: origin(mirror: mirror), rid: "d1", held: false) { _, _ in }
        let row = try #require(store.sessions.first { $0.id == rowID(raw) })
        #expect(store.discoveredRows(host: "devbox").isEmpty)
        store.sync(tool: .claudeCode, host: "devbox", sessions: [row])
        #expect(store.discoveredRows(host: "devbox").map(\.id) == [row.id])
    }

    // MARK: - One user's flood, end to end

    /// Posts to a hook socket as a bridge does, `count` times over one after
    /// another, and prints the last answer. It waits for the socket, which
    /// a helper that has just started may still be setting up.
    private static let poster = """
    import json, socket, sys, time
    path, event, count, body = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4].encode()
    deadline = time.monotonic() + 20
    def connect():
        while True:
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                client.connect(path)
                return client
            except (FileNotFoundError, ConnectionRefusedError):
                client.close()
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.02)
    for _ in range(count):
        client = connect()
        client.sendall(("POST /hook/%s HTTP/1.1\\r\\nHost: swarmbar\\r\\nContent-Length: %d\\r\\n\\r\\n"
                        % (event, len(body))).encode() + body)
        got = b""
        while True:
            chunk = client.recv(65536)
            if not chunk:
                break
            got += chunk
        client.close()
    print(got.split(b"\\r\\n\\r\\n", 1)[-1].decode())
    """

    /// Two users on one host, watched through the one helper both of them
    /// share, which is the bundled one. One posts to their own hook socket
    /// in a loop while nothing here handles an event at all. The other's
    /// request still reaches its row, and Approve still reaches its agent.
    @Test(.enabled(if: pythonAvailable))
    func oneUsersFloodLeavesAnothersApprovalWorking() async throws {
        let fm = FileManager.default
        // Under /tmp by name: a socket's path has to stay within 104 bytes.
        let base = "/tmp/sbf-\(UUID().uuidString.prefix(8))"
        defer { try? fm.removeItem(atPath: base) }
        let homes = ["a", "b"].map { "\(base)/\($0)" }
        for home in homes {
            try fm.createDirectory(atPath: home + "/.swarmbar", withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: home + "/.swarmbar/swarmbar-remote-hook.sh"))
        }
        let poster = base + "/post.py"
        try Self.poster.write(toFile: poster, atomically: true, encoding: .utf8)
        func post(_ event: String, to home: String, count: Int = 1, body: [String: Any]) throws -> (Process, Pipe) {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [poster, home + "/.swarmbar/hook.sock", event, String(count),
                                 String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)]
            process.standardOutput = output
            try process.run()
            return (process, output)
        }
        func wait(until condition: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        }

        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let channel = SSHChannel(
            launch: .local(python: "/usr/bin/python3", script: script.path, homes: homes), log: { _ in })
        _ = try await channel.request("ping")

        let (flood, _) = try post("Stop", to: homes[0], count: 1_500, body: ["session_id": UUID().uuidString])
        await wait { !flood.isRunning }
        #expect(flood.terminationStatus == 0)
        let (ask, answer) = try post("OpenCodePermission", to: homes[1], body: [
            "id": "per_1", "sessionID": "ses_b", "permission": "bash", "patterns": ["ls -la"],
            "directory": "/home/b/web",
            "call": ["sessionID": "ses_b", "tool": "bash", "input": ["command": "ls -la"]],
        ])
        defer { if ask.isRunning { ask.terminate() } }

        // Only now does anything here take an event.
        let (store, server) = rig()
        let relay = RemoteHookRelay(
            hostID: hostID, hostName: "devbox", mirror: try makeMirror(), events: channel.events,
            replier: channel, hookServer: server, approvalsOff: { [] })
        let running = Task { await relay.run() }
        defer { running.cancel() }
        let id = RemoteIdentity.sessionID(hostID: hostID, home: homes[1], localID: StableID.uuid(for: "ses_b"))
        await wait { server.isHolding(sessionID: id) }
        let row = try #require(store.sessions.first { $0.id == id })
        store.approve(row)
        await wait { !ask.isRunning }
        #expect(ask.terminationStatus == 0)
        let said = decode(answer.fileHandleForReading.readDataToEndOfFile())
        #expect(said["decision"] as? String == "allow")

        // One helper throughout, and never a failure held against the host.
        #expect(await channel.generation == 1)
        #expect(await channel.reachability == .reachable)
        #expect(await channel.currentBackoff == 1)
        await channel.shutdown()
    }

    // MARK: - Scripts

    @Test func remoteScriptsNeverTouchLoopback() throws {
        let names = [
            ("swarmbar-remote-hook", "sh"),
            ("swarmbar-remote-kimi-hook", "sh"),
            ("swarmbar-remote-opencode", "js"),
        ]
        for (name, ext) in names {
            let url = try #require(Bundle.main.url(forResource: name, withExtension: ext))
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(text.contains("swarmbar-remote-bridge-v1"), "\(name) has no marker")
            #expect(text.contains("--unix-socket") || text.contains("socketPath"), "\(name)")
            #expect(text.contains(".swarmbar/hook.sock"), "\(name)")
            #expect(!text.contains("127.0.0.1"), "\(name) reaches for loopback")
            #expect(!text.contains("X-SwarmBar-Token"), "\(name) sends a token")
        }
    }
}
