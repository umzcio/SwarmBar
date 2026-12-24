import Foundation
import Synchronization
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// Rows across a helper that starts over, seen from the monitor.
@MainActor
@Suite("Rows while a new helper has yet to ship everything")
struct RemoteRestartTests {
    private nonisolated static let session = UUID(uuidString: "6f1c2a44-0b7e-4d0e-9a51-3c2d8e7f9a10")!
    private nonisolated static let transcript = "/home/v/.claude/projects/-home-v-demo/\(session.uuidString.lowercased()).jsonl"

    /// A stand-in helper with one home and one session in it, which asks
    /// something. The first process lists it. Any later one leaves `path`
    /// out of its first snapshot, with what is in it, and lists it from the
    /// second on. With no `path`, it lists everything but the processes of
    /// the home's owner, and never those.
    private func helper(in base: URL, transcript: String, leavingOut path: String?) throws -> HelperLaunch {
        let digest = try #require(HelperInstaller.bundledDigest)
        try Data(transcript.utf8).write(to: base.appendingPathComponent("transcript"))
        let source = """
        import base64, json, os, sys, time
        here = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(here, "starts"), "a+") as handle:
            handle.write("started\\n")
            handle.seek(0)
            starts = len(handle.readlines())
        text = open(os.path.join(here, "transcript"), "rb").read()
        stream, polls, began = os.urandom(8).hex(), 0, time.time()

        for line in sys.stdin:
            request = json.loads(line)
            reply = {"ok": True, "protocol": 3, "stream": stream}
            if request["cmd"] == "ping":
                reply["sha256"] = "\(digest)"
            elif request["cmd"] == "snapshot":
                polls += 1
                left = starts > 1 and polls == 1 and \(path == nil ? "False" : "True")
                fresh = polls == (1 if starts == 1 or \(path == nil ? "True" : "False") else 2)
                chunks = [[0, base64.b64encode(text).decode()]] if fresh else []
                record = {"path": "\(Self.transcript)", "size": len(text), "mtime": began, "created": None,
                          "reset": fresh, "chunks": chunks}
                reply.update({"hostname": "devbox", "system": "Linux", "now": time.time(),
                              "homes": [{"path": "/home/v", "user": "v"}], "files": [] if left else [record],
                              "dirs": [], "warnings": [], "processes": [], "processes_failed": False,
                              "processes_over": ["v"] if starts > 1 and \(path == nil ? "True" : "False") else [],
                              "omitted": [{"path": "\(path ?? "")", "reason": "ships later"}] if left else []})
            else:
                reply = {"ok": False, "error": "unknown command"}
            reply["id"] = request["id"]
            print(json.dumps(reply), flush=True)
        """
        let script = base.appendingPathComponent("helper.py")
        try source.write(to: script, atomically: true, encoding: .utf8)
        return .local(python: "/usr/bin/python3", script: script.path, homes: [])
    }

    private static let question = SessionStatus.waitingInput(prompt: "All pass. Shall I commit?")

