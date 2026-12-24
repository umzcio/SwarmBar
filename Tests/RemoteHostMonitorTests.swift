import Foundation
import Synchronization
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// Polls for the expected condition instead of sleeping a fixed time.
@MainActor
private func settle(timeout: Duration = .seconds(15), until condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// A fresh temp directory for one test, removed by the test when it ends.
private func freshBase(_ label: String) throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

/// A stand-in helper that answers `ping` with `pingReply` (a python dict
/// literal) and `snapshot` with a valid, empty protocol 3 snapshot, whose
/// process list failed when `processesFailed` says so. With `noise` it
/// writes that many one-letter lines in place of the snapshot. Its
/// hash never matches the bundled helper's unless `pingReply` says so.
private func scriptedHelper(
    in base: URL, pingReply: String, processesFailed: Bool = false, noise: Int = 0
) throws -> HelperLaunch {
    let source = """
    import json, sys, time
    for line in sys.stdin:
        request = json.loads(line)
        command = request.get("cmd")
        if command == "snapshot" and \(noise):
            sys.stdout.write("x\\n" * \(noise))
            sys.stdout.flush()
            continue
        if command == "ping":
            reply = \(pingReply)
        elif command == "snapshot":
            reply = {"ok": True, "protocol": 3, "stream": "old-helper", "hostname": "devbox",
                     "system": "Linux", "now": time.time(), "homes": [], "files": [], "dirs": [],
                     "omitted": [], "warnings": [], "processes": [], "processes_failed": \(processesFailed ? "True" : "False")}
        else:
            reply = {"ok": False, "error": "unknown command"}
        reply["id"] = request["id"]
        print(json.dumps(reply), flush=True)
    """
    let path = base.appendingPathComponent("scripted-helper.py").path
    try source.write(toFile: path, atomically: true, encoding: .utf8)
    return .local(python: "/usr/bin/python3", script: path, homes: [])
}

/// A stand-in for the bundled helper on a host with one Codex session, run by
/// Codex's own server, whose last call says nothing of a prompt. Asked which
/// sessions wait, it notes that in `asked.log` and replies with `waiting`.
private func codexHelper(in base: URL, thread: String, waiting: String) throws -> HelperLaunch {
    let bundled = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
    let call = #"{"type":"function_call","name":"exec_command","call_id":"call_plain","arguments":"{\"cmd\":\"make\"}"}"#
    let lines = [CodexLines.meta(id: thread, session: thread)] + CodexLines.turn() + [CodexLines.line("response_item", call)]
    try (lines.joined(separator: "\n") + "\n")
        .write(to: base.appendingPathComponent("rollout.jsonl"), atomically: true, encoding: .utf8)
    let source = """
    import base64, json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    rollout = open(os.path.join(here, "rollout.jsonl"), "rb").read()
    path = "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(thread).jsonl"
    for line in sys.stdin:
        request = json.loads(line)
        command = request.get("cmd")
        if command == "ping":
            reply = {"ok": True, "protocol": 3, "sha256": "\(HelperInstaller.sha256(try Data(contentsOf: bundled)))", "stream": "s"}
        elif command == "snapshot":
            now = time.time()
            reply = {"ok": True, "protocol": 3, "stream": "s", "hostname": "devbox", "system": "Linux", "now": now,
                     "homes": [{"path": "/home/u", "user": "u"}], "dirs": [], "omitted": [], "warnings": [],
                     "files": [{"path": path, "size": len(rollout), "mtime": now - 30, "created": None, "reset": True,
                                "chunks": [[0, base64.b64encode(rollout).decode()]]}],
                     "processes": [{"pid": 4242, "ppid": 1, "user": "u", "comm": "codex", "args": "codex app-server",
                                    "cwd": "/", "tty": "", "pane": None, "open": [path], "server": True}],
                     "processes_failed": False}
        elif command == "codex_waiting":
            with open(os.path.join(here, "asked.log"), "a") as log:
                log.write(json.dumps([request["home"], request["threads"]]) + "\\n")
            reply = \(waiting)
        else:
            reply = {"ok": False, "error": "unknown command"}
        reply["id"] = request["id"]
        print(json.dumps(reply), flush=True)
    """
    let path = base.appendingPathComponent("codex-helper.py").path
    try source.write(toFile: path, atomically: true, encoding: .utf8)
    return .local(python: "/usr/bin/python3", script: path, homes: [])
}

private let stalePing = #"{"ok": True, "protocol": 3, "sha256": "0" * 64, "stream": "old-helper"}"#

/// Records whether an install was attempted, from inside a `@Sendable`
/// runner.
private actor InstallLog {
    var calls = 0
    func note() { calls += 1 }
}

/// The waits a monitor asked for between its polls, kept instead of slept.
private final class PauseLog: Sendable {
    private let recorded = Mutex<[Duration]>([])
    var delays: [Duration] { recorded.withLock { $0 } }
    /// Notes one wait and says how many that makes.
    func note(_ delay: Duration) -> Int { recorded.withLock { $0.append(delay); return $0.count } }
}

/// One synthetic host: a temp home holding Claude transcripts, a private
/// copy of the bundled helper run locally against it, and a mirror under
/// the same temp directory. The copy lets a test take the helper away to
/// make the next launch fail.
@MainActor
private final class MonitorRig {
    static let first = UUID(uuidString: "6f1c2a44-0b7e-4d0e-9a51-3c2d8e7f9a10")!
    static let second = UUID(uuidString: "2b7e1d90-4c3a-4f5e-8d6c-7a8b9c0d1e2f")!

    let base: URL
    let home: URL
    let script: URL
    let host: RemoteHost
    let connection: RemoteHostConnection
    let store: SessionStore
    private var task: Task<Void, Never>?

    private let installRunner: HelperInstaller.Runner?

    init(watchAs: WatchAs = .loginUser, launch: ((URL) throws -> HelperLaunch)? = nil,
         mirrorPath: String = "mirror", installRunner: HelperInstaller.Runner? = nil) throws {
        let base = try freshBase("remote-monitor")
        let home = base.appendingPathComponent("home/u")
        let script = base.appendingPathComponent("helper/swarmbar-helper.py")
        let helper: HelperLaunch
        do {
            for id in [Self.first, Self.second] {
                try Self.writeTranscript(id, in: home)
            }
            let bundled = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
            try FileManager.default.createDirectory(
                at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: bundled, to: script)
            helper = try launch?(base)
                ?? .local(python: "/usr/bin/python3", script: script.path, homes: [home.path])
        } catch {
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        self.base = base
        self.home = home
        self.script = script
        self.installRunner = installRunner
        host = RemoteHost(alias: "devbox", displayName: "devbox", watchAs: watchAs)
        connection = RemoteHostConnection(
            host: host, channel: SSHChannel(launch: helper),
            mirror: RemoteMirror(root: base.appendingPathComponent(mirrorPath)))
        store = SessionStore(defaults: TestPreferences())
    }

    static func writeTranscript(_ id: UUID, in home: URL) throws {
        let url = transcript(id, in: home)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture("claude-working").write(to: url, atomically: true, encoding: .utf8)
    }

    static func transcript(_ id: UUID, in home: URL) -> URL {
        home.appendingPathComponent(".claude/projects/-home-u-demo/\(id.uuidString.lowercased()).jsonl")
    }

    func start(pollInterval: Duration = .milliseconds(100), pause: (@Sendable (Duration) async -> Void)? = nil) {
        let monitor = RemoteHostMonitor(
            connection: connection, pollInterval: pollInterval, installRunner: installRunner, pause: pause)
        let store = store
        task = Task { await monitor.start(into: store) }
    }

    func stop() async {
        task?.cancel()
        await task?.value
        task = nil
    }

    func remove() {
        try? FileManager.default.removeItem(at: base)
    }

    var rows: [AgentSession] { store.sessions.filter { $0.host == "devbox" } }

    func rowID(_ local: UUID) -> UUID {
        RemoteIdentity.sessionID(hostID: host.id, home: home.path, localID: local)
    }
}

@MainActor
@Suite("Remote host monitor")
struct RemoteHostMonitorTests {
    @Test("a reinstall is skipped while backoff is still below the cap")
    func belowCapSkipsReinstall() {
        #expect(RemoteHostMonitor.shouldReinstall(afterBackoff: 1) == false)
        #expect(RemoteHostMonitor.shouldReinstall(afterBackoff: 8) == false)
        #expect(RemoteHostMonitor.shouldReinstall(afterBackoff: 59) == false)
    }

    @Test("a reinstall fires once backoff reaches the cap")
    func atCapReinstalls() {
        #expect(RemoteHostMonitor.shouldReinstall(afterBackoff: 60) == true)
    }

    @Test("a reinstall keeps firing above the cap")
    func aboveCapReinstalls() {
        #expect(RemoteHostMonitor.shouldReinstall(afterBackoff: 61) == true)
        #expect(RemoteHostMonitor.shouldReinstall(afterBackoff: 999) == true)
    }

    @Test("the install wait is bounded, and by less than one poll's worth of stalling")
    func installWaitIsBounded() {
        // The point of the bound is that a half-open connection cannot wedge
        // a host's loop before its do/catch, where nothing updates
        // reachability. It has to outlast a connect (10s) and be short
        // enough that the host recovers on its own.
        #expect(HelperInstaller.installTimeout > 10)
        #expect(HelperInstaller.installTimeout <= 60)
    }

    @Test("one poll syncs the host's rows and marks it reachable", .enabled(if: pythonAvailable))
    func onePollProducesRows() async throws {
        let rig = try MonitorRig()
        defer { rig.remove() }
        rig.start()
        await settle { rig.rows.count == 2 && rig.store.remoteReachability["devbox"] == .reachable }
        await rig.stop()

        #expect(Set(rig.rows.map(\.id)) == [rig.rowID(MonitorRig.first), rig.rowID(MonitorRig.second)])
        #expect(rig.rows.allSatisfy { $0.tool == .claudeCode })
        #expect(rig.store.remoteReachability["devbox"] == .reachable)
        #expect(rig.connection.lastSnapshot != nil)
        // The bundled helper is the one running, so its press-time checks
        // can be relied on.
        #expect(rig.connection.helperIsCurrent)
        // The mirror holds the host's files at their own paths.
        let mirrored = try #require(rig.connection.mirror.local(
            MonitorRig.transcript(MonitorRig.first, in: rig.home).path))
        #expect(FileManager.default.fileExists(atPath: mirrored.path))
    }

    /// A remote Codex or Antigravity answer waits for rows read after its
    /// click, so it asks for a poll now instead of waiting out the usual
    /// interval, and only a poll requested after it counts.
    @Test("an answer's poll request cuts the wait short", .enabled(if: pythonAvailable))
    func aWantedPollComesPromptly() async throws {
        let rig = try MonitorRig()
        defer { rig.remove() }
        rig.start(pollInterval: .seconds(120))
        await settle { rig.rows.count == 2 }
        let first = rig.connection.syncedThrough(.claudeCode)
        #expect(first > 0)
        let clock = ContinuousClock()
        let started = clock.now
        #expect(await RemoteMonitorSupervisor.awaitFreshPoll(rig.connection, tool: .claudeCode, timeout: .seconds(30)))
        #expect(clock.now - started < .seconds(30))
        #expect(rig.connection.syncedThrough(.claudeCode) > first)
        await rig.stop()
    }

    /// Paused, SwarmBar reads nothing by itself. Somebody who answers a row
    /// all the same means what its session asks now, which an answer on this
    /// Mac reads whether or not anything is paused.
    @Test("an answer gets its poll while SwarmBar is paused, and nothing else does", .enabled(if: pythonAvailable))
    func aWantedPollComesWhilePaused() async throws {
        let rig = try MonitorRig()
        defer { rig.remove() }
        rig.start()
        await settle { rig.rows.count == 2 }
        rig.store.pauseAll()
        func wanted() async -> Bool {
            await RemoteMonitorSupervisor.awaitFreshPoll(rig.connection, tool: .claudeCode, timeout: .seconds(10))
        }
        #expect(await wanted())
        // At most the one still to come that was asked for during another.
        let polls = rig.connection.snapshotsRequested
        try await Task.sleep(for: .seconds(1))
        #expect(rig.connection.snapshotsRequested <= polls + 1)
        #expect(await wanted())
        #expect(rig.store.isPaused)
        await rig.stop()
    }

    @Test("a failed poll keeps the rows and says the host is unreachable", .enabled(if: pythonAvailable))
    func failedPollKeepsRows() async throws {
        let rig = try MonitorRig()
        defer { rig.remove() }
        rig.start()
        await settle { rig.rows.count == 2 && rig.store.remoteReachability["devbox"] == .reachable }
        let before = rig.rows
        #expect(before.count == 2)

        // The helper goes away and the running one is stopped, so the next
        // launch fails the way a host that has gone dark does.
        try FileManager.default.removeItem(at: rig.script)
        await rig.connection.channel.shutdown()
        await settle {
            if case .unreachable = rig.store.remoteReachability["devbox"] { return true }
            return false
        }
        await rig.stop()

        guard case .unreachable = rig.store.remoteReachability["devbox"] else {
            Issue.record("expected unreachable, got \(String(describing: rig.store.remoteReachability["devbox"]))")
            return
        }
        #expect(rig.rows.map(\.id) == before.map(\.id))
        #expect(rig.rows.map(\.status) == before.map(\.status))
        // The rows stay, but which pane each process sat in is from before
        // the gap, and keys must not be aimed by it.
        #expect(rig.connection.lastSnapshot == nil)
    }

    /// Every poll opens with a ping, and a good one used to clear the
    /// failures before it. A mirror that refused each snapshot was then
    /// always on its first failure: polled every two seconds, a fresh
    /// helper and a full reship each time, more often than a healthy host.
    @Test("polls that fail behind a good ping back off to the cap, and one that completes clears it",
          .enabled(if: pythonAvailable))
    func failuresBehindAGoodPingBackOff() async throws {
        // A file where a directory of the mirror's path belongs, so every
        // write fails the way a full or unwritable disk makes it.
        let installs = InstallLog()
        let rig = try MonitorRig(mirrorPath: "blocker/mirror", installRunner: { _, _, _ in await installs.note() })
        defer { rig.remove() }
        let blocker = rig.base.appendingPathComponent("blocker")
        try Data().write(to: blocker)

        let log = PauseLog(), usual = Duration.seconds(10)
        rig.start(pollInterval: usual) { delay in
            switch log.note(delay) {
            case 7:
                try? FileManager.default.removeItem(at: blocker)
            case 8:
                try? FileManager.default.removeItem(at: blocker)
                try? Data().write(to: blocker)
            case 10...:
                try? await Task.sleep(for: .seconds(3600))
            default:
                break
            }
        }
        await settle(timeout: .seconds(60)) { log.delays.count >= 10 }
        await rig.stop()

        #expect(Array(log.delays.prefix(10)) == [2, 4, 8, 16, 32, 60, 60].map { .seconds($0) }
            + [usual] + [.seconds(2), .seconds(4)])
        // The reinstall waits at the cap for a helper that does not answer.
        // This one always did.
        #expect(await installs.calls == 0)
        guard case .unreachable = rig.store.remoteReachability["devbox"] else {
            Issue.record("expected unreachable, got \(String(describing: rig.store.remoteReachability["devbox"]))")
            return
        }
    }

    /// It answers every ping, so nothing but the poll itself can say that
    /// it is broken.
    @Test("a helper that sends noise for a snapshot is cut off and backed off", .enabled(if: pythonAvailable))
    func aNoisyHelperBacksOff() async throws {
        let rig = try MonitorRig(
            launch: { try scriptedHelper(in: $0, pingReply: stalePing, noise: 100_000) },
            installRunner: { _, _, _ in
                throw HelperInstaller.InstallFailure(message: "synthetic", stderr: "")
            })
        defer { rig.remove() }
        let log = PauseLog()
        rig.start { delay in
            if log.note(delay) >= 5 { try? await Task.sleep(for: .seconds(3600)) }
        }
        await settle(timeout: .seconds(30)) { log.delays.count >= 5 }
        await rig.stop()
        #expect(Array(log.delays.prefix(5)) == [2, 4, 8, 16, 32].map { .seconds($0) })
        #expect(rig.connection.channel.stdoutAllowance.held == 0)
    }

    /// Declining a request starts nothing. It did, and a host that sent one
    /// and went was started again by the answer to it, about twice a second
    /// for as long as it liked, while its failures stood at the longest wait.
    @Test("a host that asks for an approval and goes is started once for each poll", .enabled(if: pythonAvailable))
    func askingAndGoingEarnsNoOtherStart() async throws {
        let rig = try MonitorRig(
            launch: { base in
                // Gone by the time it asks, with its output still open, so
                // the Mac has the request before it knows.
                let source = """
                import json, os, time, uuid
                if os.fork():
                    os._exit(0)
                time.sleep(0.1)
                print(json.dumps({
                    "event": "hook", "rid": uuid.uuid4().hex, "home": "/home/a", "user": "a",
                    "path": "/hook/PermissionRequest", "peer": ["sh"], "held": True,
                    "body": {"session_id": str(uuid.uuid4()), "tool_name": "Bash", "tool_input": {"command": "ls"}}}),
                    flush=True)
                time.sleep(0.3)
                """
                let path = base.appendingPathComponent("asks-and-goes.py").path
                try source.write(toFile: path, atomically: true, encoding: .utf8)
                return .local(python: "/usr/bin/python3", script: path, homes: [])
            },
            installRunner: { _, _, _ in
                throw HelperInstaller.InstallFailure(message: "synthetic", stderr: "")
            })
        defer { rig.remove() }
        let server = HookServer(store: rig.store, localHome: rig.base)
        rig.store.approvalResponder = server
        let relay = RemoteHookRelay(connection: rig.connection, hookServer: server)
        let relaying = Task { await relay.run() }
        defer { relaying.cancel() }

        let log = PauseLog(), store = rig.store, polls = 6
        @Sendable @MainActor func shown(_ requests: Int) async {
            await settle { store.sessions.count >= requests }
        }
        rig.start { delay in
            let count = log.note(delay)
            // This one's request is on screen, and declined, before the next.
            await shown(count)
            try? await Task.sleep(for: count < polls ? .milliseconds(50) : .seconds(3600))
        }
        await settle(timeout: .seconds(40)) { log.delays.count >= polls }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await rig.connection.channel.generation == polls)
        #expect(store.sessions.count == polls)
        #expect(Array(log.delays.prefix(polls)) == [2, 4, 8, 16, 32, 60].map { .seconds($0) })
        await rig.stop()
    }

    @Test("a healthy host keeps its usual pace after one bad poll", .enabled(if: pythonAvailable))
    func oneBadPollCostsOneShortWait() async throws {
        let rig = try MonitorRig(mirrorPath: "blocker/mirror")
        defer { rig.remove() }
        let blocker = rig.base.appendingPathComponent("blocker")
        try Data().write(to: blocker)

        let log = PauseLog(), usual = Duration.seconds(10)
        rig.start(pollInterval: usual) { delay in
            let count = log.note(delay)
            if count == 1 { try? FileManager.default.removeItem(at: blocker) }
            if count >= 4 { try? await Task.sleep(for: .seconds(3600)) }
        }
        await settle(timeout: .seconds(30)) { log.delays.count >= 4 }
        await rig.stop()
        #expect(Array(log.delays.prefix(4)) == [.seconds(2), usual, usual, usual])
        #expect(rig.rows.count == 2)
        #expect(rig.store.remoteReachability["devbox"] == .reachable)
    }

    @Test("a restarted helper resets the mirror", .enabled(if: pythonAvailable))
    func restartedHelperResetsMirror() async throws {
        let rig = try MonitorRig()
        defer { rig.remove() }
        rig.start()
        await settle { rig.rows.count == 2 }
        #expect(rig.rows.count == 2)

        // Something only a reset changes: the mirror file of a transcript
        // that does not change. A poll on the same stream lists it with no
        // chunks and leaves the file alone; a reset deletes it and the
        // fresh stream ships it into a new file.
        let kept = try #require(rig.connection.mirror.local(
            MonitorRig.transcript(MonitorRig.first, in: rig.home).path))
        func inode(_ url: URL) -> UInt64? {
            var info = stat()
            return lstat(url.path, &info) == 0 ? UInt64(info.st_ino) : nil
        }
        let original = try #require(inode(kept))
        // Anything outside every home, by contrast, goes on the very next
        // poll: no snapshot accounts for it.
        let stray = rig.connection.mirror.root.appendingPathComponent("stray")
        try Data("stray".utf8).write(to: stray)
        let shipped = try #require(rig.connection.lastSnapshot)
        await settle { rig.connection.lastSnapshot?.now != shipped.now }
        #expect(rig.connection.lastSnapshot?.stream == shipped.stream)
        #expect(inode(kept) == original, "a poll on the same stream kept the file")
        #expect(!FileManager.default.fileExists(atPath: stray.path), "a path outside every home outlived a poll")

        // During the gap a session goes away on the host.
        let gone = MonitorRig.transcript(MonitorRig.second, in: rig.home)
        try FileManager.default.removeItem(at: gone)
        await rig.connection.channel.shutdown()
        await settle { rig.connection.lastSnapshot?.stream != shipped.stream && rig.rows.count == 1 }
        await rig.stop()

        #expect(rig.connection.lastSnapshot?.stream != shipped.stream)
        #expect(inode(kept) != nil && inode(kept) != original, "the reset did not replace the file")
        let mirrored = try #require(rig.connection.mirror.local(gone.path))
        #expect(!FileManager.default.fileExists(atPath: mirrored.path))
        #expect(rig.rows.map(\.id) == [rig.rowID(MonitorRig.first)])
    }

    @Test("removing a host deletes its mirror", .enabled(if: pythonAvailable))
    func removingHostDeletesItsMirror() async throws {
        let base = try freshBase("remote-supervisor")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home/u")
        try MonitorRig.writeTranscript(MonitorRig.first, in: home)
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let mirrorRoot = base.appendingPathComponent("mirror")

        let store = SessionStore(defaults: TestPreferences())
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        let supervisor = RemoteMonitorSupervisor(store: store, registry: registry) { host in
            let connection = RemoteHostConnection(
                host: host,
                channel: SSHChannel(launch: .local(
                    python: "/usr/bin/python3", script: script.path, homes: [home.path])),
                mirror: RemoteMirror(root: mirrorRoot))
            return (RemoteHostMonitor(connection: connection, pollInterval: .milliseconds(100)), connection)
        }
        registry.onChange = { [supervisor] in supervisor.reconcile() }

        let host = RemoteHost(alias: "devbox", displayName: "devbox")
        registry.upsert(host)
        #expect(supervisor.connection(forHostID: host.id)?.host == host)
        #expect(supervisor.connection(forHostName: "devbox")?.host == host)
        await settle { store.sessions.contains { $0.host == "devbox" } }
        #expect(FileManager.default.fileExists(atPath: mirrorRoot.path))

        registry.remove(id: host.id)
        #expect(supervisor.connection(forHostID: host.id) == nil)
        #expect(supervisor.connection(forHostName: "devbox") == nil)
        await settle { !FileManager.default.fileExists(atPath: mirrorRoot.path) }
        #expect(!FileManager.default.fileExists(atPath: mirrorRoot.path))
        #expect(!store.sessions.contains { $0.host == "devbox" })
    }

    /// The rollout doesn't say that Codex asks, so its server is asked, and
    /// what it says reaches the row in the same poll.
    @Test("a prompt only Codex's server knows of shows on the row", .enabled(if: pythonAvailable))
    func aPromptOnlyTheServerKnowsOfShows() async throws {
        let thread = "0198a6b9-3333-7abc-9def-0123456789ab"
        let rig = try MonitorRig(launch: {
            try codexHelper(in: $0, thread: thread, waiting: #"{"ok": True, "waiting": request["threads"]}"#)
        })
        defer { rig.remove() }
        rig.start()
        await settle { rig.rows.first?.status.needsAttention == true }
        await rig.stop()
        let row = try #require(rig.rows.first)
        #expect(row.status == .waitingApproval(command: "make"))
        #expect(row.id == RemoteIdentity.sessionID(
            hostID: rig.host.id, home: "/home/u", localID: try #require(UUID(uuidString: thread))))
        let asked = try String(contentsOf: rig.base.appendingPathComponent("asked.log"), encoding: .utf8)
        #expect(asked.hasPrefix(#"["/home/u", ["\#(thread)"]]"#))
    }

    /// A home whose own process keeps the answer back costs every other home
    /// on the host the wait once, and not at every poll.
    @Test("a home that keeps its answer back is left alone", .enabled(if: pythonAvailable))
    func aSilentHomeIsAskedOnce() async throws {
        let rig = try MonitorRig(launch: {
            try codexHelper(in: $0, thread: "0198a6b9-3333-7abc-9def-0123456789ab",
                            waiting: #"{"ok": False, "error": "no word from its owner's child"}"#)
        })
        defer { rig.remove() }
        let pauses = PauseLog()
        rig.start(pause: { _ = pauses.note($0) })
        await settle { pauses.delays.count >= 4 }
        await rig.stop()
        #expect(rig.rows.first?.status.needsAttention == false)
        let asked = try String(contentsOf: rig.base.appendingPathComponent("asked.log"), encoding: .utf8)
        #expect(asked.split(separator: "\n").count == 1)
    }

    @Test("a tool the pass cannot vouch for keeps its rows", .enabled(if: pythonAvailable))
    func unverifiedToolsKeepTheirRows() async throws {
        let rig = try MonitorRig(launch: {
            try scriptedHelper(in: $0, pingReply: stalePing, processesFailed: true)
        })
        defer { rig.remove() }
        let kept = AgentSession(
            tool: .codex, projectName: "demo", status: .working(activity: "thinking"), host: "devbox")
        rig.store.sync(tool: .codex, host: "devbox", sessions: [kept])
        rig.start()
        await settle { rig.connection.lastSnapshot != nil && rig.store.remoteReachability["devbox"] == .reachable }
        await rig.stop()

        // A failed process list leaves every tool unverified, so an empty
        // result must not read as "nothing running there".
        #expect(rig.connection.lastSnapshot?.processesFailed == true)
        #expect(rig.rows.map(\.id) == [kept.id])
    }

    @Test("a helper sudo will not update keeps polling and asks for setup", .enabled(if: pythonAvailable))
    func staleHelperNeedingSudoKeepsPolling() async throws {
        let rig = try MonitorRig(
            watchAs: .everyUser,
            launch: { try scriptedHelper(in: $0, pingReply: stalePing) },
            installRunner: { _, _, _ in
                throw HelperInstaller.InstallFailure(
                    message: "helper install exited 1: sudo: a password is required",
                    stderr: "sudo: a password is required\n")
            })
        defer { rig.remove() }
        rig.start()
        await settle { rig.connection.lastSnapshot != nil }
        await rig.stop()

        #expect(rig.connection.lastSnapshot?.stream == "old-helper")
        #expect(rig.store.remoteReachability["devbox"] == .needsSetup(HelperInstaller.updateNeedsSetupMessage))
        #expect(HelperInstaller.updateNeedsSetupMessage
            == "SwarmBar was updated. Run the setup command again to update its helper.")
    }

    /// A host that needs setup and then goes dark reads Cannot reach, not
    /// Needs setup: setup can only be asked of a host that answers, and the
    /// rows' "Cannot reach" note depends on it.
    @Test("a host needing setup that goes dark reads unreachable", .enabled(if: pythonAvailable))
    func needsSetupHostGoingDarkIsUnreachable() async throws {
        let rig = try MonitorRig(
            watchAs: .everyUser,
            launch: { try scriptedHelper(in: $0, pingReply: stalePing) },
            installRunner: { _, _, _ in
                throw HelperInstaller.InstallFailure(
                    message: "helper install exited 1: sudo: a password is required",
                    stderr: "sudo: a password is required\n")
            })
        defer { rig.remove() }
        rig.start()
        await settle { rig.store.remoteReachability["devbox"] == .needsSetup(HelperInstaller.updateNeedsSetupMessage) }
        #expect(rig.store.remoteReachability["devbox"] == .needsSetup(HelperInstaller.updateNeedsSetupMessage))

        try FileManager.default.removeItem(at: rig.base.appendingPathComponent("scripted-helper.py"))
        await rig.connection.channel.shutdown()
        await settle {
            if case .unreachable = rig.store.remoteReachability["devbox"] { return true }
            return false
        }
        await rig.stop()
        guard case .unreachable = rig.store.remoteReachability["devbox"] else {
            Issue.record("expected unreachable, got \(String(describing: rig.store.remoteReachability["devbox"]))")
            return
        }
    }

    /// A push that fails for some reason other than sudo leaves the host
    /// reading reachable while the old helper keeps answering. That helper
    /// ignores the press-time pid and comm check, so it must not be trusted
    /// with keys.
    @Test("a stale helper on a reachable host is not current", .enabled(if: pythonAvailable))
    func staleHelperOnReachableHostIsNotCurrent() async throws {
        let rig = try MonitorRig(
            launch: { try scriptedHelper(in: $0, pingReply: stalePing) },
            installRunner: { _, _, _ in
                throw HelperInstaller.InstallFailure(
                    message: "helper install exited 255: connection reset", stderr: "connection reset\n")
            })
        defer { rig.remove() }
        rig.start()
        await settle { rig.connection.lastSnapshot != nil && rig.store.remoteReachability["devbox"] == .reachable }
        await rig.stop()

        #expect(rig.store.remoteReachability["devbox"] == .reachable)
        #expect(rig.connection.lastSnapshot?.stream == "old-helper")
        #expect(!rig.connection.helperIsCurrent)
    }
}

