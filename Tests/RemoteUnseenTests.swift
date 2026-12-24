import Foundation
import SQLite3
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
    var files: [String: (data: Data, at: Date)] = [:]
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
            let isKnown = shipped[path] == file.at
            records.append(RemoteFileRecord(
                path: path, size: file.data.count, mtime: file.at.timeIntervalSince1970, created: nil, reset: !isKnown,
                chunks: isKnown ? [] : [RemoteChunk(offset: 0, data: file.data)]))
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
    private(set) var alerts: [UUID] = [], announced: [SessionStatus] = []
    private(set) var result: RemoteDiscovery.Result!
    private(set) var read: [UUID: String] = [:]
    private var byHome: [String: [AgentTool: [AgentSession]]] = [:]
    private var since: [UUID: Date] = [:]

    init(budget: RemoteMirror.Budget = .standard) {
        mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("remote-unseen-\(UUID().uuidString)"),
            budget: budget)
        store.attentionAlertHandler = { [unowned self] in
            alerts.append($0.id)
            announced.append($0.status)
        }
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

    private func asks(_ question: String) -> Data {
        Data((#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"\#(question)"}]},"cwd":"/w/demo"}"# + "\n").utf8)
    }

    private let works = Data((#"{"type":"user","message":{"role":"user","content":"Go on."},"cwd":"/w/demo"}"# + "\n").utf8)

    private func process(_ pid: Int, _ comm: String, cwd: String = "/w/demo", user: String = "u", started: Date) -> RemoteProcessRecord {
        RemoteProcessRecord(
            pid: pid, ppid: 1, user: user, comm: comm, args: comm, cwd: cwd, tty: "pts/1", pane: nil, open: [],
            openFailed: false, startedAt: started.timeIntervalSince1970)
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

        // One that is read is let go after half an hour in which nothing came
        // of it, and so is this.
        try poll(1790)
        #expect(watcher.row(Self.two) == before)
        try poll(1810)
        #expect(watcher.row(Self.two)?.status == .idle)

        host.files[transcript(Self.one)] = (works, start + 7 * Self.hour)
        try poll(8 * Self.hour - 1)
        #expect(watcher.row(Self.two)?.lastActivityAt == before.lastActivityAt)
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
            host.files["/home/u/.claude/sessions/\(pid).json"] = (Data(record.utf8), start)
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
                open: [agy + "presence/\(conversation).lock"], openFailed: false)
        }
        var host = Host()
        host.files[agy + "history.jsonl"] = (
            Data("{\"conversationId\":\"c1\",\"workspace\":\"/w/demo\",\"display\":\"Go on.\",\"timestamp\":\(Int(start.timeIntervalSince1970 * 1000))}\n".utf8), start)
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
            let id = id.uuidString.lowercased()
            host.files[path] = (Data((CodexLines.meta(id: id, session: id) + "\n" + CodexLines.ended + "\n").utf8), start)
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
        let filler = Data(repeating: UInt8(ascii: "x"), count: 200 * 1024) + Data("\n".utf8)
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
        // Nothing that is here says otherwise, however long it takes.
        try watcher.poll(host.snapshot(omitting: [file]), at: start + 7 * Self.hour)
        #expect(watcher.store.sessions.first?.status.needsAttention == true)

        try watcher.poll(host.snapshot(), at: start + 7 * Self.hour + 10)
        #expect(watcher.store.sessions.first?.status == before.status)
        #expect(watcher.read == [before.id: "u"] && watcher.result.vouched == [before.id])
        #expect(watcher.alerts == [before.id])
    }

    /// What `paths` left out are, of a home of which `here` is what the
    /// mirror has.
    private func unseen(
        _ paths: [String], home: String = "/home/u", here: [String: String] = [:], processes: [RemoteProcessRecord] = [],
        isOut: () -> Bool = { false }
    ) throws -> [AgentTool: RemoteUnseen] {
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("remote-unseen-\(UUID().uuidString)"))
        defer { try? mirror.reset() }
        let local = try #require(mirror.local(home))
        for (path, text) in here {
            let file = local.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let facts = RemoteProcessFacts(processes: processes, failed: false, mirror: mirror)
        return RemoteUnseen.byTool(paths, of: home, at: local, processes: facts, isOut: isOut) { $0 }
    }

    /// What is told of a session by files that are here is not put aside for
    /// an earlier word on it, though its home was left out.
    @Test("only what a file that is not here would have said is open")
    func onlyWhatTheMissingFileSays() throws {
        let start = Date.now, id = StableID.uuid(for: "c1")
        let prompt = SessionStatus.waitingApproval(command: "make test"), question = SessionStatus.waitingInput(prompt: "Which?")
        let working = SessionStatus.working(activity: "Working…"), done = SessionStatus.done(summary: "Tidied.")
        let agents = ["grok", "agy", "kimi-code", "opencode", "claude"].map { comm in
            var agent = process(70, comm, started: start - 60)
            if comm == "agy" {
                agent = RemoteProcessRecord(
                    pid: 70, ppid: 1, user: "u", comm: comm, args: comm, cwd: "/w/demo", tty: "pts/1", pane: nil,
                    open: ["c1", "c2"].map { "/home/u/.gemini/antigravity-cli/presence/\($0).lock" }, openFailed: false)
            }
            return agent
        }
        let grok = ".grok/sessions/p/c1/", kimi = ".kimi-code/sessions/wd/c1/", database = ".local/share/opencode/opencode.db"
        let agy = ".gemini/antigravity-cli/", transcript = agy + "brain/c1/.system_generated/logs/transcript.jsonl"
        let list = ".grok/active_sessions.json", record = ".claude/sessions/70.json"
        // The 19th byte of a database is 2 when it keeps its newest in a log.
        let logged = String(repeating: "\u{1}", count: 18) + "\u{2}"
        let files = [
            list: "[{\"session_id\":\"c1\",\"pid\":70,\"opened_at\":\(start.timeIntervalSince1970)}]", record: "{}",
            grok + "summary.json": "", grok + "events.jsonl": "", grok + "updates.jsonl": "",
            kimi + "state.json": "", kimi + "agents/main/wire.jsonl": "", database: logged, database + "-wal": "",
            agy + "conversations/c1.db": logged, agy + "conversations/c1.db-wal": "", transcript: "",
            // Another session, of which next to nothing is here.
            ".grok/sessions/p/c2/summary.json": "", ".kimi-code/sessions/wd/c2/state.json": "",
        ]
        typealias Reading = (status: SessionStatus, alive: Bool, date: Date)
        /// What the row says when it said `was` and is now read as `now`.
        func says(
            _ tool: AgentTool, without path: String, was: SessionStatus, now: SessionStatus = working, wasAlive: Bool = true,
            at: Date = start, alive: Bool = true, isTurn: Bool = false, look: Date? = nil, kept since: Date = start + 60,
            running: [RemoteProcessRecord]? = nil
        ) throws -> Reading {
            func row(_ status: SessionStatus, _ date: Date, _ alive: Bool, _ event: String?) -> AgentSession {
                AgentSession(
                    id: id, tool: tool, projectName: "demo", projectPath: URL.workingDirectory("/w/demo"), status: status,
                    lastActivityAt: date, pid: alive ? 70 : nil, processAlive: alive, attentionEventID: event)
            }
            var here = files
            here[path] = nil
            let earlier = row(was, start, wasAlive, isTurn ? "step:1" : nil), found = row(now, at, alive, nil)
            let kept = try #require(try unseen(["/home/u"], here: here, processes: running ?? agents)[tool])
                .kept(
                    of: [earlier], beside: [found], tool: tool, now: look ?? start + 60, since: [id: since],
                    stands: { _ in true })
            #expect(kept.rows.count == 1)
            let whole = kept.rows.first ?? found
            // Only a question, or a process, that was not read keeps a row
            // from taking a reply.
            let isUnread = whole.status != now && whole.status.needsAttention || whole.processAlive != alive
            #expect(kept.unread == (isUnread ? [id] : []))
            #expect((whole.pid == 70) == whole.processAlive)
            return (whole.status, whole.processAlive, whole.lastActivityAt)
        }
        #expect(try says(.grokBuild, without: grok + "events.jsonl", was: prompt).status == prompt)
        #expect(try says(.grokBuild, without: grok + "events.jsonl", was: question).status == working)
        #expect(try says(.grokBuild, without: grok + "updates.jsonl", was: prompt).status == working)
        #expect(try says(.grokBuild, without: grok + "updates.jsonl", was: question).status == question)
        #expect(try says(.grokBuild, without: grok + "updates.jsonl", was: done).status == done)
        #expect(try says(.grokBuild, without: grok + "summary.json", was: prompt).status == working)
        for file in ["c1.db", "c1.db-wal"] {
            #expect(try says(.antigravity, without: agy + "conversations/" + file, was: prompt).status == prompt)
            #expect(try says(.antigravity, without: agy + "conversations/" + file, was: question).status == question)
            #expect(try says(.antigravity, without: agy + "conversations/" + file, was: question, isTurn: true).status == working)
        }
        #expect(try says(.antigravity, without: transcript, was: prompt).status == working)
        #expect(try says(.antigravity, without: transcript, was: question).status == working)
        #expect(try says(.antigravity, without: transcript, was: question, isTurn: true).status == question)
        #expect(try says(.kimiCode, without: kimi + "agents/main/wire.jsonl", was: question).status == question)
        #expect(try says(.kimiCode, without: kimi + "state.json", was: question).status == working)
        for file in [database, database + "-wal"] {
            #expect(try says(.openCode, without: file, was: question).status == question)
            // The one here is older, and so is what it asks.
            #expect(try says(.openCode, without: file, was: working, now: question, at: start - 9).status == working)
        }
        // With all of it here, the earlier reading is of no account.
        for tool in [AgentTool.grokBuild, .antigravity, .kimiCode, .openCode] {
            for was in [prompt, question, done] { #expect(try says(tool, without: ".x", was: was).status == working, "\(tool)") }
        }

        // Which process has which session is in a file of its own.
        for (tool, path) in [(AgentTool.grokBuild, list), (.claudeCode, record)] {
            #expect(try says(tool, without: path, was: working, now: .idle, alive: false).alive)
            #expect(try !says(tool, without: ".x", was: working, now: .idle, alive: false).alive, "it says who has it, and not this one")
            #expect(try !says(tool, without: path, was: working, now: .idle, alive: false, running: []).alive)
            #expect(try !says(tool, without: path, was: working, now: .idle, wasAlive: false, alive: false).alive)
        }
        // Grok's list is what the rest is looked at for, and Claude's is not.
        #expect(try says(.grokBuild, without: list, was: prompt, now: .idle, alive: false).status == prompt)
        #expect(try says(.claudeCode, without: record, was: question, now: working, at: start + 1, alive: false) == (working, true, start + 1))

        // A question of its own, a call that is running and a process that is
        // gone all stand against the earlier reading. So does a later time,
        // once what it is the time of has had long enough to come.
        let events = grok + "events.jsonl", wire = kimi + "agents/main/wire.jsonl", doubt: TimeInterval = 10 * 60, late = start + 60 + doubt
        for (tool, path, was, then) in [
            (AgentTool.grokBuild, events, prompt, working), (.kimiCode, wire, question, working),
            (.antigravity, agy + "conversations/c1.db", prompt, working),
            (.openCode, database + "-wal", question, .working(activity: DiscoveryContext.notLookedAt)),
        ] {
            #expect(try says(tool, without: path, was: was, at: start + 1) == (was, true, start), "\(tool)")
            #expect(try says(tool, without: path, was: was, at: start + 1, look: late - 1).status == was, "\(tool)")
            #expect(try says(tool, without: path, was: was, at: start + 1, look: late).status == then, "\(tool)")
            #expect(try says(tool, without: path, was: was, look: late).status == was, "\(tool)")
            // Nothing else that it said is worth the doubt.
            #expect(try says(tool, without: path, was: done, at: start + 1).status == then, "\(tool)")
        }
        #expect(try says(.grokBuild, without: events, was: prompt, now: question).status == question)
        #expect(try says(.grokBuild, without: events, was: prompt, running: []).status == working)
        #expect(try says(.grokBuild, without: events, was: prompt, wasAlive: false).status == working)
        let runs = SessionStatus.runningTool(activity: "Running tests")
        #expect(try says(.antigravity, without: transcript, was: question, now: runs, isTurn: true).status == runs)
        #expect(try says(.antigravity, without: agy + "conversations/c1.db", was: prompt, now: runs).status == prompt)
        // An old database may say that one is, or ask something, over a turn
        // that has ended. The transcript has something newer if it goes on.
        for now in [runs, prompt] {
            let log = agy + "conversations/c1.db-wal"
            #expect(try says(.antigravity, without: log, was: question, now: now, isTurn: true) == (question, true, start))
            #expect(try says(.antigravity, without: log, was: question, now: now, at: start + 1, isTurn: true).status
                == .working(activity: DiscoveryContext.notLookedAt))
        }
        // And its reader's own patience, for the ones that have any. What an
        // old database says is no better for that.
        for (tool, path, then) in [(AgentTool.kimiCode, wire, working), (.openCode, database, .idle), (.grokBuild, grok + "updates.jsonl", question)] {
            #expect(try says(tool, without: path, was: question, look: start + 1799).status == question)
            #expect(try says(tool, without: path, was: question, look: start + 1801).status == then)
        }

        // With nothing here that dates an Antigravity row, it has the time of
        // the look, and that is not when it did anything.
        let look = start + 60
        #expect(try says(.antigravity, without: transcript, was: question, at: look, isTurn: true) == (question, true, start))
        #expect(try says(.antigravity, without: transcript, was: prompt, now: prompt, at: look) == (prompt, true, start), "the same, still up")
        #expect(try says(.antigravity, without: transcript, was: prompt, now: question, at: look) == (question, true, look), "another")
        #expect(try says(.antigravity, without: transcript, was: question, at: start + 9, isTurn: true).status == working, "a prompt since")
        #expect(try says(.antigravity, without: transcript, was: question, at: start + 0.9, isTurn: true).status == question, "the one it answers")
    }

    @Test("what was left out is told to the sessions it may be", arguments: [
        ("", AgentTool.allCases, true), (".claude", [.claudeCode], true), (".claude-work/projects", [.claudeCode], true),
        (".claude/projects/p", [.claudeCode], true), (".claude/sessions/70.json", [.claudeCode], false),
        (".codex", [.codex], true), (".codex/sessions/2026/08/01/rollout-x.jsonl", [.codex], true),
        (".kimi-code/session_index.jsonl", [.kimiCode], true), (".bearcode/sessions/wd", [.bearCode], true),
        (".local/share/opencode/opencode.db", [.openCode], true), (".grok", [.grokBuild], true),
        (".grok/sessions/p", [.grokBuild], true), (".grok/active_sessions.json", [.grokBuild], false),
        (".gemini/antigravity-cli", [.antigravity], true), (".gemini/antigravity-cli/history.jsonl", [.antigravity], true),
        (".swarmbar/x", [], false),
    ] as [(String, [AgentTool], Bool)])
    func whatWasLeftOutMayBe(path: String, tools: [AgentTool], hides: Bool) throws {
        for home in ["/home/u", "/home/u/", "/srv/homes/u"] {
            let found = try unseen([home + "/" + path], home: home)
            #expect(Set(found.keys) == Set(tools))
            for tool in found.values { #expect(tool.mayHideRows == hides && tool.sessions.isEmpty) }
        }
    }

    @Test("a session's own file is told to it alone")
    func whoseAFileIs() throws {
        let id = Self.one.uuidString.lowercased(), hashed = StableID.uuid(for: id)
        let paths = [
            (".claude/projects/p/\(id).jsonl", AgentTool.claudeCode, Self.one), (".grok/sessions/p/\(id)/summary.json", .grokBuild, Self.one),
            (".grok/sessions/p/s1/events.jsonl", .grokBuild, StableID.uuid(for: "s1")), (".kimi-code/sessions/wd/\(id)/state.json", .kimiCode, hashed),
            (".bearcode/sessions/wd/\(id)", .bearCode, hashed), (".gemini/antigravity-cli/conversations/\(id).db", .antigravity, hashed),
            (".gemini/antigravity-cli/conversations/\(id).db-wal", .antigravity, hashed),
            (".gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript.jsonl", .antigravity, hashed),
        ]
        for (path, tool, row) in paths {
            let found = try unseen(["/home/u/" + path])
            #expect(found.keys.map { $0 } == [tool])
            #expect(found[tool]?.sessions == [row] && found[tool]?.mayHideRows == false, "\(path)")
        }
        // None of these makes a row.
        for path in [".claude/projects/p/notes.jsonl", ".claude/projects/p/\(id).json", ".claude/todos/x"] {
            #expect(try unseen(["/home/u/" + path]).isEmpty, "\(path)")
        }
    }

    /// The home's owner decides how many paths and how many sessions there
    /// are to go through.
    @Test("with no time to tell one from another, they may be anybody's", arguments: [0, 3, 103])
    func noTimeToTell(looksInTime: Int) throws {
        let here = Dictionary(uniqueKeysWithValues: (0..<50).map { (".grok/sessions/p/s\($0)/summary.json", "") })
        var looks = 0
        let found = try unseen(
            Array(repeating: "/home/u/.grok/sessions/p", count: 100), here: here, isOut: { looks += 1; return looks > looksInTime })
        #expect(looks < looksInTime + 10)
        #expect(Set(found.keys) == Set(AgentTool.allCases))
        #expect(found.allSatisfy { $1.mayHideRows && $1.untold == .all(of: $0) && $1.open == nil && $1.doubt == 0 })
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

    @Test("in a folder no more sessions are open than it has processes, where nothing says which")
    func howManyAreOpen() {
        let start = Date.now
        func open(_ tool: AgentTool, _ running: (String, String)...) -> [String] {
            let facts = RemoteProcessFacts(
                processes: running.enumerated().map { process(70 + $0, $1.0, cwd: $1.1, started: start) }, failed: false,
                mirror: RemoteMirror(root: URL(fileURLWithPath: "/nowhere")))
            let rows = ["old", "new"].enumerated().map { place, name in
                AgentSession(
                    id: StableID.uuid(for: name), tool: tool, projectName: name, projectPath: URL.workingDirectory("/w/demo"),
                    status: .waitingInput(prompt: "?"), lastActivityAt: start + Double(place), pid: 70, processAlive: true)
            }
            let capped = facts.capLive(rows, of: tool)
            #expect(capped.allSatisfy { rows.contains($0) || $0.status == .idle && !$0.processAlive && $0.pid == nil })
            return capped.filter(\.processAlive).map(\.projectName).sorted()
        }
        for (tool, comm) in [(AgentTool.kimiCode, "kimi-code"), (.bearCode, "bearcode"), (.openCode, "opencode")] {
            #expect(open(tool, (comm, "/w/demo"), (comm, "/elsewhere")) == ["new"])
            #expect(open(tool, (comm, "/w/demo"), (comm, "/w/demo")) == ["new", "old"])
            #expect(open(tool, (comm, "/w/demo"), (comm, "")) == ["new", "old"], "nobody could see where that one is")
        }
        for tool in [AgentTool.claudeCode, .codex, .grokBuild, .antigravity] { #expect(open(tool) == ["new", "old"], "it says so itself") }
    }
}

// MARK: - Sessions that are here in part

/// A session that asks something, as each tool keeps one: Grok asks in two
/// ways, and Antigravity in three. The last three have a database whose
/// newest pages are still in the log beside it, and which without that asks
/// what has long been answered.
private enum Asking: String, CaseIterable, Sendable {
    case claude, codex, kimi, bearCode, openCode, grokGate, grokQuestion, agyGate, agyQuestion, agyTurn
    case openCodeLog, agyQuestionLog, agyTurnLog

    typealias File = (path: String, data: Data, at: Date)

    static let one = UUID(uuidString: "3a9b7c1d-2e4f-4a6b-8c0d-1e2f3a4b5c6d")!
    static let two = UUID(uuidString: "7f1c2a44-0b7e-4d0e-9a51-3c2d8e7f9a10")!
    static let pid = 70

    var tool: AgentTool {
        switch self {
        case .claude: .claudeCode
        case .codex: .codex
        case .kimi: .kimiCode
        case .bearCode: .bearCode
        case .openCode, .openCodeLog: .openCode
        case .grokGate, .grokQuestion: .grokBuild
        case .agyGate, .agyQuestion, .agyTurn, .agyQuestionLog, .agyTurnLog: .antigravity
        }
    }

    /// Where in the home the tool keeps its state.
    var folder: String {
        switch tool {
        case .claudeCode: "/home/u/.claude"
        case .codex: "/home/u/.codex"
        case .kimiCode: "/home/u/.kimi-code"
        case .bearCode: "/home/u/.bearcode"
        case .openCode: "/home/u/.local"
        case .grokBuild: "/home/u/.grok"
        case .antigravity: "/home/u/.gemini"
        }
    }

    /// What the tool calls the session, and the id of its row.
    func name(_ session: UUID) -> String {
        let id = session.uuidString.lowercased()
        return switch tool {
        case .kimiCode, .bearCode: "session_" + id
        case .openCode: "ses_" + id
        case .claudeCode, .codex, .grokBuild, .antigravity: id
        }
    }

    func row(_ session: UUID) -> UUID {
        switch tool {
        case .claudeCode, .codex, .grokBuild: session
        case .kimiCode, .bearCode, .openCode, .antigravity: StableID.uuid(for: name(session))
        }
    }

    /// How many of `files` it takes to know what it asks.
    var telling: Int {
        switch self {
        case .claude, .codex, .openCode: 1
        case .agyTurn, .agyTurnLog, .openCodeLog: 2
        case .kimi, .bearCode, .grokGate, .agyGate, .agyQuestion: 3
        case .grokQuestion, .agyQuestionLog: 4
        }
    }

    func process(_ session: UUID = Self.one, pid: Int = Self.pid, from start: Date) -> RemoteProcessRecord {
        let open: [String] = switch tool {
        case .codex: [files(session, from: start)[0].path]
        case .antigravity: ["/home/u/.gemini/antigravity-cli/presence/\(name(session)).lock"]
        default: []
        }
        let comm = switch tool {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .kimiCode: "kimi-code"
        case .bearCode: "bearcode"
        case .openCode: "opencode"
        case .grokBuild: "grok"
        case .antigravity: "agy"
        }
        return RemoteProcessRecord(
            pid: pid, ppid: 1, user: "u", comm: comm, args: comm, cwd: "/w/demo", tty: "pts/1",
            pane: RemotePane(socket: "/tmp/tmux-1000/default", id: "%\(pid)"), open: open, openFailed: false,
            startedAt: start.timeIntervalSince1970 - 900)
    }

    /// Its files, in the order the helper gets to them. It asked half a
    /// minute before `start`. By `answered` it has been told, and is at work.
    func files(
        _ session: UUID = Self.one, from start: Date, asking question: String = "Shall I go on?", answered: Date? = nil
    ) -> [File] {
        let name = name(session), asked = start - 30, at = answered ?? asked
        func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
        func millis(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }
        func file(_ path: String, _ lines: [String]) -> File {
            (path, Data(lines.map { $0 + "\n" }.joined().utf8), at)
        }
        let goesOn = answered != nil
        switch self {
        case .claude:
            return [
                file("\(folder)/projects/-w-demo/\(name).jsonl", [
                    #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"\#(question)"}]},"cwd":"/w/demo"}"#,
                ] + (goesOn ? [#"{"type":"user","message":{"role":"user","content":"Yes."},"cwd":"/w/demo"}"#] : [])),
                file("\(folder)/sessions/\(Self.pid).json", [#"{"sessionId":"\#(name)","pid":\#(Self.pid),"startedAt":\#(millis(start - 600))}"#]),
            ]
        case .codex:
            return [file(
                "\(folder)/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(name).jsonl",
                ([CodexLines.meta(id: name, session: name)] + CodexLines.turn()
                    + [CodexLines.line("event_msg", #"{"type":"task_complete","turn_id":"t1","last_agent_message":"\#(question)"}"#)]
                    + (goesOn ? [CodexLines.line("event_msg", #"{"type":"task_started","turn_id":"t2"}"#)] : []))
                    .map { $0.replacingOccurrences(of: "2026-08-01T10:04:00.000Z", with: iso(at)) })]
        case .kimi, .bearCode:
            let directory = "\(folder)/sessions/wd_demo_ab12/\(name)"
            func event(_ event: String) -> String { #"{"type":"context.append_loop_event","event":\#(event)}"# }
            return [
                file("\(folder)/session_index.jsonl", [Self.one, Self.two].map {
                    #"{"sessionId":"\#(self.name($0))","sessionDir":"\#(folder)/sessions/wd_demo_ab12/\#(self.name($0))","workDir":"/w/demo"}"#
                }),
                file("\(directory)/state.json", [#"{"cwd":"/w/demo","updatedAt":\#(millis(at))}"#]),
                file("\(directory)/agents/main/wire.jsonl", [
                    #"{"type":"turn.prompt","input":[]}"#, event(#"{"type":"content.part","part":{"type":"text","text":"\#(question)"}}"#),
                    event(#"{"type":"step.end","finishReason":"stop"}"#),
                ] + (goesOn ? [#"{"type":"turn.prompt","input":[]}"#] : [])),
            ]
        case .openCode, .openCodeLog:
            let path = "\(folder)/share/opencode/opencode.db"
            func says(_ step: Int, _ parts: [String], at date: Date) -> String {
                """
                INSERT INTO message VALUES('m\(step)', '\(name)', \(millis(date)));
                \(parts.enumerated().map { "INSERT INTO part VALUES('p\(step)\($0)', 'm\(step)', '\($1)');" }.joined(separator: "\n"))
                UPDATE session SET time_updated = \(millis(date)) WHERE id = '\(name)';
                """
            }
            return database(path, before: """
                CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT);
                CREATE TABLE message(id TEXT, session_id TEXT, time_created INTEGER);
                CREATE TABLE part(id TEXT, message_id TEXT, data TEXT);
                INSERT INTO session VALUES('\(name)', '/w/demo', '', \(millis(start - 90)), \(millis(start - 90)), NULL);
                """ + says(1, [#"{"type":"text","text":"Shall I start?"}"#, #"{"type":"step-finish"}"#], at: start - 60),
                then: says(2, [#"{"type":"text","text":"\#(question)"}"#, #"{"type":"step-finish"}"#], at: asked)
                    + (goesOn ? says(3, [#"{"type":"step-start"}"#], at: at) : ""), at: at)
        case .grokGate, .grokQuestion:
            let directory = "\(folder)/sessions/%2Fw%2Fdemo/\(name)", isGate = self == .grokGate
            func update(_ update: String) -> String { #"{"params":{"update":\#(update)}}"# }
            let done = update(#"{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed"}"#)
            return [
                file("\(folder)/active_sessions.json", [#"[{"session_id":"\#(name)","pid":\#(Self.pid),"opened_at":"\#(iso(start - 600))"}]"#]),
                file("\(directory)/summary.json", [#"{"info":{"id":"\#(name)","cwd":"/w/demo"},"created_at":"\#(iso(start - 600))","updated_at":"\#(iso(at))"}"#]),
                file("\(directory)/events.jsonl", isGate ? [
                    #"{"type":"phase_changed","phase":"permission_prompt"}"#, #"{"type":"permission_requested","tool_name":"run_terminal_command"}"#,
                ] + (goesOn ? [#"{"type":"phase_changed","phase":"tool_execution"}"#] : []) : [#"{"type":"phase_changed","phase":"tool_execution"}"#]),
                file("\(directory)/updates.jsonl", [update(isGate
                    ? #"{"sessionUpdate":"tool_call","toolCallId":"c1","title":"run_terminal_command","rawInput":{"command":"make test","description":"Run the tests"}}"#
                    : #"{"sessionUpdate":"tool_call","toolCallId":"c1","title":"ask_user_question","rawInput":{"questions":[{"question":"\#(question)"}]}}"#)]
                    + (goesOn ? [done] : [])),
            ]
        case .agyGate, .agyQuestion, .agyQuestionLog, .agyTurn, .agyTurnLog:
            let agy = folder + "/antigravity-cli", isTurn = [.agyTurn, .agyTurnLog].contains(self)
            func prompt(_ date: Date) -> String {
                #"{"conversationId":"\#(name)","workspace":"/w/demo","display":"Go on.","timestamp":\#(millis(date))}"#
            }
            func step(_ index: Int, _ type: String, _ date: Date, _ more: String) -> String {
                #"{"step_index":\#(index),"source":"MODEL","type":"\#(type)","status":"DONE","created_at":"\#(iso(date))",\#(more)}"#
            }
            let call = self == .agyGate
                ? agyCall("run_command", #"{"CommandLine":"make test"}"#)
                : agyCall("ask_question", #"{"questions":[{"question":"\#(question)","options":["Yes","No"]}]}"#)
            func hex(_ call: Data) -> String { call.map { String(format: "%02x", $0) }.joined() }
            let before = agyCall("ask_question", #"{"questions":[{"question":"Shall I start?","options":["Yes","No"]}]}"#)
            return [
                file("\(agy)/history.jsonl", [prompt(start - 60)] + (isTurn && goesOn ? [prompt(at)] : [])),
                file("\(agy)/brain/\(name)/.system_generated/logs/transcript.jsonl", [
                    step(1, "PLANNER_RESPONSE", asked, isTurn ? #""content":"\#(question)""# : #""tool_calls":[{"name":"ask_question","args":{}}]"#),
                ] + (goesOn ? [step(2, "VIEW_FILE", at, #""content":"x""#)] : [])),
            ] + database("\(agy)/conversations/\(name).db", before: """
                CREATE TABLE steps(idx INTEGER PRIMARY KEY, status INTEGER, metadata BLOB);
                INSERT INTO steps VALUES(1, 9, x'\(hex(before))');
                """, then: "UPDATE steps SET status = 3;"
                    + (isTurn ? "" : "INSERT INTO steps VALUES(2, \(goesOn ? 3 : 9), x'\(hex(call))');"), at: at)
        }
    }

    /// A database at `path` once `before` and `then` have been run on it. The
    /// ones that keep a log have `before` in the database itself, and the
    /// rest of it in the log.
    private func database(_ path: String, before: String, then: String, at: Date) -> [File] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("asking-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("state.db").path, hasLog = rawValue.hasSuffix("Log")
        var db: OpaquePointer?
        #expect(sqlite3_open(file, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func run(_ sql: String) {
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
        }
        run("PRAGMA journal_mode = \(hasLog ? "WAL" : "DELETE")")
        run(before)
        run("PRAGMA wal_checkpoint(TRUNCATE)")
        run(then)
        return ([""] + (hasLog ? ["-wal"] : [])).map { end in
            (path + end, try! Data(contentsOf: URL(fileURLWithPath: file + end)), at)
        }
    }
}

private struct NoPolls: SessionMonitor {
    func start(into store: SessionStore) async {
        try? await Task.sleep(for: .seconds(3600))
    }
}

extension Host {
    fileprivate mutating func hold(_ files: [Asking.File]) {
        for file in files { self.files[file.path] = (file.data, file.at) }
    }
}

/// A helper that is stopped part way through a home names the home, and has
/// shipped some of it. So what a session says is judged by the files of it
/// that are here.
@MainActor
@Suite("A session of which only some files are here")
struct RemotePartTests {
    /// As far as the home, or the tool's part of it, at every place there is
    /// to stop.
    private func eachStop(_ asking: Asking, _ files: [Asking.File], from first: Int = 0, _ body: (String, [String]) throws -> Void) rethrows {
        for left in ["/home/u", asking.folder] {
            for count in first...files.count { try body(left, files.prefix(count).map(\.path)) }
        }
    }

    /// A row made of part of a session's files read as at work: whatever said
    /// that it asks was not there. So a question left Needs you when the
    /// connection broke, for as long as the helper stopped at the same place.
    @Test("a question stays up wherever a new helper stops, and is announced once", arguments: Asking.allCases)
    fileprivate func aQuestionStaysUp(asking: Asking) throws {
        let start = Date.now, files = asking.files(from: start)
        try eachStop(asking, files) { left, reached in
            let watcher = Watcher()
            defer { watcher.remove() }
            var host = Host()
            host.hold(files)
            host.processes = [asking.process(from: start)]
            try watcher.poll(host.snapshot(), at: start)
            let id = asking.row(Asking.one), before = try #require(watcher.row(id))
            #expect(before.status.needsAttention && before.processAlive && before.pid == pid_t(Asking.pid))

            host.restart()
            try watcher.restart()
            // Long enough for ten minutes and more to have gone by.
            for poll in 1...3 {
                try watcher.poll(host.snapshot(omitting: [left], reached: reached), at: start + 330 * Double(poll))
                let row = watcher.row(id), at = "poll \(poll), without \(left) but for \(reached.count): \(String(describing: row?.status))"
                #expect(row?.status.needsAttention == true, "\(at)")
                #expect(row?.processAlive == true && row?.pid == before.pid, "\(at)")
                if reached.count < asking.telling { #expect(row?.status == before.status && !watcher.isRead(id), "\(at)") }
            }
            try watcher.poll(host.snapshot(), at: start + 1000)
            #expect(watcher.row(id)?.status == before.status && watcher.isRead(id))
            #expect(watcher.alerts == [before.id], "without \(left) but for \(reached.count)")
        }
    }

    /// Something was written meanwhile, and the file that says whether it was
    /// an answer is not here. It is waited for, but not for ever.
    @Test("a question in a session that did something since stays up until that can have come", arguments: Asking.allCases)
    fileprivate func aQuestionInDoubt(asking: Asking) throws {
        let start = Date.now
        var later = asking.files(from: start + 100)
        // Not another prompt, which would leave no doubt.
        if asking.tool == .antigravity { later[0] = asking.files(from: start)[0] }
        for reached in 0..<asking.telling {
            let watcher = Watcher()
            defer { watcher.remove() }
            var host = Host()
            host.hold(asking.files(from: start))
            host.processes = [asking.process(from: start)]
            try watcher.poll(host.snapshot(), at: start)
            let id = asking.row(Asking.one), before = try #require(watcher.row(id))
            host.restart()
            try watcher.restart()
            host.hold(later)
            for after in [100, 110, 699] as [TimeInterval] {
                try watcher.poll(host.snapshot(omitting: ["/home/u"], reached: later.prefix(reached).map(\.path)), at: start + after)
                #expect(watcher.row(id)?.status == before.status && !watcher.isRead(id), "\(reached) after \(after) s")
            }
            #expect(watcher.alerts == [before.id])
            // What then stands is no more than what is here says of it.
            try watcher.poll(host.snapshot(omitting: ["/home/u"], reached: later.prefix(reached).map(\.path)), at: start + 700)
            let row = try #require(watcher.row(id))
            #expect(row.status == before.status || !row.status.needsAttention)
            try watcher.poll(host.snapshot(), at: start + 710)
            #expect(watcher.row(id)?.status == before.status && watcher.isRead(id))
        }
    }

    /// The one file that says what a session asks can be left out for good.
    /// An open Antigravity session has its row however long it is quiet, and
    /// that is then all the others say of it. Grok's go by that time anyway.
    @Test("a prompt whose file never comes stands for eight hours and no longer",
          arguments: [Asking.agyGate, .agyQuestion, .agyQuestionLog, .agyTurn])
    fileprivate func aPromptThatNeverComes(asking: Asking) throws {
        let start = Date.now, watcher = Watcher(), files = asking.files(from: start)
        defer { watcher.remove() }
        var host = Host()
        host.hold(files)
        host.processes = [asking.process(from: start)]
        try watcher.poll(host.snapshot(), at: start)
        let id = asking.row(Asking.one), before = try #require(watcher.row(id))
        host.restart()
        try watcher.restart()
        let first = start + 10, last = first + RemoteDiscovery.maxCarried
        for (time, stands) in [(first, true), (last - 1, true), (last, false), (last + 10, false)] {
            try watcher.poll(host.snapshot(omitting: [files[asking.telling - 1].path]), at: time)
            let row = try #require(watcher.row(id))
            #expect(row.processAlive && row.status.needsAttention == stands, "\(time.timeIntervalSince(start)) s: \(row.status)")
        }
        #expect(watcher.alerts == [before.id])
    }

    /// The first look at a host is as likely to stop somewhere.
    @Test("a question first seen in part is announced once", arguments: Asking.allCases)
    fileprivate func aQuestionFirstSeenInPart(asking: Asking) throws {
        let start = Date.now, files = asking.files(from: start)
        try eachStop(asking, files) { left, reached in
            let watcher = Watcher()
            defer { watcher.remove() }
            var host = Host()
            host.hold(files)
            host.processes = [asking.process(from: start)]
            for poll in 0..<3 {
                try watcher.poll(host.snapshot(omitting: [left], reached: reached), at: start + 10 * Double(poll))
            }
            for poll in 3..<5 { try watcher.poll(host.snapshot(), at: start + 10 * Double(poll)) }
            let id = asking.row(Asking.one), row = try #require(watcher.row(id))
            #expect(row.status.needsAttention && watcher.isRead(id))
            #expect(watcher.alerts == [row.id], "without \(left) but for \(reached.count)")
            // What Grok asks for is in another file than that it asks.
            if asking != .grokGate { #expect(watcher.announced == [row.status]) }
        }
    }

    /// Nor is the home named for nothing: what it has shipped is as good as
    /// ever.
    @Test("a question answered in a file that is here is gone, whatever else is left out", arguments: Asking.allCases)
    fileprivate func anAnswerThatIsHere(asking: Asking) throws {
        let start = Date.now, files = asking.files(from: start), later = asking.files(from: start, answered: start + 5)
        try eachStop(asking, files, from: asking.telling) { left, reached in
            let watcher = Watcher()
            defer { watcher.remove() }
            var host = Host()
            host.hold(files)
            host.processes = [asking.process(from: start)]
            try watcher.poll(host.snapshot(), at: start)
            host.restart()
            try watcher.restart()
            host.hold(later)
            try watcher.poll(host.snapshot(omitting: [left], reached: reached), at: start + 10)
            let row = watcher.row(asking.row(Asking.one))
            #expect(row?.status.isActive == true && row?.processAlive == true, "without \(left) but for \(reached.count): \(String(describing: row?.status))")
        }
    }

    /// Antigravity dates its row by the transcript, or by the history, and
    /// with neither here by the look. Each look then asked the same thing
    /// anew, and so did the one that at last had its time.
    @Test("an Antigravity question whose time is not here yet is announced once", arguments: [Asking.agyGate, .agyQuestion, .agyQuestionLog])
    fileprivate func aQuestionWithoutItsTime(asking: Asking) throws {
        let start = Date.now, files = asking.files(from: start)
        for left in [files.prefix(2), files[1...1]].map({ $0.map(\.path) }) {
            let watcher = Watcher()
            defer { watcher.remove() }
            var host = Host()
            host.hold(files)
            host.processes = [asking.process(from: start)]
            try watcher.poll(host.snapshot(), at: start)
            let id = asking.row(Asking.one), before = try #require(watcher.row(id))
            func restart(at after: TimeInterval, _ body: () throws -> Void) throws {
                host.restart()
                try watcher.restart()
                for poll in 0..<3 {
                    try watcher.poll(host.snapshot(omitting: left), at: start + after + 10 * Double(poll))
                    // It was read, for all that: only its time was not.
                    #expect(watcher.isRead(id))
                    try body()
                }
            }
            for after in [10, 100] as [TimeInterval] {
                try restart(at: after) {
                    #expect(watcher.row(id)?.status == before.status && watcher.row(id)?.lastActivityAt == before.lastActivityAt)
                }
            }
            #expect(watcher.alerts == [before.id])
            // Another is another, whatever is known of when it was asked.
            guard asking != .agyGate else { continue }
            host.hold(asking.files(from: start + 200, asking: "Which file?"))
            try restart(at: 300) { #expect(watcher.row(id)?.status == .waitingInput(prompt: "Which file?")) }
            #expect(watcher.alerts == [before.id, before.id])
            try watcher.poll(host.snapshot(), at: start + 330)
            #expect(watcher.row(id)?.status == .waitingInput(prompt: "Which file?"))
            #expect(watcher.row(id)?.lastActivityAt == ISO8601DateFormatter().date(from: ISO8601DateFormatter().string(from: start + 170)))
            #expect(watcher.alerts == [before.id, before.id], "without \(left)")
        }
    }

    /// Its time is the host's, whose clock may be ahead of this Mac's. What
    /// is here of it was written by that clock too.
    @Test("a question from a host whose clock is ahead is announced once", arguments: [Asking.agyGate, .agyQuestion, .agyQuestionLog])
    fileprivate func aQuestionFromAheadOfNow(asking: Asking) throws {
        let start = Date.now, watcher = Watcher(), files = asking.files(from: start + 300)
        defer { watcher.remove() }
        var host = Host()
        host.hold(files)
        host.processes = [asking.process(from: start)]
        for poll in 0..<4 {
            let left = poll < 2 ? files.prefix(2).map(\.path) : []
            try watcher.poll(host.snapshot(omitting: left), at: start + 10 * Double(poll))
            #expect(watcher.row(asking.row(Asking.one))?.status.needsAttention == true)
        }
        #expect(watcher.alerts == [Watcher.id(asking.row(Asking.one))])
    }

    /// A turn that ends in a question has it in the transcript, and a call
    /// that asks one has it in the database. Either file can be here without
    /// the other, and only for the one that said so is there any doubt.
    @Test("an Antigravity question is in doubt only without the file it was in")
    func whichFileAskedIt() throws {
        let start = Date.now
        for (asking, left, stands) in [(Asking.agyTurn, 1, true), (.agyTurn, 2, true), (.agyQuestion, 1, false), (.agyQuestion, 2, true)] {
            let watcher = Watcher(), files = asking.files(from: start)
            defer { watcher.remove() }
            var host = Host()
            host.hold(files)
            host.processes = [asking.process(from: start)]
            try watcher.poll(host.snapshot(), at: start)
            let id = asking.row(Asking.one), before = try #require(watcher.row(id))
            // Answered, where it is in the database, and nothing else said.
            if asking == .agyQuestion { host.files[files[2].path] = (asking.files(from: start, answered: start + 5)[2].data, start + 5) }
            host.restart()
            try watcher.restart()
            for poll in 1...3 {
                try watcher.poll(host.snapshot(omitting: [files[left].path]), at: start + 300 * Double(poll))
                let row = watcher.row(id)
                #expect(row?.processAlive == true)
                #expect((row?.status == before.status) == stands, "\(asking) without \(files[left].path): \(String(describing: row?.status))")
            }
        }
    }

    // MARK: A session its process has left

    /// The person goes on to another session in the same agent: /clear, /new,
    /// a resume, one archived. What a helper left out of the one before kept
    /// that up as it was, still asking, and with its process; and a process
    /// that two rows claim takes no keys and no reply for either.
    @Test("a session its process has left is over, though nothing of it is here", arguments: [
        Asking.claude, .codex, .kimi, .bearCode, .grokGate, .grokQuestion, .agyQuestion,
    ])
    fileprivate func aSessionThatWasLeft(asking: Asking) throws {
        let start = Date.now, watcher = Watcher(), old = asking.files(from: start)
        defer { watcher.remove() }
        var host = Host()
        host.hold(old)
        host.processes = [asking.process(from: start)]
        try watcher.poll(host.snapshot(), at: start)
        let id = asking.row(Asking.one), next = asking.row(Asking.two)
        #expect(watcher.row(id)?.status.needsAttention == true)

        host.restart()
        try watcher.restart()
        // Where both sessions are told of in one file, it is of the next.
        host.hold(asking.files(Asking.two, from: start + 60, answered: start + 40))
        host.processes = [asking.process(Asking.two, from: start)]
        let left = old.map(\.path).filter { $0.contains(asking.name(Asking.one)) }
        for poll in 1...3 {
            try watcher.poll(host.snapshot(omitting: left), at: start + 50 + 10 * Double(poll))
            #expect(watcher.row(next)?.pid == pid_t(Asking.pid) && watcher.isRead(next))
            let row = watcher.row(id)
            #expect(row.map { $0.status == .idle && !$0.processAlive && $0.pid == nil } ?? true, "\(String(describing: row))")
        }
        #expect(watcher.alerts == [Watcher.id(id)])
    }

    /// What that comes to for the person: the row of the session that is open
    /// takes the answer and the reply, as it would beside no other.
    @Test("the session that is open takes keys and a reply, whatever is kept of the one before it",
          arguments: [Asking.claude, .codex, .grokGate, .agyQuestion])
    fileprivate func theOpenSessionTakesReplies(asking: Asking) throws {
        let start = Date.now, watcher = Watcher(), host = RemoteHost(id: Watcher.hostID, alias: "devbox")
        defer { watcher.remove() }
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        let supervisor = RemoteMonitorSupervisor(store: watcher.store, registry: registry, factory: { host in
            (NoPolls(), RemoteHostConnection(
                host: host, channel: SSHChannel(launch: .local(python: "/usr/bin/false", script: "", homes: [])),
                mirror: watcher.mirror))
        })
        supervisor.keystrokeToggles = { (grok: true, antigravity: true) }
        registry.upsert(host)
        supervisor.reconcile()
        let connection = try #require(supervisor.connection(forHostID: host.id))
        var state = Host()
        func poll(_ after: TimeInterval, omitting: [String] = []) throws {
            let snapshot = state.snapshot(omitting: omitting)
            try watcher.poll(snapshot, at: start + after)
            connection.noteHelperCurrent(true)
            connection.noteApplied(snapshot)
            connection.noteVouched(watcher.result.vouched.intersection(watcher.read.keys))
            connection.noteRead(watcher.read)
            watcher.store.noteRemoteReachability(host: "devbox", .reachable)
        }
        state.hold(asking.files(from: start))
        state.processes = [asking.process(from: start)]
        try poll(0)
        let old = try #require(watcher.row(asking.row(Asking.one)))
        #expect(supervisor.canReply(old))

        state.restart()
        try watcher.restart()
        state.hold(asking.files(Asking.two, from: start + 40))
        state.processes = [asking.process(Asking.two, from: start)]
        let left = asking.files(from: start).map(\.path).filter { $0.contains(asking.name(Asking.one)) }
        for after in [10, 20, 3600] as [TimeInterval] {
            try poll(after, omitting: left)
            let next = try #require(watcher.row(asking.row(Asking.two)))
            #expect(supervisor.canReply(next), "after \(after) s")
            if asking == .grokGate { #expect(supervisor.answerability(for: next) == .keystrokes, "after \(after) s") }
            #expect(watcher.row(asking.row(Asking.one)).map(supervisor.canReply) != true)
        }
    }

    /// A home that the helper never gets through is named at every poll, for
    /// good. Its rows are as good as any other's all the same, wherever their
    /// files are here, and first of all once a session is left.
    @Test("a home left out in name alone reads as it does whole", arguments: Asking.allCases)
    fileprivate func aHomeLeftOutInName(asking: Asking) throws {
        let start = Date.now, named = Watcher(), whole = Watcher()
        defer { named.remove(); whole.remove() }
        var host = Host(), other = Host()
        /// Both of them polled for the same home, and what differs.
        func poll(_ after: TimeInterval, _ files: [Asking.File], _ processes: [RemoteProcessRecord]) throws {
            host.hold(files)
            host.processes = processes
            (other.files, other.processes) = (host.files, processes)
            let all = Array(host.files.keys)
            // With nothing said of which parts it means, a Grok subagent may
            // be asking in what was left out, and its session's row says so.
            // Today's helper names the parts it did not get to.
            let left = asking == .grokGate ? "/home/u/.claude" : "/home/u"
            try named.poll(host.snapshot(omitting: [left], reached: all), at: start + after)
            try whole.poll(other.snapshot(), at: start + after)
            #expect(named.read == whole.read, "after \(after) s")
            for session in [Asking.one, Asking.two].map(asking.row) {
                // An Antigravity conversation that is over is on no list its
                // monitor reads. Its row goes later here, and says no more.
                guard let row = whole.row(session) else {
                    #expect(named.row(session).map { $0 == RemoteUnseen.over($0) } ?? true, "after \(after) s")
                    continue
                }
                var mine = try #require(named.row(session), "after \(after) s")
                // When its file was made here, for want of a better time.
                mine.startedAt = row.startedAt
                #expect(mine == row, "after \(after) s")
            }
        }
        let first = asking.files(from: start), one = [asking.process(from: start)]
        try poll(0, first, one)
        try poll(10, [], one)
        // The person goes on to another session, and then does both.
        let next = asking.files(Asking.two, from: start + 45), two = [asking.process(Asking.two, from: start)]
        for after in [20, 30, 700] as [TimeInterval] { try poll(after, after == 20 ? next : [], two) }
        #expect(whole.row(asking.row(Asking.two))?.pid == pid_t(Asking.pid))
        try poll(710, [], one + [asking.process(Asking.two, pid: Asking.pid + 1, from: start)])
        try poll(720, asking.files(from: start, answered: start + 715), one)
        try poll(730, [], [])
        if asking.tool != .antigravity { #expect(named.alerts == whole.alerts) }
    }

    /// Where the process table can only say that there are two of them in a
    /// folder, two sessions there can both be open.
    @Test("a question kept beside a session read in the same folder stands while there is a process for each",
          arguments: [Asking.kimi, .bearCode])
    fileprivate func twoInOneFolder(asking: Asking) throws {
        let start = Date.now, watcher = Watcher(), old = asking.files(from: start)
        defer { watcher.remove() }
        var host = Host()
        host.hold(old)
        host.processes = [Asking.pid, Asking.pid + 1].map { asking.process(pid: $0, from: start) }
        host.hold(asking.files(Asking.two, from: start + 20))
        try watcher.poll(host.snapshot(), at: start)
        let id = asking.row(Asking.one), other = asking.row(Asking.two)
        #expect(watcher.store.sessions.allSatisfy { $0.status.needsAttention && $0.processAlive })
        host.restart()
        try watcher.restart()
        let left = old.map(\.path).filter { $0.contains(asking.name(Asking.one)) }
        try watcher.poll(host.snapshot(omitting: left), at: start + 10)
        #expect(watcher.row(id)?.status.needsAttention == true && watcher.row(other)?.status.needsAttention == true)
        // One of them closes, and the newer session is the one that is left.
        host.processes.removeLast()
        try watcher.poll(host.snapshot(omitting: left), at: start + 20)
        #expect(watcher.row(id)?.status == .idle && watcher.row(id)?.pid == nil)
        #expect(watcher.row(other)?.status.needsAttention == true && watcher.row(other)?.pid == pid_t(Asking.pid))
    }

    /// Left and opened again meanwhile, in another process.
    @Test("a session that is open in another process now is still open", arguments: [Asking.codex, .agyQuestion])
    fileprivate func aSessionOpenedAgain(asking: Asking) throws {
        let start = Date.now, watcher = Watcher(), files = asking.files(from: start)
        defer { watcher.remove() }
        var host = Host()
        host.hold(files)
        host.processes = [asking.process(from: start)]
        try watcher.poll(host.snapshot(), at: start)
        let id = asking.row(Asking.one), before = try #require(watcher.row(id))
        host.restart()
        try watcher.restart()
        host.processes = [asking.process(pid: Asking.pid + 1, from: start)]
        for poll in 1...2 {
            try watcher.poll(host.snapshot(omitting: [asking.folder]), at: start + 10 * Double(poll))
            let row = try #require(watcher.row(id))
            #expect(row.status == before.status && row.processAlive && row.pid != before.pid)
        }
        host.processes = []
        try watcher.poll(host.snapshot(omitting: [asking.folder]), at: start + 30)
        #expect(watcher.row(id)?.status == .idle && watcher.row(id)?.processAlive == false)
    }

    /// The same of a home that is not looked at at all. Its rows go by the
    /// processes of an older table, and a number there can be somebody else's
    /// agent by now: two rows that claim one take no keys, so whoever could
    /// keep his own home from being read could have kept another's prompt
    /// from being answered.
    @Test("a row of a home not looked at gives up a process that has become another account's")
    func aProcessThatIsAnothersNow() {
        let start = Date.now
        func row(_ name: String, _ tool: AgentTool, home: String, pid: pid_t = 70, status: SessionStatus = .waitingInput(prompt: "?")) -> AgentSession {
            AgentSession(
                id: StableID.uuid(for: name), tool: tool, projectName: name, status: status, lastActivityAt: start, pid: pid,
                processAlive: true, host: "devbox", remoteHome: "/home/" + home, remoteOwner: home)
        }
        for tool in AgentTool.allCases {
            let theirs = row("theirs", tool, home: "u"), done = row("done", tool, home: "u", status: .done(summary: "Tidied."))
            let elsewhere = row("elsewhere", tool, home: "u", pid: 71), mine = row("mine", tool, home: "v")
            // Not looked at with an earlier reading to keep, and with none.
            for kept in [["/home/u": [tool: [theirs, done, elsewhere]]], [:]] {
                let result = RemoteDiscovery.Result(
                    sessions: [tool: [mine]], warnings: [], processesFailed: false, unverifiedTools: [],
                    byHome: ["/home/v": [tool: [mine]]], frozenHomes: ["/home/u"], owners: [mine.id: "v"],
                    listedHomes: ["/home/u", "/home/v"])
                let carried = RemoteDiscovery.carryingFrozenHomes(
                    result, previous: kept, existing: [theirs, done, elsewhere, mine], now: start)
                let rows = Dictionary(uniqueKeysWithValues: (carried.sessions[tool] ?? []).map { ($0.id, $0) })
                #expect(rows.count == 4 && rows[mine.id] == mine && rows[elsewhere.id] == elsewhere, "\(tool)")
                #expect(rows[theirs.id] == RemoteUnseen.over(theirs) && rows[theirs.id]?.status == .idle, "\(tool)")
                #expect(rows[done.id]?.status == done.status && rows[done.id]?.pid == nil, "\(tool)")
                #expect(carried.read == [mine.id: "v"])
                #expect((carried.byHome["/home/u"]?[tool] ?? []) == (kept.isEmpty ? [] : [theirs, done, elsewhere].compactMap { rows[$0.id] }))
            }
        }
    }
}