    private func freshBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-restart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// `seen(by:)` of the helper above.
    private func seen(
        leavingOut path: String?, times: [TimeInterval] = [0, 10, 20, 30]
    ) async throws -> [(rows: [SessionStatus], alerts: Int, read: Int)] {
        let base = try freshBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let asked = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"All pass. Shall I commit?"}]},"cwd":"/home/v/demo"}"# + "\n"
        let seen = try await seen(
            by: helper(in: base, transcript: asked, leavingOut: path), in: base, restartingAfter: 1, times: times)
        let starts = try String(contentsOf: base.appendingPathComponent("starts"), encoding: .utf8)
        #expect(starts.split(separator: "\n").count == 2, "the test's helper was to be started twice")
        return seen
    }

    /// What the popover has after each of as many polls as there are
    /// `times`, the first few by one helper and the rest by another. Each
    /// poll finds the time given for it.
    private func seen(
        by launch: HelperLaunch, in base: URL, restartingAfter first: Int, times: [TimeInterval]
    ) async throws -> [(rows: [SessionStatus], alerts: Int, read: Int)] {
        let connection = RemoteHostConnection(
            host: RemoteHost(alias: "devbox", watchAs: .everyUser), channel: SSHChannel(launch: launch),
            mirror: RemoteMirror(root: base.appendingPathComponent("mirror")))
        let store = SessionStore(defaults: TestPreferences())
        var alerts = 0
        store.attentionAlertHandler = { _ in alerts += 1 }

        var seen: [(rows: [SessionStatus], alerts: Int, read: Int)] = []
        let polled = AsyncStream.makeStream(of: Void.self), polls = Mutex(0), start = Date.now
        let monitor = RemoteHostMonitor(connection: connection, pause: { _ in
            let polls = await MainActor.run {
                seen.append((store.sessions.map(\.status), alerts, connection.readOwners.count))
                return seen.count
            }
            if polls == first { await connection.channel.shutdown() }
            guard polls >= times.count else { return }
            polled.continuation.yield()
            try? await Task.sleep(for: .seconds(3600))
        }, clock: {
            polls.withLock { poll in
                defer { poll = min(poll + 1, times.count - 1) }
                return start + times[poll]
            }
        })
        let task = Task { await monitor.start(into: store) }
        let limit = Task {
            try? await Task.sleep(for: .seconds(60))
            polled.continuation.finish()
        }
        for await _ in polled.stream { break }
        limit.cancel()
        task.cancel()
        await task.value
        try #require(seen.count >= times.count)
        return Array(seen.prefix(times.count))
    }

    /// The mirror starts empty with every helper, so what the first snapshot
    /// left out was in no copy either: the row went as if its session had
    /// ended, and came back with a second alert for the same question.
    @Test("a question stays up, and is announced once, when a new helper has yet to ship it",
          .enabled(if: pythonAvailable),
          arguments: ["/home/v", "/home/v/.claude", transcript])
    func aQuestionOutlivesARestart(leavingOut path: String) async throws {
        let seen = try await seen(leavingOut: path)
        #expect(seen.map(\.rows) == Array(repeating: [Self.question], count: 4))
        #expect(seen.map(\.alerts) == [1, 1, 1, 1])
        // Nobody read it in the second, so nothing is typed at it then.
        #expect(seen.map(\.read) == [1, 0, 1, 1])
    }

    /// The same with the helper itself, and a home it cannot ship in one
    /// snapshot: it reads twenty megabytes of any one home for each, and
    /// these end in a record of nearly four apiece.
    @Test("a home that takes a new helper two snapshots to ship keeps all its rows", .enabled(if: pythonAvailable))
    func aHeavyHomeKeepsItsRows() async throws {
        let base = try freshBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home/u"), script = try #require(
            Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let project = home.appendingPathComponent(".claude/projects/-demo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let asks = #"{"type":"user","cwd":"/w/demo"}"# + "\n"
            + #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Shall I?"}]},"cwd":"/w/demo","more":""#
            + String(repeating: "x", count: 3_900_000) + "\"}\n"
        for _ in 1...5 {
            try Data(asks.utf8).write(to: project.appendingPathComponent("\(UUID().uuidString.lowercased()).jsonl"))
        }
        let seen = try await seen(
            by: .local(python: "/usr/bin/python3", script: script.path, homes: [home.path]), in: base,
            restartingAfter: 2, times: [0, 10, 20, 30])
        // Some of them wait for the second snapshot, of either helper.
        #expect(seen[0].read < 5 && seen[2].read < 5, "they fit in one, and the test shows nothing")
        #expect(seen[1].read == 5 && seen[3].read == 5)
        #expect(seen.map(\.rows.count) == [seen[0].read, 5, 5, 5])
        #expect(seen.dropFirst().allSatisfy { $0.alerts == 5 && $0.rows.allSatisfy(\.needsAttention) })
    }

    /// A home whose owner has more processes than the helper lists is not
    /// looked at for as long as they do.
    @Test("a row nobody reads any more goes in the end", .enabled(if: pythonAvailable))
    func anUnreadRowGoes() async throws {
        let limit = RemoteDiscovery.maxCarried
        let seen = try await seen(leavingOut: nil, times: [0, 10, limit, limit + 10])
        #expect(seen.map(\.rows) == [[Self.question], [Self.question], [Self.question], []])
        #expect(seen.map(\.read) == [1, 0, 0, 0])
    }
}

/// A host's homes, and the helper's own rule for what it ships of them:
/// nothing for a file it shipped as it stands, and the whole of any other. It
/// forgets a file it did not list.
private struct Host {
    var homes = [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/home/v", user: "v")]
    var files: [String: (text: String, at: Date)] = [:]
    var processes: [RemoteProcessRecord] = []
    private var shipped: [String: Date] = [:]

    /// What it ships next. Whatever lies at or beneath a path in `omitting`
    /// is left out, but for `reached`, the files there it got to before it
    /// was cut short.
    mutating func snapshot(omitting: [String] = [], reached: [String] = []) -> RemoteSnapshot {
        var records: [RemoteFileRecord] = [], next: [String: Date] = [:]
        for (path, file) in files.sorted(by: { $0.key < $1.key }) {
            let left = omitting.contains { path == $0 || path.hasPrefix($0 + "/") }
            guard reached.contains(path) || !left, homes.contains(where: { path.hasPrefix($0.path + "/") }) else { continue }
            let isKnown = shipped[path] == file.at, data = Data(file.text.utf8)
            records.append(RemoteFileRecord(
                path: path, size: data.count, mtime: file.at.timeIntervalSince1970, created: nil, reset: !isKnown,
                chunks: isKnown ? [] : [RemoteChunk(offset: 0, data: data)]))
            next[path] = file.at
        }
        shipped = next
        return RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0, homes: homes,
            files: records, dirs: [], omitted: omitting.map { RemoteOmission(path: $0, reason: "synthetic") },
            warnings: [], processes: processes, processesFailed: false)
    }

    /// Its helper goes, and the next one has shipped nothing.
    mutating func restart() { shipped = [:] }
}

/// The Mac that watches it, from poll to poll, as RemoteHostMonitor does.
@MainActor
private final class Watcher {
    static let hostID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    let mirror: RemoteMirror
    let store = SessionStore(defaults: TestPreferences())
    private(set) var alerts: [UUID] = []
    private(set) var result: RemoteDiscovery.Result!
    private(set) var read: [UUID: String] = [:]
    private var byHome: [String: [AgentTool: [AgentSession]]] = [:]
    private var since: [UUID: Date] = [:]