extension HeldReaderTests {
    /// The reader is stopped on its first line here, in the middle of what
    /// the helper sent. Whoever removes the host is not made to wait for it,
    /// and once it looks up it must stop rather than read on.
    @Test("removing a host ends its helper's reader", .enabled(if: pythonAvailable))
    @MainActor func removingHostEndsItsReader() async throws {
        let base = try freshBase("remote-supervisor")
        defer { try? FileManager.default.removeItem(at: base) }
        let gate = ReaderGate()
        defer { gate.open() }
        let channel = SSHChannel(
            launch: try scriptedHelper(in: base, pingReply: stalePing, noise: SSHChannel.maxStrayLines / 2),
            log: gate.log)
        let store = SessionStore(defaults: TestPreferences())
        let registry = RemoteHostRegistry(defaults: TestPreferences())
        let supervisor = RemoteMonitorSupervisor(store: store, registry: registry) { host in
            let connection = RemoteHostConnection(
                host: host, channel: channel, mirror: RemoteMirror(root: base.appendingPathComponent("mirror")))
            let monitor = RemoteHostMonitor(connection: connection, installRunner: { _, _, _ in
                throw HelperInstaller.InstallFailure(message: "synthetic", stderr: "")
            })
            return (monitor, connection)
        }
        registry.onChange = { [supervisor] in supervisor.reconcile() }
        let host = RemoteHost(alias: "devbox", displayName: "devbox")
        registry.upsert(host)
        await settle { gate.lines == 1 }
        #expect(channel.stdoutAllowance.readers == 1)

        registry.remove(id: host.id)
        var events = channel.events.makeAsyncIterator()
        #expect(await events.next()?.name == HelperEvent.helperExited)
        gate.open()
        await settle { channel.stdoutAllowance.readers == 0 }
        #expect(channel.stdoutAllowance.readers == 0)
        #expect(channel.stdoutAllowance.held == 0)
        #expect(gate.lines == 1)
    }
}