    init(budget: RemoteMirror.Budget = .standard) {
        mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("remote-unseen-\(UUID().uuidString)"),
            budget: budget)
        store.attentionAlertHandler = { [unowned self] in alerts.append($0.id) }
    }

    func poll(_ snapshot: RemoteSnapshot, at now: Date) throws {
        try mirror.apply(snapshot)
        result = RemoteDiscovery.discover(
            snapshot: snapshot, mirror: mirror, hostID: Self.hostID, hostName: "devbox", now: now)
        let carried = RemoteDiscovery.carryingFrozenHomes(
            result, previous: byHome, existing: store.discoveredRows(host: "devbox"), since: since, now: now)
        (byHome, since, read) = (carried.byHome, carried.since, carried.read)
        for tool in AgentTool.allCases {
            store.sync(tool: tool, host: "devbox", sessions: carried.sessions[tool] ?? [])
        }
    }

    func restart() throws { try mirror.reset() }
    /// Another monitor takes over, with the store as it is.
    func startOver() throws {
        try restart()
        (byHome, since) = ([:], [:])
    }
    func remove() { try? mirror.reset() }

    static func id(_ session: UUID, in home: String = "/home/u") -> UUID {
        RemoteIdentity.sessionID(hostID: hostID, home: home, localID: session)
    }

    func row(_ session: UUID, in home: String = "/home/u") -> AgentSession? {
        store.sessions.first { $0.id == Self.id(session, in: home) }
    }

    func isRead(_ session: UUID, in home: String = "/home/u") -> Bool { read[Self.id(session, in: home)] != nil }
}

/// What a new stream has not shown yet is not looked at, and what it has
/// shown is, whatever else of the home it leaves out and for however long.
@MainActor
@Suite("What a host's stream has not shown yet")
struct RemoteUnseenTests {
    private static let one = UUID(uuidString: "6f1c2a44-0b7e-4d0e-9a51-3c2d8e7f9a10")!
    private static let two = UUID(uuidString: "2b7e1d90-4c3a-4f5e-8d6c-7a8b9c0d1e2f")!
    private static let hour: TimeInterval = 60 * 60

    private func transcript(_ session: UUID, in home: String = "/home/u") -> String {
        "\(home)/.claude/projects/-demo/\(session.uuidString.lowercased()).jsonl"
    }

    private func asks(_ question: String) -> String {
        #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"\#(question)"}]},"cwd":"/w/demo"}"# + "\n"
    }

    private let works = #"{"type":"user","message":{"role":"user","content":"Go on."},"cwd":"/w/demo"}"# + "\n"

    private func process(_ pid: Int, _ comm: String, cwd: String = "/w/demo", user: String = "u", started: Date) -> RemoteProcessRecord {
        RemoteProcessRecord(
            pid: pid, ppid: 1, user: user, comm: comm, args: comm, cwd: cwd, tty: "pts/1", pane: nil, open: [],
            openFailed: false, screen: nil, startedAt: started.timeIntervalSince1970)
    }

    /// Two sessions of one home that ask something, and one of another's.
    private func host(at now: Date) -> Host {
        var host = Host()
        host.files[transcript(Self.one)] = (asks("Shall I?"), now)
        host.files[transcript(Self.two)] = (asks("Which one?"), now)
        host.files[transcript(Self.one, in: "/home/v")] = (works, now)
        return host
    }

    /// Cut short at every poll, and at the same place. What it does ship is
    /// read as it comes, and what it never does is not kept for ever.
    @Test("a home left out for good shows what it ships, and lets go of the rest in time")
    func aHomeLeftOutForGood() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = host(at: start)
        // And one written tomorrow, by the host's word.
        let ahead = UUID()
        host.files[transcript(ahead)] = (works, start + 20 * Self.hour)
        try watcher.poll(host.snapshot(), at: start)
        let before = try #require(watcher.row(Self.two))
        #expect(before.status == .waitingInput(prompt: "Which one?") && watcher.store.sessions.count == 4)

        host.restart()
        try watcher.restart()
        func poll(_ after: TimeInterval) throws {
            try watcher.poll(host.snapshot(omitting: ["/home/u"], reached: [transcript(Self.one)]), at: start + after)
        }
        try poll(10)
        #expect(watcher.row(Self.one)?.status == .waitingInput(prompt: "Shall I?") && watcher.isRead(Self.one))
        #expect(watcher.row(Self.two) == before && !watcher.isRead(Self.two))
        #expect(watcher.isRead(Self.one, in: "/home/v"))

        // The one it reaches goes on, and the other home's session ends.
        host.files[transcript(Self.one)] = (asks("Shall I?") + works, start + 15)
        host.files[transcript(Self.one, in: "/home/v")] = nil
        try poll(20)
        #expect(watcher.row(Self.one)?.status.isActive == true)
        #expect(watcher.row(Self.two) == before)
        #expect(watcher.store.sessions.count == 3)