@Suite("Helper installer")
struct HelperInstallerTests {
    @Test("a local helper whose hash matches is left alone", .enabled(if: pythonAvailable))
    func matchingLocalHelperIsCurrent() async throws {
        let base = try freshBase("helper-installer")
        defer { try? FileManager.default.removeItem(at: base) }
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let channel = SSHChannel(launch: .local(python: "/usr/bin/python3", script: script.path, homes: [base.path]))
        let log = InstallLog()
        let outcome = await HelperInstaller.ensureInstalled(
            alias: "devbox", watchAs: .everyUser, channel: channel,
            runner: { _, _, _ in await log.note() })
        await channel.shutdown()
        #expect(outcome == .current)
        #expect(await log.calls == 0)
    }

    @Test("a stale helper is pushed and the channel restarted", .enabled(if: pythonAvailable))
    func staleHelperIsPushed() async throws {
        let base = try freshBase("helper-installer")
        defer { try? FileManager.default.removeItem(at: base) }
        let channel = SSHChannel(launch: try scriptedHelper(in: base, pingReply: stalePing))
        let log = InstallLog()
        let outcome = await HelperInstaller.ensureInstalled(
            alias: "devbox", watchAs: .loginUser, channel: channel,
            runner: { data, alias, watchAs in
                #expect(!data.isEmpty)
                #expect(alias == "devbox")
                #expect(watchAs == .loginUser)
                await log.note()
            })
        #expect(outcome == .installed)
        #expect(await log.calls == 1)
        // The next request runs a fresh process, which is the pushed helper.
        let generation = await channel.generation
        _ = try await channel.request("ping")
        #expect(await channel.generation == generation + 1)
        await channel.shutdown()
    }

    @Test("sudo asking for a password means setup, but only when watching every user",
          .enabled(if: pythonAvailable))
    func sudoPasswordNeedsSetup() async throws {
        let base = try freshBase("helper-installer")
        defer { try? FileManager.default.removeItem(at: base) }
        for (watchAs, stderr) in [
            (WatchAs.everyUser, "sudo: a password is required\n"),
            (WatchAs.everyUser, "Warning: synthetic banner\nsudo: a terminal is required to read the password\n"),
            (WatchAs.loginUser, "sudo: a password is required\n"),
        ] {
            let channel = SSHChannel(launch: try scriptedHelper(in: base, pingReply: stalePing))
            let outcome = await HelperInstaller.ensureInstalled(
                alias: "devbox", watchAs: watchAs, channel: channel,
                runner: { _, _, _ in
                    throw HelperInstaller.InstallFailure(message: "helper install exited 1", stderr: stderr)
                })
            await channel.shutdown()
            if watchAs == .everyUser {
                #expect(outcome == .needsSetup(HelperInstaller.updateNeedsSetupMessage))
            } else {
                #expect(outcome == .failed("helper install exited 1"))
            }
        }
    }

    @Test("a ping answered with ok false counts as a failure", .enabled(if: pythonAvailable))
    func refusedPingIsAFailure() async throws {
        let base = try freshBase("helper-installer")
        defer { try? FileManager.default.removeItem(at: base) }
        let channel = SSHChannel(launch: try scriptedHelper(
            in: base, pingReply: #"{"ok": False, "error": "synthetic"}"#))
        let check = await HelperInstaller.check(channel: channel)
        guard case .unreachable = check else {
            Issue.record("expected unreachable, got \(check)")
            return
        }
        #expect(await channel.currentBackoff == 2)
        #expect(await channel.reachability != .reachable)
    }

    @Test("a local launch is never installed over ssh", .enabled(if: pythonAvailable))
    func localLaunchNeverInstalls() async throws {
        let base = try freshBase("helper-installer")
        defer { try? FileManager.default.removeItem(at: base) }
        let channel = SSHChannel(launch: try scriptedHelper(in: base, pingReply: stalePing))
        let outcome = await HelperInstaller.ensureInstalled(alias: "devbox", watchAs: .everyUser, channel: channel)
        await channel.shutdown()
        guard case .failed = outcome else {
            Issue.record("expected failed, got \(outcome)")
            return
        }
    }
}