        host.files[transcript(Self.one)] = (works, start + 7 * Self.hour)
        try poll(8 * Self.hour - 1)
        #expect(watcher.row(Self.two) == before)
        #expect(watcher.row(ahead) != nil)
        try poll(8 * Self.hour + 1)
        #expect(watcher.row(Self.two) == nil, "as quiet as one that would no longer be looked for")
        try poll(8 * Self.hour + 10)
        #expect(watcher.store.sessions.map(\.id) == [Watcher.id(Self.one)])
        #expect(watcher.alerts.count == 2, "each question once")
    }

    @Test("a home the host no longer lists takes its rows with it")
    func aHomeThatIsGone() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = host(at: start)
        try watcher.poll(host.snapshot(), at: start)
        host.restart()
        try watcher.restart()
        try watcher.poll(host.snapshot(omitting: ["/home/u"]), at: start + 10)
        #expect(watcher.store.sessions.count == 3)
        host.homes.removeFirst()
        try watcher.poll(host.snapshot(), at: start + 20)
        #expect(watcher.store.sessions.map(\.remoteHome) == ["/home/v"])
        // Nor do they come back with it, before anything of it is shown.
        host.homes.insert(RemoteHome(path: "/home/u", user: "u"), at: 0)
        try watcher.poll(host.snapshot(omitting: ["/home/u"]), at: start + 30)
        #expect(watcher.store.sessions.map(\.remoteHome) == ["/home/v"])
    }

    /// A monitor that has just started has read nothing yet, and the rows of
    /// the one before it are still up.
    @Test("the rows that are up stand for the reading a new monitor lacks, those of each home for its own")
    func rowsAlreadyUp() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = host(at: start)
        host.files[transcript(Self.two, in: "/home/v")] = (works, start)
        try watcher.poll(host.snapshot(), at: start)
        let before = Dictionary(uniqueKeysWithValues: watcher.store.sessions.map { ($0.id, $0) })
        #expect(before.count == 4)

        host.restart()
        try watcher.startOver()
        // The other home is read, and one of its sessions is over.
        host.files[transcript(Self.two, in: "/home/v")] = nil
        for poll in 1...2 {
            try watcher.poll(
                host.snapshot(omitting: ["/home/u"], reached: [transcript(Self.one)]), at: start + 10 * Double(poll))
            #expect(watcher.store.sessions.count == 3)
            #expect(watcher.isRead(Self.one) && watcher.isRead(Self.one, in: "/home/v"))
            #expect(watcher.row(Self.two) == before[Watcher.id(Self.two)] && !watcher.isRead(Self.two))
        }
        #expect(watcher.alerts.count == 2)
    }

    /// The snapshot that leaves a home's files out still lists its processes.
    @Test("a session that ended meanwhile stops asking, and goes once its home is read")
    func aSessionThatEnded() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = host(at: start)
        for (session, pid) in [(Self.one, 4101), (Self.two, 4102)] {
            let record = "{\"sessionId\":\"\(session.uuidString.lowercased())\",\"pid\":\(pid),\"startedAt\":\(Int(start.timeIntervalSince1970 * 1000))}"
            host.files["/home/u/.claude/sessions/\(pid).json"] = (record, start)
            host.processes.append(process(pid, "claude", started: start - 600))
        }
        try watcher.poll(host.snapshot(), at: start)
        let before = try #require(watcher.row(Self.one))
        #expect(before.pid == 4101 && before.processAlive)

        host.restart()
        try watcher.restart()
        host.processes.removeAll { $0.pid == 4102 }
        // Its number went to somebody else's agent, and to another program.
        host.processes.append(process(4102, "claude", user: "v", started: start))
        host.processes.append(process(4102, "codex", started: start))
        try watcher.poll(host.snapshot(omitting: ["/home/u"]), at: start + 10)
        #expect(watcher.row(Self.one) == before)
        let ended = try #require(watcher.row(Self.two))
        #expect(ended.status == .idle && !ended.processAlive && ended.pid == nil)

        host.files[transcript(Self.two)] = nil
        try watcher.poll(host.snapshot(), at: start + 20)
        #expect(watcher.row(Self.two) == nil)
        #expect(watcher.row(Self.one)?.status == before.status && watcher.isRead(Self.one))
        #expect(watcher.alerts.count == 2)
    }

    /// Whatever a snapshot leaves out, it says which conversations are open.
    @Test("an Antigravity conversation its process has left is over")
    func anAntigravityConversationThatWasLeft() throws {
        let start = Date.now, watcher = Watcher(), agy = "/home/u/.gemini/antigravity-cli/"
        defer { watcher.remove() }
        func open(_ conversation: String) -> RemoteProcessRecord {
            RemoteProcessRecord(
                pid: 70, ppid: 1, user: "u", comm: "agy", args: "agy", cwd: "/w/demo", tty: "pts/1", pane: nil,
                open: [agy + "presence/\(conversation).lock"], openFailed: false, screen: nil)
        }
        var host = Host()
        host.files[agy + "history.jsonl"] = (
            "{\"conversationId\":\"c1\",\"workspace\":\"/w/demo\",\"display\":\"Go on.\",\"timestamp\":\(Int(start.timeIntervalSince1970 * 1000))}\n", start)
        host.processes = [open("c1")]
        try watcher.poll(host.snapshot(), at: start)
        #expect(watcher.row(StableID.uuid(for: "c1"))?.status.isActive == true)
        host.restart()
        try watcher.restart()
        host.processes = [open("c2")]
        try watcher.poll(host.snapshot(omitting: ["/home/u"]), at: start + 10)
        let left = try #require(watcher.row(StableID.uuid(for: "c1")))
        #expect(left.status == .idle && !left.processAlive && left.pid == nil)
        #expect(watcher.row(StableID.uuid(for: "c2"))?.processAlive == true)
    }

    /// A transcript that ends in one record of more than four megabytes, say,
    /// is left out until the next is written.
    @Test("one file left out for good keeps its own row, and no other")
    func oneFileLeftOut() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = host(at: start)
        try watcher.poll(host.snapshot(), at: start)
        host.restart()
        try watcher.restart()
        host.files[transcript(Self.two)] = nil
        for poll in 1...3 {
            try watcher.poll(host.snapshot(omitting: [transcript(Self.one)]), at: start + 10 * Double(poll))
            #expect(watcher.row(Self.one)?.status == .waitingInput(prompt: "Shall I?") && !watcher.isRead(Self.one))
            #expect(watcher.row(Self.two) == nil, "its file is gone, and nothing else could be it")
        }
        #expect(watcher.alerts.count == 2)
    }

    /// Once a stream has shown a home, what it leaves out later is here in
    /// an older copy, and the rows are read from that as ever.
    @Test("what a stream has shown is read from the copy that is kept")
    func laterOnTheStream() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = host(at: start)
        let rollout = "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(Self.one.uuidString.lowercased()).jsonl"
        let other = "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(Self.two.uuidString.lowercased()).jsonl"
        for (path, id) in [(rollout, Self.one), (other, Self.two)] {
            host.files[path] = (CodexLines.meta(id: id.uuidString.lowercased(), session: id.uuidString.lowercased()) + "\n"
                + CodexLines.ended + "\n", start)
        }
        // All of Claude's state is shown, and part of Codex's.
        var next = host.snapshot(omitting: ["/home/u/.codex"], reached: [rollout])
        try watcher.poll(next, at: start)
        #expect(watcher.mirror.unseen(by: next) == ["/home/u": ["/home/u/.codex"]])
        // Left out whole now, it is as before: only the rest of Codex's never was.
        next = host.snapshot(omitting: ["/home/u"])
        try watcher.poll(next, at: start + 10)
        #expect(watcher.mirror.unseen(by: next) == ["/home/u": ["/home/u/.codex"]])
        #expect(watcher.isRead(Self.one) && watcher.isRead(Self.two), "read from the copies kept")
        #expect(watcher.result.unseen["/home/u"]?.keys.map { $0 } == [.codex])
        // Shown whole once, and then left out again.
        next = host.snapshot()
        try watcher.poll(next, at: start + 20)
        #expect(watcher.mirror.unseen(by: next).isEmpty)
        for left in ["/home/u", "/home/u/.codex", rollout] {
            next = host.snapshot(omitting: [left])
            try watcher.poll(next, at: start + 30)
            #expect(watcher.mirror.unseen(by: next).isEmpty, "\(left)")
        }
        // A new stream has shown nothing.
        host.restart()
        try watcher.restart()
        next = host.snapshot(omitting: ["/home/u"], reached: [transcript(Self.one), rollout])
        try watcher.poll(next, at: start + 40)
        #expect(watcher.mirror.unseen(by: next) == ["/home/u": ["/home/u"]])
        // Of a snapshot that is not the newest here it says nothing.
        #expect(watcher.mirror.unseen(by: host.snapshot(omitting: ["/home/u"])).isEmpty)
    }

    /// The helper counts a file as here once it has sent it. One this Mac
    /// has no room for, or takes out to make room, is not here either.
    @Test("a file this Mac let go of is one it has not been shown")
    func aFileLetGo() throws {
        let start = Date.now
        let watcher = Watcher(budget: RemoteMirror.Budget(allocatedBytes: 600 * 1024, entries: 1000))
        defer { watcher.remove() }
        var host = host(at: start)
        let filler = String(repeating: "x", count: 200 * 1024) + "\n"
        host.files[transcript(Self.one)] = (filler + asks("Shall I?"), start - 60)
        host.files[transcript(Self.two)] = (filler + asks("Which one?"), start)
        try watcher.poll(host.snapshot(), at: start)
        #expect(watcher.isRead(Self.one) && watcher.isRead(Self.two))
        // The other home grows, and this one gives up its oldest file.
        host.files[transcript(Self.one, in: "/home/v")] = (filler + works, start + 5)
        let next = host.snapshot()
        try watcher.poll(next, at: start + 10)
        #expect(watcher.mirror.unseen(by: next) == ["/home/u": [transcript(Self.one)]], "the test's budget no longer makes one go")
        #expect(watcher.row(Self.one)?.status == .waitingInput(prompt: "Shall I?") && !watcher.isRead(Self.one))
        #expect(watcher.isRead(Self.two))
    }

    /// Whoever owns a home decides what sessions it lists, and may have the
    /// rest of it left out at every poll. With a connection that keeps
    /// breaking, each poll finds others and misses all there were.
    @Test("a home that lists others each time, and is never shown whole, adds up to no more rows than one may have")
    func carriedRowsAreBounded() throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = Host(), known = Set<UUID>()
        for poll in 0..<4 {
            let time = start + 10 * Double(poll)
            host.restart()
            try watcher.restart()
            host.files = Dictionary(uniqueKeysWithValues: (0..<300).map {
                (transcript(StableID.uuid(for: "\(poll)-\($0)")), (works, time))
            })
            try watcher.poll(host.snapshot(omitting: ["/home/u"], reached: Array(host.files.keys)), at: time)
            known.formUnion(host.files.keys.map { Watcher.id(UUID(uuidString: String($0.suffix(42).dropLast(6)))!) })
            let rows = Set(watcher.store.sessions.map(\.id))
            #expect(rows.count == min(300 * (poll + 1), RemoteDiscovery.maxSessionsPerToolAndHome))
            #expect(rows.isSubset(of: known), "poll \(poll): \(rows.subtracting(known).count) unknown")
            #expect(watcher.read.count == 300, "poll \(poll): \(watcher.read.count)")
        }
    }

    // MARK: Read in part

    /// Grok's prompt is in one file, which call it is about in another, and
    /// that the session is open at all in a third.
    @Test("a Grok prompt stays up while a new helper has yet to ship part of its session",
          arguments: GrokHost.File.allCases)
    func aGrokPromptStaysUp(file: GrokHost.File) throws {
        let start = Date.now, watcher = Watcher()
        defer { watcher.remove() }
        var host = GrokHost()
        host.ask("make test")
        try watcher.poll(host.snapshot(), at: start)
        let before = try #require(watcher.store.sessions.first)
        #expect(before.status.needsAttention && before.processAlive)

        // Its helper goes: the next one forgets all it shipped.
        _ = host.snapshot(omitting: Set(GrokHost.File.allCases))
        try watcher.restart()
        for poll in 1...2 {
            try watcher.poll(host.snapshot(omitting: [file]), at: start + 10 * Double(poll))
            let row = try #require(watcher.store.sessions.first)
            #expect(row.id == before.id && row.status.needsAttention && row.processAlive, "poll \(poll)")
            // The request itself is told from the calls, and without them the
            // row says that it cannot be shown.
            if file != .updates { #expect(row == before && watcher.read.isEmpty, "poll \(poll)") }
            #expect(watcher.result.vouched.isEmpty)
        }
        // What never comes is not waited for: the rest is worth more by then.
        try watcher.poll(host.snapshot(omitting: [file]), at: start + RemoteDiscovery.maxCarriedOverPart + 11)
        let late = try #require(watcher.store.sessions.first)
        #expect(late.status.needsAttention == [.updates, .summary].contains(file))

        try watcher.poll(host.snapshot(), at: start + 700)
        #expect(watcher.store.sessions.first?.status == before.status)
        #expect(watcher.read == [before.id: "u"] && watcher.result.vouched == [before.id])
        #expect(watcher.alerts == [before.id])
    }

    private func unseen(_ paths: [String], home: String = "/home/u", processes: [RemoteProcessRecord] = []) -> [AgentTool: RemoteUnseen] {
        let facts = RemoteProcessFacts(
            processes: processes, failed: false, mirror: RemoteMirror(root: URL(fileURLWithPath: "/nowhere")))
        return RemoteUnseen.byTool(paths, of: home, processes: facts) { $0 }
    }

    /// What is told of a session by files that were read is not put aside for
    /// an earlier word on it.
    @Test("only what the missing file would have said is missing")
    func onlyWhatTheMissingFileSays() {
        let start = Date.now, id = StableID.uuid(for: "c1")
        let prompt = SessionStatus.waitingApproval(command: "make test"), question = SessionStatus.waitingInput(prompt: "Which?")
        let working = SessionStatus.working(activity: "Working…")
        func row(_ tool: AgentTool, _ status: SessionStatus, at date: Date = start, alive: Bool = true) -> AgentSession {
            AgentSession(
                id: id, tool: tool, projectName: "demo", projectPath: URL.workingDirectory("/w/demo"), status: status,
                lastActivityAt: date, pid: 70, processAlive: alive)
        }
        let agents = ["grok", "agy", "kimi-code", "opencode", "claude"].map { process(70, $0, started: start) }
        func isCutShort(
            _ tool: AgentTool, without path: String, now: SessionStatus = working, was: SessionStatus,
            wasAlive: Bool = true, at date: Date = start, alive: Bool = true, running: [RemoteProcessRecord]? = nil
        ) -> Bool {
            let found = row(tool, now, at: date, alive: alive), earlier = row(tool, was, alive: wasAlive)
            let kept = unseen(["/home/u/" + path], processes: running ?? agents)[tool]?
                .kept(of: [earlier], beside: [found], now: start)
            return kept?.cutShort == [earlier.id: earlier]
        }
        let grok = ".grok/sessions/p/c1/", agy = ".gemini/antigravity-cli/", kimi = ".kimi-code/sessions/wd/c1/"
        #expect(isCutShort(.grokBuild, without: grok + "events.jsonl", was: prompt))
        #expect(!isCutShort(.grokBuild, without: grok + "events.jsonl", was: question))
        #expect(!isCutShort(.grokBuild, without: grok + "updates.jsonl", was: prompt))
        #expect(isCutShort(.grokBuild, without: grok + "updates.jsonl", was: question))
        #expect(isCutShort(.antigravity, without: agy + "conversations/c1.db", was: prompt))
        #expect(isCutShort(.antigravity, without: agy + "conversations/c1.db-wal", was: question))
        #expect(!isCutShort(.antigravity, without: agy + "brain/c1/.system_generated/logs/transcript.jsonl", was: prompt))
        #expect(isCutShort(.antigravity, without: agy + "brain/c1/.system_generated/logs/transcript.jsonl", was: question))
        #expect(isCutShort(.kimiCode, without: kimi + "agents/main/wire.jsonl", was: question))
        #expect(!isCutShort(.kimiCode, without: kimi + "state.json", was: question))
        #expect(isCutShort(.openCode, without: ".local/share/opencode/opencode.db-wal", was: question))
        // Another session's file says nothing of this one.
        #expect(!isCutShort(.grokBuild, without: ".grok/sessions/p/c2/events.jsonl", was: prompt))
        // Which process has which session is in a file of its own.
        for (tool, path) in [(AgentTool.grokBuild, ".grok/active_sessions.json"), (.claudeCode, ".claude/sessions/70.json"),
                             (.claudeCode, ".claude-work/sessions")] {
            #expect(isCutShort(tool, without: path, now: .idle, was: working, alive: false))
            #expect(!isCutShort(tool, without: path, was: prompt), "it is seen to be open")
        }
        // A later word, a question of its own and a process that is gone all
        // stand against the earlier reading.
        #expect(!isCutShort(.grokBuild, without: grok + "events.jsonl", was: prompt, at: start + 1))
        #expect(!isCutShort(.grokBuild, without: grok + "events.jsonl", now: question, was: prompt))
        #expect(!isCutShort(.grokBuild, without: grok + "events.jsonl", was: prompt, running: []))
        #expect(!isCutShort(.grokBuild, without: grok + "events.jsonl", was: prompt, wasAlive: false))
        // A question put earlier is told from the transcript alone.
        #expect(!isCutShort(.claudeCode, without: ".claude/projects/p/\(id.uuidString).jsonl", was: question))
    }

    @Test("what was left out is told to the sessions it may be", arguments: [
        ("", AgentTool.allCases, true, true),
        (".claude", [.claudeCode], true, true), (".claude-work/projects", [.claudeCode], true, false),
        (".claude/projects/p", [.claudeCode], true, false), (".claude/sessions/70.json", [.claudeCode], false, true),
        (".codex", [.codex], true, false), (".codex/sessions/2026/08/01/rollout-x.jsonl", [.codex], true, false),
        (".kimi-code/session_index.jsonl", [.kimiCode], true, false), (".bearcode/sessions/wd", [.bearCode], true, false),
        (".local/share/opencode/opencode.db", [.openCode], true, true),
        (".grok", [.grokBuild], true, true), (".grok/sessions/p", [.grokBuild], true, false),
        (".grok/active_sessions.json", [.grokBuild], false, true),
        (".gemini/antigravity-cli", [.antigravity], true, false), (".gemini/antigravity-cli/history.jsonl", [.antigravity], true, false),
        (".swarmbar/x", [], false, false),
    ] as [(String, [AgentTool], Bool, Bool)])
    func whatWasLeftOutMayBe(path: String, tools: [AgentTool], hides: Bool, isShared: Bool) {
        for home in ["/home/u", "/home/u/", "/srv/homes/u"] {
            let found = unseen([home + "/" + path], home: home)
            #expect(Set(found.keys) == Set(tools))
            for tool in found.values {
                #expect(tool.mayHideRows == hides && tool.isShared == isShared && tool.rows.isEmpty)
            }
        }
    }

    @Test("a session's own file is told to it alone")
    func whoseAFileIs() {
        let id = Self.one.uuidString.lowercased(), hashed = StableID.uuid(for: id)
        let paths = [
            (".claude/projects/p/\(id).jsonl", AgentTool.claudeCode, Self.one), (".grok/sessions/p/\(id)/summary.json", .grokBuild, Self.one),
            (".grok/sessions/p/s1/events.jsonl", .grokBuild, StableID.uuid(for: "s1")), (".kimi-code/sessions/wd/\(id)/state.json", .kimiCode, hashed),
            (".bearcode/sessions/wd/\(id)", .bearCode, hashed), (".gemini/antigravity-cli/conversations/\(id).db", .antigravity, hashed),
            (".gemini/antigravity-cli/conversations/\(id).db-wal", .antigravity, hashed),
        ]
        for (path, tool, row) in paths {
            let found = unseen(["/home/u/" + path])
            #expect(found.keys.map { $0 } == [tool])
            #expect(found[tool]?.rows.keys.map { $0 } == [row], "\(path)")
            #expect(found[tool]?.mayHideRows == false && found[tool]?.isShared == false, "\(path)")
        }
        // None of these makes a row.
        for path in [".claude/projects/p/notes.jsonl", ".claude/projects/p/\(id).json", ".grok/sessions/p/\(id)/subagents/x"] {
            #expect(unseen(["/home/u/" + path]).values.allSatisfy { $0.rows.isEmpty && !$0.mayHideRows && !$0.isShared }, "\(path)")
        }
    }

    /// The home's owner decides how many there are to go through.
    @Test("with no time to tell one from another, they may be anybody's")
    func noTimeToTell() {
        let facts = RemoteProcessFacts(
            processes: [], failed: false, mirror: RemoteMirror(root: URL(fileURLWithPath: "/nowhere")))
        var looks = 0
        let found = RemoteUnseen.byTool(
            Array(repeating: "/home/u/.codex/x", count: 100), of: "/home/u", processes: facts,
            isOut: { looks += 1; return looks > 3 }) { $0 }
        #expect(looks == 4)
        #expect(Set(found.keys) == Set(AgentTool.allCases) && found.values.allSatisfy { $0.mayHideRows && $0.isShared })
    }

    // MARK: Homes that are not looked at at all

    /// A user with too many processes for the helper to list, or a home that
    /// shares its place in the mirror with another, can stay so for good.
    @Test("a row nobody has read for eight hours goes, whatever kept it from being read")
    func noRowStandsForEver() {
        let start = Date.now
        func row(_ tool: AgentTool, _ name: String, at date: Date) -> AgentSession {
            AgentSession(
                id: StableID.uuid(for: name), tool: tool, projectName: name, status: .waitingInput(prompt: "?"),
                lastActivityAt: date, pid: 7, processAlive: true, host: "devbox", remoteHome: "/home/u")
        }
        // Quiet since the day before, and open all along: Antigravity's rows
        // are listed for as long as their process runs.
        let recorded = row(.antigravity, "a", at: start - 24 * Self.hour), showing = row(.codex, "c", at: start)
        let frozen = RemoteDiscovery.Result(
            sessions: [:], warnings: [], processesFailed: false, unverifiedTools: [],
            frozenHomes: ["/home/u"], listedHomes: ["/home/u"])
        var byHome: [String: [AgentTool: [AgentSession]]] = ["/home/u": [.antigravity: [recorded]]]
        var since: [UUID: Date] = [:], existing = [showing]
        for (after, stands) in [(0, true), (Self.hour, true), (8 * Self.hour - 1, true), (8 * Self.hour, false), (9 * Self.hour, false)] {
            let carried = RemoteDiscovery.carryingFrozenHomes(
                frozen, previous: byHome, existing: existing, since: since, now: start + after)
            #expect(carried.sessions[.antigravity] ?? [] == (stands ? [recorded] : []), "after \(after) s")
            #expect(carried.sessions[.codex] ?? [] == (stands ? [showing] : []), "after \(after) s")
            #expect(carried.since == (stands ? [recorded.id: start, showing.id: start] : [:]))
            (byHome, since) = (carried.byHome, carried.since)
            existing = carried.sessions[.codex] ?? []
        }
        // A look that failed altogether in between has read nothing either.
        let failed = RemoteDiscovery.Result(
            sessions: [:], warnings: [], processesFailed: true, unverifiedTools: Set(AgentTool.allCases),
            listedHomes: ["/home/u"])
        (byHome, since) = (["/home/u": [.antigravity: [recorded]]], [:])
        for half in 0..<20 {
            let now = start + Double(half) * Self.hour / 2
            let carried = RemoteDiscovery.carryingFrozenHomes(
                half % 2 == 0 ? frozen : failed, previous: byHome, since: since, now: now)
            (byHome, since) = (carried.byHome, carried.since)
            #expect((byHome["/home/u"]?[.antigravity] ?? []).isEmpty == (half >= 16), "after \(half) half hours")
        }
        // Read once in between, it is counted from then.
        let once = RemoteDiscovery.Result(
            sessions: [.antigravity: [recorded]], warnings: [], processesFailed: false, unverifiedTools: [],
            byHome: ["/home/u": [.antigravity: [recorded]]], listedHomes: ["/home/u"])
        let read = RemoteDiscovery.carryingFrozenHomes(once, previous: [:], since: [recorded.id: start], now: start + 7 * Self.hour)
        #expect(read.since.isEmpty)
        let later = RemoteDiscovery.carryingFrozenHomes(frozen, previous: read.byHome, since: read.since, now: start + 14 * Self.hour)
        #expect(later.sessions[.antigravity] == [recorded])
    }

    @Test("whether a row's process has gone is told as its tool's sessions are matched")
    func whatEndsARow() {
        let start = Date.now
        func hasEnded(_ tool: AgentTool, pid: pid_t? = 70, at path: String? = "/w/demo", alive: Bool = true, _ running: (Int, String, String)...) -> Bool {
            RemoteProcessFacts(
                processes: running.map { process($0.0, $0.1, cwd: $0.2, started: start) }, failed: false,
                mirror: RemoteMirror(root: URL(fileURLWithPath: "/nowhere")))
                .hasEnded(tool)(AgentSession(
                    tool: tool, projectName: "demo", projectPath: path.map(URL.workingDirectory), status: .idle, pid: pid,
                    processAlive: alive))
        }
        for (tool, comm) in [(AgentTool.claudeCode, "claude"), (.codex, "codex"), (.grokBuild, "grok"), (.antigravity, "agy")] {
            #expect(!hasEnded(tool, (70, comm, "/elsewhere")))
            #expect(hasEnded(tool, (71, comm, "/w/demo"), (70, "kimi", "/w/demo")))
            #expect(!hasEnded(tool, pid: nil), "with no pid nothing says")
            #expect(!hasEnded(tool, alive: false), "it was not known to run")
        }
        // The last one is BearCode as node runs it, told by its command line.
        for (tool, comm) in [(AgentTool.kimiCode, "kimi"), (.kimiCode, "kimi-code"), (.bearCode, "bearcode"), (.openCode, "opencode"),
                             (.bearCode, "node /opt/" + KimiMonitor.BearCode.commandPattern)] {
            #expect(!hasEnded(tool, (71, comm, "/w/demo")), "another of its directory is as good")
            #expect(hasEnded(tool, (70, comm, "/elsewhere"), (71, "claude", "")))
            #expect(!hasEnded(tool, (70, comm, "/elsewhere"), (71, comm, "")), "nobody could see where that one is")
            #expect(!hasEnded(tool, at: nil))
        }
    }
}
