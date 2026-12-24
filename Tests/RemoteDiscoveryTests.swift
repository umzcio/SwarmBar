import Foundation
import SQLite3
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// One synthetic host home holding state for every tool, the real helper
/// run locally against it, and the mirror its snapshot lands in. The
/// helper's own process table is swapped for a synthetic one before
/// discovery runs: the real table is this Mac's, which holds whatever
/// agents happen to be running here, and none of them belong to the
/// synthetic home.
private struct Rig {
    static let claudeID = UUID(uuidString: "6f1c2a44-0b7e-4d0e-9a51-3c2d8e7f9a10")!
    static let codexID = "0198a6b9-1111-7abc-9def-0123456789ab"
    static let grokID = "3a9b7c1d-2e4f-4a6b-8c0d-1e2f3a4b5c6d"
    static let conversation = "c0ffee00-1111-4222-8333-444455556666"

    static let claudePid = 4101
    static let codexPid = 4102
    static let kimiPid = 4103
    static let bearPid = 4104
    static let openCodePid = 4105
    static let grokPid = 4106
    static let agyPid = 4107

    let base: URL
    let home: String
    let mirror: RemoteMirror
    let snapshot: RemoteSnapshot

    /// The temp home and its mirror, both under `base`.
    func remove() {
        try? FileManager.default.removeItem(at: base)
    }

    /// `pidOffset` shifts every pid the rig writes or lists, so a test can
    /// push them all past what a pid_t holds.
    static func make(pidOffset: Int = 0) async throws -> Rig {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-discovery-\(UUID().uuidString)")
        do {
            return try await make(base: base, pidOffset: pidOffset)
        } catch {
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    private static func make(base: URL, pidOffset: Int) async throws -> Rig {
        let home = base.appendingPathComponent("home/u")
        try writeHome(home, pidOffset: pidOffset)

        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let channel = SSHChannel(launch: .local(
            python: "/usr/bin/python3", script: script.path, homes: [home.path]))
        let shipped: RemoteSnapshot
        do {
            shipped = try await channel.snapshot()
        } catch {
            await channel.shutdown()
            throw error
        }
        await channel.shutdown()

        let mirror = RemoteMirror(root: base.appendingPathComponent("mirror"))
        try mirror.apply(shipped)
        return Rig(
            base: base, home: home.path, mirror: mirror,
            snapshot: shipped.replacingProcesses(
                processes(home: home.path, pidOffset: pidOffset), failed: false))
    }

    /// The synthetic process table: one live process per tool, each placed
    /// where that tool's liveness looks for it.
    static func processes(home: String, pidOffset: Int = 0) -> [RemoteProcessRecord] {
        let agy = home + "/.gemini/antigravity-cli"
        let rollout = home + "/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(codexID).jsonl"
        return [
            record(claudePid + pidOffset, "claude", cwd: "/home/u/claude-proj"),
            record(codexPid + pidOffset, "codex", cwd: "/home/u/demo", open: [rollout]),
            record(kimiPid + pidOffset, "kimi-code", cwd: "/home/u/kimi-proj"),
            record(bearPid + pidOffset, "bearcode", cwd: "/home/u/bear-proj"),
            record(openCodePid + pidOffset, "opencode", cwd: "/home/u/open-proj"),
            record(grokPid + pidOffset, "grok", cwd: "/home/u/grok-proj"),
            record(
                agyPid + pidOffset, "agy", cwd: "/home/u/agy-proj",
                open: [agy + "/presence/\(conversation).lock"], screen: "synthetic screen"),
        ]
    }

    static func record(
        _ pid: Int, _ comm: String, cwd: String, open: [String] = [],
        openFailed: Bool = false, screen: String? = nil
    ) -> RemoteProcessRecord {
        RemoteProcessRecord(
            pid: pid, ppid: 1, user: "u", comm: comm, args: comm, cwd: cwd, tty: "pts/1",
            pane: nil, open: open, openFailed: openFailed, screen: screen)
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func writeHome(_ home: URL, pidOffset: Int) throws {
        let iso = ISO8601DateFormatter().string(from: .now)
        let claudePid = claudePid + pidOffset, grokPid = grokPid + pidOffset

        try write(
            try fixture("claude-working"),
            to: home.appendingPathComponent(".claude/projects/-home-u-claude-proj/\(claudeID.uuidString.lowercased()).jsonl"))
        try write(
            "{\"sessionId\":\"\(claudeID.uuidString.lowercased())\",\"pid\":\(claudePid)}",
            to: home.appendingPathComponent(".claude/sessions/\(claudePid).json"))

        try write(
            try fixture("codex-running"),
            to: home.appendingPathComponent(
                ".codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(codexID).jsonl"))

        for (dot, project, uuid) in [
            (".kimi-code", "kimi-proj", "5e2d1c0b-aaaa-4bbb-8ccc-0d1e2f3a4b5c"),
            (".bearcode", "bear-proj", "7a6b5c4d-dddd-4eee-9fff-1a2b3c4d5e6f"),
        ] {
            let root = home.appendingPathComponent(dot)
            // The index names the session directory by its absolute path on
            // the host, exactly as the tool writes it.
            let sessionDir = root.appendingPathComponent("sessions/wd_\(project)_ab12cd/session_\(uuid)")
            try write(
                "{\"sessionId\":\"session_\(uuid)\",\"sessionDir\":\"\(sessionDir.path)\",\"workDir\":\"/home/u/\(project)\"}\n",
                to: root.appendingPathComponent("session_index.jsonl"))
            try write(
                "{\"workDir\":\"/home/u/\(project)\",\"updatedAt\":\"\(iso)\"}",
                to: sessionDir.appendingPathComponent("state.json"))
            try write(
                try fixture("kimi-wire"),
                to: sessionDir.appendingPathComponent("agents/main/wire.jsonl"))
        }

        try writeOpenCodeDB(home.appendingPathComponent(".local/share/opencode/opencode.db"))

        try write(
            "{\"info\":{\"id\":\"\(grokID)\",\"cwd\":\"/home/u/grok-proj\"},\"created_at\":\"\(iso)\",\"updated_at\":\"\(iso)\"}",
            to: home.appendingPathComponent(".grok/sessions/%2Fhome%2Fu%2Fgrok-proj/\(grokID)/summary.json"))
        try write(
            "[{\"session_id\":\"\(grokID)\",\"pid\":\(grokPid)}]",
            to: home.appendingPathComponent(".grok/active_sessions.json"))

        let agy = home.appendingPathComponent(".gemini/antigravity-cli")
        try write("", to: agy.appendingPathComponent("presence/\(conversation).lock"))
        try write(
            try fixture("agy-working"),
            to: agy.appendingPathComponent("brain/\(conversation)/.system_generated/logs/transcript.jsonl"))
        let millis = Int(Date.now.timeIntervalSince1970 * 1000)
        try write(
            "{\"conversationId\":\"\(conversation)\",\"workspace\":\"/home/u/agy-proj\",\"display\":\"synthetic prompt\",\"timestamp\":\(millis)}\n",
            to: agy.appendingPathComponent("history.jsonl"))
    }

    private static func writeOpenCodeDB(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let millis = Int(Date.now.timeIntervalSince1970 * 1000)
        let sql = """
        CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT);
        INSERT INTO session VALUES ('ses_synthetic', '/home/u/open-proj', 'synthetic', \(millis), \(millis), NULL);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
}

private extension RemoteSnapshot {
    /// The synthetic table belongs to user `u`, so every home is handed to
    /// `u` as well. The helper names the temp home's real owner, which is
    /// whoever runs the tests on this Mac.
    func replacingProcesses(_ processes: [RemoteProcessRecord], failed: Bool) -> RemoteSnapshot {
        RemoteSnapshot(
            ok: ok, protocolVersion: protocolVersion, stream: stream, hostname: hostname,
            system: system, now: now, homes: homes.map { RemoteHome(path: $0.path, user: "u") },
            files: files, dirs: dirs, omitted: omitted,
            warnings: warnings, processes: processes, processesFailed: failed)
    }
}

@Suite("Remote discovery")
struct RemoteDiscoveryTests {
    let hostID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!

    @Test("every tool produces a row tagged with its host", .enabled(if: pythonAvailable))
    func everyToolProducesARowWithHost() async throws {
        let rig = try await Rig.make()
        defer { rig.remove() }
        let result = RemoteDiscovery.sessions(
            snapshot: rig.snapshot, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: .now)
        for tool in AgentTool.allCases {
            let rows = result[tool] ?? []
            #expect(rows.count == 1, "\(tool) produced \(rows.count) rows")
            #expect(rows.allSatisfy { $0.host == "devbox" && $0.tool == tool })
            #expect(rows.allSatisfy { $0.processAlive }, "\(tool) should be alive")
        }
        // Pids come through from discovery, and screen text from the
        // process record, so remote answering has something to aim at.
        #expect(result[.claudeCode]?.first?.pid == pid_t(Rig.claudePid))
        #expect(result[.codex]?.first?.pid == pid_t(Rig.codexPid))
        #expect(result[.kimiCode]?.first?.pid == pid_t(Rig.kimiPid))
        #expect(result[.bearCode]?.first?.pid == pid_t(Rig.bearPid))
        #expect(result[.openCode]?.first?.pid == pid_t(Rig.openCodePid))
        #expect(result[.grokBuild]?.first?.pid == pid_t(Rig.grokPid))
        #expect(result[.antigravity]?.first?.pid == pid_t(Rig.agyPid))
        #expect(result[.antigravity]?.first?.projectName == "agy-proj")
    }

    /// The snapshot decoder refuses such a table, so this hands the facts
    /// over undecoded to prove the monitors cannot trap on one either: a
    /// pid read back from lsof-style output, from a cwd match, from a held
    /// file or from a tool's own state file all narrow to pid_t.
    @Test("pids past what a pid_t holds give rows without a pid, never a trap",
          .enabled(if: pythonAvailable))
    func outOfRangePidsNeverTrap() async throws {
        let rig = try await Rig.make(pidOffset: Int(UInt32.max))
        defer { rig.remove() }
        let result = RemoteDiscovery.sessions(
            snapshot: rig.snapshot, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: .now)
        for tool in AgentTool.allCases {
            let rows = result[tool] ?? []
            #expect(rows.count == 1, "\(tool) produced \(rows.count) rows")
            #expect(rows.allSatisfy { $0.pid == nil }, "\(tool) kept a pid it cannot hold")
        }
    }

    /// find_01L2yVWxi9SbaLkSZJz9Fqap: every row carries the home it was
    /// read from and that home's owner, as the snapshot's `homes` names
    /// them, so the popover can say whose session it is.
    @Test("every row carries its home and that home's owner", .enabled(if: pythonAvailable))
    func everyRowCarriesItsHomeAndOwner() async throws {
        let rig = try await Rig.make()
        defer { rig.remove() }
        let result = RemoteDiscovery.sessions(
            snapshot: rig.snapshot, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: .now)
        let rows = result.values.flatMap { $0 }
        #expect(rows.count == AgentTool.allCases.count)
        #expect(rows.allSatisfy { $0.remoteHome == rig.home && $0.remoteOwner == "u" })
    }

    @Test("session ids are scoped to the host", .enabled(if: pythonAvailable))
    func idsAreHostScoped() async throws {
        let rig = try await Rig.make()
        defer { rig.remove() }
        let result = RemoteDiscovery.sessions(
            snapshot: rig.snapshot, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: .now)
        let claude = try #require(result[.claudeCode]?.first)
        #expect(claude.id == RemoteIdentity.sessionID(
            hostID: hostID, home: rig.home, localID: Rig.claudeID))
        #expect(claude.id != Rig.claudeID)
        let codex = try #require(result[.codex]?.first)
        let codexLocal = try #require(UUID(uuidString: Rig.codexID))
        #expect(codex.id == RemoteIdentity.sessionID(hostID: hostID, home: rig.home, localID: codexLocal))
    }

    @Test("the Claude status is what the local parser reads", .enabled(if: pythonAvailable))
    func claudeStatusMatchesLocalParser() async throws {
        let rig = try await Rig.make()
        defer { rig.remove() }
        let now = Date.now
        let result = RemoteDiscovery.sessions(
            snapshot: rig.snapshot, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: now)
        let expected = try #require(ClaudeSessionParser.parse(tail: try fixture("claude-working"), now: now))
        #expect(result[.claudeCode]?.first?.status == expected.status)
        #expect(result[.claudeCode]?.first?.projectName == "demo")
    }

    @Test("one tool in one home contributes at most a fixed number of rows, the newest")
    func sessionsPerToolAndHomeAreCapped() {
        let now = Date.now
        let sessions = (0..<12).map { index in
            AgentSession(
                id: StableID.uuid(for: "s\(index)"), tool: .kimiCode, projectName: "p\(index)",
                projectPath: nil, status: .idle,
                startedAt: now, lastActivityAt: now.addingTimeInterval(TimeInterval(-index)))
        }
        let kept = RemoteDiscovery.capped(sessions.shuffled(), limit: 5)
        #expect(kept.map(\.projectName) == ["p0", "p1", "p2", "p3", "p4"])
        #expect(RemoteDiscovery.capped(sessions, limit: 20).count == 12)
        #expect(RemoteDiscovery.maxSessionsPerToolAndHome > 0)
    }

    @Test("an empty snapshot still answers for all seven tools")
    func allSevenKeysPresent() {
        let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-discovery-\(UUID().uuidString)"))
        let snapshot = RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: [], files: [], dirs: [], omitted: [], warnings: [], processes: [],
            processesFailed: false)
        let result = RemoteDiscovery.sessions(
            snapshot: snapshot, mirror: mirror, hostID: hostID, hostName: "devbox", now: .now)
        #expect(Set(result.keys) == Set(AgentTool.allCases))
        #expect(result.values.allSatisfy { $0.isEmpty })
    }

    @Test("a failed process list marks nothing alive", .enabled(if: pythonAvailable))
    func failedProcessListMarksNothingAlive() async throws {
        let rig = try await Rig.make()
        defer { rig.remove() }
        let failed = rig.snapshot.replacingProcesses(Rig.processes(home: rig.home), failed: true)
        let result = RemoteDiscovery.discover(
            snapshot: failed, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: .now)
        let rows = result.sessions.values.flatMap { $0 }
        #expect(!rows.isEmpty)
        #expect(rows.allSatisfy { !$0.processAlive && $0.pid == nil })
        #expect(result.processesFailed)
        #expect(result.warnings.contains { $0.contains("process list") })
        #expect(result.unverifiedTools == Set(AgentTool.allCases))
    }

    @Test("a readable process table verifies every tool", .enabled(if: pythonAvailable))
    func readableTableVerifiesEveryTool() async throws {
        let rig = try await Rig.make()
        defer { rig.remove() }
        let result = RemoteDiscovery.discover(
            snapshot: rig.snapshot, mirror: rig.mirror, hostID: hostID, hostName: "devbox", now: .now)
        #expect(result.unverifiedTools.isEmpty)
        #expect(result.warnings.isEmpty)
    }

    @Test("a home the mirror cannot hold is skipped with a warning")
    func unsafeHomeIsSkipped() {
        let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-discovery-\(UUID().uuidString)"))
        let snapshot = RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: [RemoteHome(path: "/home/../etc", user: "u")], files: [], dirs: [], omitted: [],
            warnings: [], processes: [], processesFailed: false)
        let result = RemoteDiscovery.discover(
            snapshot: snapshot, mirror: mirror, hostID: hostID, hostName: "devbox", now: .now)
        #expect(result.warnings.contains { $0.contains("/home/../etc") })
        #expect(result.sessions.values.allSatisfy { $0.isEmpty })
        // Its sessions could not be read, not found gone, so no tool's
        // empty result may be synced.
        #expect(result.unverifiedTools == Set(AgentTool.allCases))
    }
}

/// Discovery over a mirror written by hand rather than by the helper, for
/// the cases that turn on the process table and not on what was shipped.
@Suite("Remote discovery against a hand-built mirror")
struct RemoteDiscoveryMirrorTests {
    let hostID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-discovery-\(UUID().uuidString)"))

    private func write(_ text: String, remote path: String) throws {
        let url = try #require(mirror.local(path))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func snapshot(
        homes: [RemoteHome], processes: [RemoteProcessRecord], over: [String]? = nil,
        files: [RemoteFileRecord] = []
    ) -> RemoteSnapshot {
        RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: homes, files: files, dirs: [], omitted: [], warnings: [], processes: processes,
            processesFailed: false, processesOver: over)
    }

    private func discover(_ snapshot: RemoteSnapshot) -> RemoteDiscovery.Result {
        RemoteDiscovery.discover(
            snapshot: snapshot, mirror: mirror, hostID: hostID, hostName: "devbox", now: .now)
    }

    /// One Kimi session under /home/u, working in /home/u/proj.
    private func writeKimiSession(sessionDir: String = "/home/u/.kimi-code/sessions/wd_proj_ab12/session_a") throws {
        try write(
            "{\"sessionId\":\"session_a\",\"sessionDir\":\"\(sessionDir)\",\"workDir\":\"/home/u/proj\"}\n",
            remote: "/home/u/.kimi-code/session_index.jsonl")
        let iso = ISO8601DateFormatter().string(from: .now)
        try write(
            "{\"workDir\":\"/home/u/proj\",\"updatedAt\":\"\(iso)\"}",
            remote: "/home/u/.kimi-code/sessions/wd_proj_ab12/session_a/state.json")
    }

    @Test func anotherUsersProcessNeverMarksASessionAlive() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        try writeKimiSession()
        let homes = [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/root", user: "root")]
        // root runs kimi in u's project directory, under a higher pid.
        let rootKimi = Rig.record(900, "kimi-code", cwd: "/home/u/proj")
        let rootOwned = RemoteProcessRecord(
            pid: rootKimi.pid, ppid: 1, user: "root", comm: rootKimi.comm, args: rootKimi.args,
            cwd: rootKimi.cwd, tty: "", pane: nil, open: [], openFailed: false, screen: nil)

        let onlyRoot = discover(snapshot(homes: homes, processes: [rootOwned]))
        let unseen = try #require(onlyRoot.sessions[.kimiCode]?.first)
        #expect(!unseen.processAlive)
        #expect(unseen.pid == nil)

        let both = discover(snapshot(
            homes: homes, processes: [rootOwned, Rig.record(300, "kimi-code", cwd: "/home/u/proj")]))
        let seen = try #require(both.sessions[.kimiCode]?.first)
        #expect(seen.processAlive)
        #expect(seen.pid == 300)
    }

    /// Two accounts whose names differ only in how an accent is composed
    /// are equal as Strings, and each could then name the other's process
    /// in a session record of its own.
    @Test func aProcessOfALikeNamedUserIsNotThisHomes() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        try writeKimiSession()
        func pid(owner: String, running: String) -> pid_t? {
            let kimi = Rig.record(300, "kimi-code", cwd: "/home/u/proj")
            let process = RemoteProcessRecord(
                pid: kimi.pid, ppid: 1, user: running, comm: kimi.comm, args: kimi.args, cwd: kimi.cwd,
                tty: "pts/1", pane: nil, open: [], openFailed: false, screen: nil)
            return discover(snapshot(homes: [RemoteHome(path: "/home/u", user: owner)], processes: [process]))
                .sessions[.kimiCode]?.first?.pid
        }
        let composed = "ren\u{E9}e", decomposed = "rene\u{301}e"
        #expect(pid(owner: composed, running: composed) == 300)
        #expect(pid(owner: decomposed, running: decomposed) == 300)
        #expect(pid(owner: composed, running: decomposed) == nil)
        #expect(pid(owner: decomposed, running: composed) == nil)
    }

    /// The same for whose processes the helper left out over its budget:
    /// only their own homes keep an old reading for it.
    @Test func aLikeNamedUserOverTheProcessBudgetFreezesOnlyTheirHome() {
        let composed = "ren\u{E9}e", decomposed = "rene\u{301}e"
        let homes = [RemoteHome(path: "/home/a", user: composed), RemoteHome(path: "/home/b", user: decomposed)]
        #expect(discover(snapshot(homes: homes, processes: [], over: [composed])).frozenHomes == ["/home/a"])
        #expect(discover(snapshot(homes: homes, processes: [], over: [decomposed])).frozenHomes == ["/home/b"])
    }

    /// find_01BavP8BeTkYG8rvykxoMueh: a Grok session that died at its
    /// prompt leaves its pid in active_sessions.json. Another agent that
    /// later holds the number, or a newer grok, must not lend the row a pid.
    @Test func aGrokRecordNamingAnotherProcesssPidGivesNoPid() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let id = "3a9b7c1d-2e4f-4a6b-8c0d-1e2f3a4b5c6d"
        let iso = ISO8601DateFormatter().string(from: .now)
        let opened = Date.now.addingTimeInterval(-120)
        try write(
            "{\"info\":{\"id\":\"\(id)\",\"cwd\":\"/home/u/proj\"},\"created_at\":\"\(iso)\",\"updated_at\":\"\(iso)\"}",
            remote: "/home/u/.grok/sessions/%2Fhome%2Fu%2Fproj/\(id)/summary.json")
        try write(
            "[{\"session_id\":\"\(id)\",\"pid\":70,\"opened_at\":\(Int(opened.timeIntervalSince1970))}]",
            remote: "/home/u/.grok/active_sessions.json")
        let homes = [RemoteHome(path: "/home/u", user: "u")]
        func pid(_ comm: String, startedAt: Date) -> pid_t? {
            var record = Rig.record(70, comm, cwd: "/home/u/proj")
            record.startedAt = startedAt.timeIntervalSince1970
            return discover(snapshot(homes: homes, processes: [record])).sessions[.grokBuild]?.first?.pid
        }
        #expect(pid("codex", startedAt: opened.addingTimeInterval(-60)) == nil)
        #expect(pid("claude", startedAt: opened.addingTimeInterval(-60)) == nil)
        #expect(pid("grok", startedAt: opened.addingTimeInterval(60)) == nil)
        #expect(pid("grok", startedAt: opened.addingTimeInterval(-60)) == 70)
    }

    /// A home copied to a second user carries its transcripts, and their
    /// ids, along with it. Each copy is its own session and gets its own row.
    @Test func sameLocalIDInTwoHomesGivesTwoRows() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let shared = UUID()
        let transcript = try fixture("claude-working")
        for home in ["/home/u", "/root"] {
            try write(
                transcript,
                remote: "\(home)/.claude/projects/-home-u-demo/\(shared.uuidString.lowercased()).jsonl")
        }
        let result = discover(snapshot(
            homes: [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/root", user: "root")],
            processes: []))
        let ids = (result.sessions[.claudeCode] ?? []).map(\.id)
        #expect(ids.count == 2)
        #expect(Set(ids) == [
            RemoteIdentity.sessionID(hostID: hostID, home: "/home/u", localID: shared),
            RemoteIdentity.sessionID(hostID: hostID, home: "/root", localID: shared),
        ])
    }

    /// The helper leaves out a user's processes past their share (any
    /// user may name a process after an agent) and names the user. Their
    /// home was not looked at, so its rows keep their last reading rather
    /// than reading as ended, while every other home syncs as usual.
    @Test func aHomeWhoseProcessesWereLeftOutKeepsItsLastReading() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        try writeKimiSession()
        let homes = [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/root", user: "root")]
        let alive = Rig.record(300, "kimi-code", cwd: "/home/u/proj")
        let first = discover(snapshot(homes: homes, processes: [alive]))
        let row = try #require(first.sessions[.kimiCode]?.first)
        #expect(row.processAlive)
        let firstCarried = RemoteDiscovery.carryingFrozenHomes(first, previous: [:])
        #expect(firstCarried.byHome["/home/u"]?[.kimiCode] == [row])
        // Read this pass, from u's home.
        #expect(firstCarried.read[row.id] == "u")

        let cut = discover(snapshot(homes: homes, processes: [], over: ["u"]))
        #expect(cut.frozenHomes == ["/home/u"])
        #expect(cut.sessions[.kimiCode]?.isEmpty != false)
        #expect(cut.unverifiedTools.isEmpty)
        #expect(cut.warnings.contains { $0.contains("/home/u") })
        let carried = RemoteDiscovery.carryingFrozenHomes(cut, previous: firstCarried.byHome)
        #expect(carried.sessions[.kimiCode] == [row])
        #expect(carried.byHome["/home/u"]?[.kimiCode] == [row])
        // Carried is not read: it takes no keys and no reply
        // (find_01VwSKitV3e16TMbqcPnNtMP).
        #expect(carried.read[row.id] == nil)
        // A frozen home is never vouched for keystrokes.
        #expect(cut.vouched.isEmpty)

        // Once listed again, the home is read afresh.
        let back = discover(snapshot(homes: homes, processes: []))
        let fresh = RemoteDiscovery.carryingFrozenHomes(back, previous: carried.byHome)
        #expect(fresh.sessions[.kimiCode]?.first?.processAlive == false)
    }

    /// find_015LjWyuGXrVarejvA6pkmsV: a host decides which homes each
    /// snapshot lists and, through processes_failed, whether every tool is
    /// unverified. The record kept for frozen homes holds only homes the
    /// newest snapshot lists, however many earlier ones named.
    @Test func theKeptRecordHoldsOnlyTheNewestSnapshotsHomes() {
        let row = AgentSession(tool: .codex, projectName: "p", status: .idle, host: "devbox")
        var kept: [String: [AgentTool: [AgentSession]]] = ["/home/old": [.codex: [row]]]
        for round in 0..<5 {
            let homes = (0..<3).map { "/home/r\(round)-\($0)" }
            let result = RemoteDiscovery.Result(
                sessions: [:], warnings: [], processesFailed: true,
                unverifiedTools: Set(AgentTool.allCases), listedHomes: Set(homes))
            kept = RemoteDiscovery.carryingFrozenHomes(result, previous: kept).byHome
            #expect(kept.count <= homes.count)
            #expect(Set(kept.keys).isSubset(of: Set(homes)))
        }
        #expect(kept.isEmpty)

        // A home still listed keeps what it had for a tool the pass could
        // not vouch for, and a home read afresh takes the new reading.
        let fresh = AgentSession(tool: .claudeCode, projectName: "p", status: .idle, host: "devbox")
        let previous: [String: [AgentTool: [AgentSession]]] = [
            "/home/a": [.codex: [row], .claudeCode: []],
            "/home/gone": [.codex: [row]],
        ]
        let result = RemoteDiscovery.Result(
            sessions: [.claudeCode: [fresh]], warnings: [], processesFailed: false,
            unverifiedTools: [.codex],
            byHome: ["/home/a": [.claudeCode: [fresh], .codex: []]], listedHomes: ["/home/a"])
        let carried = RemoteDiscovery.carryingFrozenHomes(result, previous: previous).byHome
        #expect(Array(carried.keys) == ["/home/a"])
        #expect(carried["/home/a"]?[.codex] == [row])
        #expect(carried["/home/a"]?[.claudeCode] == [fresh])
    }

    /// find_01Gz6oyUuJ3p9GwHwEWZRFwC: with nothing read earlier (the
    /// monitor restarted), a home or tool that was not looked at has no
    /// last reading to keep. Its rows are then the ones already showing,
    /// left alone rather than synced away; a reading, once there is one,
    /// takes over.
    @Test func aFrozenHomeWithNoReadingLeavesExistingRowsAlone() {
        let fresh = AgentSession(
            tool: .claudeCode, projectName: "v", status: .idle, host: "devbox", remoteHome: "/home/v")
        let showing = AgentSession(
            tool: .claudeCode, projectName: "u", status: .idle, host: "devbox", remoteHome: "/home/u")
        let codex = AgentSession(
            tool: .codex, projectName: "u", status: .idle, host: "devbox", remoteHome: "/home/u")
        // v's home was read and no longer has this one: it goes, whatever
        // u's home is doing (find_01X2C8mr95LaCLC6ZJrr1Qvu).
        let ended = AgentSession(
            tool: .claudeCode, projectName: "v", status: .idle, host: "devbox", remoteHome: "/home/v")
        // A row that says no home cannot be shown to be u's.
        let unattributed = AgentSession(tool: .claudeCode, projectName: "?", status: .idle, host: "devbox")
        let homes: Set<String> = ["/home/u", "/home/v"]
        let frozen = RemoteDiscovery.Result(
            sessions: [.claudeCode: [fresh]], warnings: [], processesFailed: false,
            unverifiedTools: [], byHome: ["/home/v": [.claudeCode: [fresh]]],
            frozenHomes: ["/home/u"], listedHomes: homes)
        let first = RemoteDiscovery.carryingFrozenHomes(
            frozen, previous: [:], existing: [fresh, showing, codex, ended, unattributed])
        #expect(Set((first.sessions[.claudeCode] ?? []).map(\.id)) == [fresh.id, showing.id])
        #expect(first.sessions[.codex]?.map(\.id) == [codex.id])
        // What is left alone is not a reading of the home.
        #expect(first.byHome["/home/u"] == nil)

        // With a reading, the reading is what the home keeps.
        let read = RemoteDiscovery.carryingFrozenHomes(
            frozen, previous: ["/home/u": [.claudeCode: [], .codex: []]], existing: [fresh, showing, codex])
        #expect(read.sessions[.claudeCode]?.map(\.id) == [fresh.id])
        #expect(read.sessions[.codex]?.isEmpty != false)

        // A tool frozen in one home leaves only that tool's rows alone.
        let codexOnly = RemoteDiscovery.Result(
            sessions: [.claudeCode: [fresh]], warnings: [], processesFailed: false,
            unverifiedTools: [], byHome: ["/home/u": [.claudeCode: []], "/home/v": [.claudeCode: [fresh]]],
            frozenTools: ["/home/u": [.codex]], listedHomes: homes)
        let tool = RemoteDiscovery.carryingFrozenHomes(
            codexOnly, previous: [:], existing: [fresh, showing, codex])
        #expect(tool.sessions[.claudeCode]?.map(\.id) == [fresh.id])
        #expect(tool.sessions[.codex]?.map(\.id) == [codex.id])
    }

    /// find_01X2C8mr95LaCLC6ZJrr1Qvu: one home stays frozen with no
    /// earlier reading while another, read every pass, presents fresh
    /// session ids each time. The read home's ended rows must leave the
    /// store on the pass that no longer finds them, so the host's row
    /// count does not grow however many passes the freeze lasts, and what
    /// the frozen home keeps stays within one pass's cap.
    @MainActor
    @Test func aFrozenHomeWithNoReadingKeepsOnlyItsOwnRowsAcrossPasses() {
        let store = SessionStore(defaults: TestPreferences())
        let homes: Set<String> = ["/home/u", "/home/v"]
        // Rows of u's home already on screen, more than one pass may
        // contribute, so the cap shows.
        let limit = RemoteDiscovery.maxSessionsPerToolAndHome
        let mine = (0..<(limit + 3)).map { index in
            AgentSession(
                id: StableID.uuid(for: "u\(index)"), tool: .claudeCode, projectName: "u", status: .idle,
                lastActivityAt: Date.now.addingTimeInterval(TimeInterval(-index)),
                host: "devbox", remoteHome: "/home/u", remoteOwner: "u")
        }
        store.sync(tool: .claudeCode, host: "devbox", sessions: mine)
        var lastByHome: [String: [AgentTool: [AgentSession]]] = [:]
        var previousPass: Set<UUID> = []
        for pass in 0..<6 {
            let theirs = (0..<4).map { index in
                AgentSession(
                    id: StableID.uuid(for: "v\(pass)-\(index)"), tool: .claudeCode, projectName: "v",
                    status: .idle, host: "devbox", remoteHome: "/home/v", remoteOwner: "v")
            }
            let result = RemoteDiscovery.Result(
                sessions: [.claudeCode: theirs], warnings: [], processesFailed: false,
                unverifiedTools: [], byHome: ["/home/v": [.claudeCode: theirs]],
                frozenHomes: ["/home/u"], listedHomes: homes)
            let carried = RemoteDiscovery.carryingFrozenHomes(
                result, previous: lastByHome, existing: store.sessions.filter { $0.host == "devbox" })
            lastByHome = carried.byHome
            for tool in AgentTool.allCases {
                store.sync(tool: tool, host: "devbox", sessions: carried.sessions[tool] ?? [])
            }
            let ids = Set(store.sessions.map(\.id))
            #expect(ids.isDisjoint(with: previousPass), "pass \(pass) kept v's ended rows")
            #expect(Set(theirs.map(\.id)).isSubset(of: ids))
            #expect(store.sessions.filter { $0.remoteHome == "/home/u" }.count <= limit)
            #expect(store.sessions.count <= limit + theirs.count)
            previousPass = Set(theirs.map(\.id))
        }
    }

    /// An unreadable codex process of a home's user leaves that home's
    /// Codex rows as they were, and nothing else: not the host's other
    /// tools, and not other users' homes (find_01SNMDbq4meASJGFnBcyLh1a).
    @Test func unreadableCodexFreezesOnlyItsOwnHomesCodex() {
        let result = discover(snapshot(
            homes: [RemoteHome(path: "/home/u", user: "u")],
            processes: [Rig.record(10, "codex", cwd: "/home/u/a", openFailed: true)]))
        #expect(result.unverifiedTools.isEmpty)
        #expect(result.frozenTools == ["/home/u": [.codex]])
        #expect(result.warnings.contains { $0.contains("pid 10") })
    }

    @Test func unreadableAgyFreezesOnlyItsOwnHomesAntigravity() {
        let result = discover(snapshot(
            homes: [RemoteHome(path: "/home/u", user: "u")],
            processes: [Rig.record(11, "agy", cwd: "/home/u/a", openFailed: true)]))
        #expect(result.unverifiedTools.isEmpty)
        #expect(result.frozenTools == ["/home/u": [.antigravity]])
    }

    /// find_01SNMDbq4meASJGFnBcyLh1a: one account keeps a codex process
    /// whose open files cannot be listed. Another account's Codex row on
    /// the same host still syncs and is vouched for keystrokes, while the
    /// first account's home keeps its last Codex reading.
    @Test func oneUsersUnreadableCodexLeavesOtherUsersCodexSynced() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let rollout = try fixture("codex-running")
        let name = "rollout-2026-08-01T10-00-00-0198a6b9-1111-7abc-9def-0123456789ab.jsonl"
        let path = "/home/v/.codex/sessions/2026/08/01/\(name)"
        try write(rollout, remote: path)
        let homes = [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/home/v", user: "v")]
        let stuck = Rig.record(10, "codex", cwd: "/home/u/a", openFailed: true)
        let listed = snapshot(homes: homes, processes: [stuck], files: [RemoteFileRecord(
            path: path, size: rollout.utf8.count, mtime: 0, created: nil, reset: false, chunks: [])])

        let result = discover(listed)
        #expect(result.unverifiedTools.isEmpty)
        #expect(result.frozenTools == ["/home/u": [.codex]])
        let row = try #require(result.sessions[.codex]?.first)
        #expect(result.sessions[.codex]?.count == 1)
        #expect(result.vouched.contains(row.id))

        // u's home keeps the Codex rows it last read; v's is read afresh.
        let earlier = AgentSession(tool: .codex, projectName: "a", status: .idle, host: "devbox")
        let carried = RemoteDiscovery.carryingFrozenHomes(
            result, previous: ["/home/u": [.codex: [earlier], .claudeCode: []]])
        #expect(Set((carried.sessions[.codex] ?? []).map(\.id)) == [row.id, earlier.id])
        #expect(carried.byHome["/home/u"]?[.codex] == [earlier])
        #expect(carried.byHome["/home/v"]?[.codex]?.map(\.id) == [row.id])
    }

    /// Only Codex and Antigravity read liveness from held files, so no
    /// other tool is put in doubt by an unreadable process.
    @Test func unreadableProcessOfAnotherToolVerifiesEverything() {
        let result = discover(snapshot(
            homes: [RemoteHome(path: "/home/u", user: "u")],
            processes: [Rig.record(12, "claude", cwd: "/home/u/a", openFailed: true)]))
        #expect(result.unverifiedTools.isEmpty)
    }

    /// A user with no scanned home has no sessions to doubt, and its
    /// processes are not worth a warning.
    @Test func unreadableProcessOfAnUnscannedUserIsIgnored() {
        let foreign = RemoteProcessRecord(
            pid: 13, ppid: 1, user: "root", comm: "codex", args: "codex", cwd: "/root",
            tty: "", pane: nil, open: [], openFailed: true, screen: nil)
        let result = discover(snapshot(homes: [RemoteHome(path: "/home/u", user: "u")], processes: [foreign]))
        #expect(result.unverifiedTools.isEmpty)
        #expect(result.warnings.isEmpty)
    }

    @Test func refusedKimiSessionDirIsReported() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        try writeKimiSession(sessionDir: "/home/u/../../etc/session_a")
        let result = discover(snapshot(homes: [RemoteHome(path: "/home/u", user: "u")], processes: []))
        #expect(result.sessions[.kimiCode]?.isEmpty == true)
        #expect(result.warnings.contains { $0.contains("/home/u/../../etc/session_a") })
    }

    private func file(_ path: String, _ text: String, reset: Bool = true) -> RemoteFileRecord {
        RemoteFileRecord(
            path: path, size: text.utf8.count, mtime: Date.now.timeIntervalSince1970, created: nil, reset: reset,
            chunks: reset ? [RemoteChunk(offset: 0, data: Data(text.utf8))] : [])
    }

    /// Two accounts' homes that this Mac holds as one directory. The second
    /// plants a transcript, and a session record naming the first one's
    /// Claude process, which read from the shared directory would be a row
    /// of the first account's that a reply reaches its real session
    /// through. Neither home is read: the rows from before keep their last
    /// reading and take no keys or reply, one warning names both, and the
    /// third home syncs as ever.
    @MainActor
    @Test(arguments: [("/home/ann", "/home/Ann"), ("/home/caf\u{E9}", "/home/cafe\u{301}"),
                      ("/home/ann", "/home/Ann/b")])
    func homesSharingADirectoryAreNotRead(victim: String, planter: String) throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let mine = UUID(), planted = UUID(), other = UUID(), ended = UUID()
        let text = try fixture("claude-working")
        func transcript(_ home: String, _ id: UUID) -> String {
            home + "/.claude/projects/-home-demo/\(id.uuidString.lowercased()).jsonl"
        }
        func session(_ home: String, _ id: UUID) -> RemoteFileRecord {
            file(home + "/.claude/sessions/\(id.uuidString.lowercased()).json",
                 "{\"sessionId\":\"\(id.uuidString.lowercased())\",\"pid\":4101,\"startedAt\":\(Int(Date.now.timeIntervalSince1970 * 1000))}")
        }
        var claude = RemoteProcessRecord(
            pid: 4101, ppid: 1, user: "ann", comm: "claude", args: "claude", cwd: "/home/ann/demo",
            tty: "pts/1", pane: nil, open: [], openFailed: false, screen: nil)
        claude.startedAt = Date.now.timeIntervalSince1970 - 600
        let v = RemoteHome(path: "/home/v", user: "v")
        let store = SessionStore(defaults: TestPreferences())
        func poll(_ homes: [RemoteHome], _ files: [RemoteFileRecord], previous: [String: [AgentTool: [AgentSession]]])
            throws -> (result: RemoteDiscovery.Result, carried: [String: [AgentTool: [AgentSession]]], read: [UUID: String]) {
            let next = snapshot(homes: homes, processes: [claude], files: files)
            try mirror.apply(next)
            let result = discover(next)
            let carried = RemoteDiscovery.carryingFrozenHomes(
                result, previous: previous, existing: store.discoveredRows(host: "devbox"))
            store.sync(tool: .claudeCode, host: "devbox", sessions: carried.sessions[.claudeCode] ?? [])
            return (result, carried.byHome, carried.read)
        }
        func row(_ home: String, _ id: UUID) -> UUID {
            RemoteIdentity.sessionID(hostID: hostID, home: home, localID: id)
        }

        let ann = RemoteHome(path: victim, user: "ann"), mallory = RemoteHome(path: planter, user: "mallory")
        let before = try poll([ann, v], [
            file(transcript(victim, mine), text), session(victim, mine),
            file(transcript("/home/v", other), text), file(transcript("/home/v", ended), text),
        ], previous: [:])
        #expect(before.read == [row(victim, mine): "ann", row("/home/v", other): "v", row("/home/v", ended): "v"])
        let shown = try #require(store.sessions.first { $0.id == row(victim, mine) })
        #expect(shown.pid == 4101)

        let clash = try poll([ann, mallory, v], [
            file(transcript(victim, mine), text, reset: false), session(victim, mine),
            file(transcript(planter, planted), text), session(planter, planted),
            file(transcript("/home/v", other), text, reset: false),
        ], previous: before.carried)
        #expect(clash.result.sessions[.claudeCode]?.map(\.id) == [row("/home/v", other)])
        #expect(clash.result.frozenHomes == [victim, planter])
        #expect(clash.result.unverifiedTools.isEmpty)
        #expect(clash.result.owners == [row("/home/v", other): "v"])
        #expect(clash.read == [row("/home/v", other): "v"])
        #expect(clash.result.warnings.count == 1)
        for home in [victim, planter] { #expect(clash.result.warnings[0].contains(home)) }
        // What was read before is still showing, as it was. v's session that
        // is gone has gone, and nothing planted ever appears.
        #expect(store.sessions.first { $0.id == shown.id } == shown)
        #expect(Set(store.sessions.map(\.id)) == [shown.id, row("/home/v", other)])
        #expect(!store.sessions.contains { [row(victim, planted), row(planter, planted)].contains($0.id) })
    }

    /// Nothing is written for a home this Mac cannot hold, so it shares no
    /// directory with any other. Its name can find another's all the same:
    /// a disk that takes no notice of a U+FEFF, as HFS+ does not, opens the
    /// home called the same without it, whose sessions would show as this
    /// one's. A copy of that home stands in for such a disk.
    @MainActor
    @Test(arguments: ["/home/\u{FEFF}ann", "/home/\u{FEFF}"])
    func aHomeThatIsNotHeldIsNotRead(home: String) throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let session = UUID()
        let next = snapshot(
            homes: [RemoteHome(path: home, user: "mallory"), RemoteHome(path: "/home/ann", user: "ann")], processes: [],
            files: [file("/home/ann/.claude/projects/-home-demo/\(session.uuidString.lowercased()).jsonl",
                         try fixture("claude-working"))])
        let warnings = try mirror.apply(next)
        #expect(warnings.count == 1 && warnings[0].contains(RemoteMirror.unheldReason))
        try FileManager.default.copyItem(atPath: mirror.root.path + "/home/ann", toPath: mirror.root.path + home)

        let result = discover(next), row = RemoteIdentity.sessionID(hostID: hostID, home: "/home/ann", localID: session)
        #expect(result.sessions[.claudeCode]?.map(\.id) == [row])
        #expect(result.owners == [row: "ann"])
        #expect(result.frozenHomes == [home] && result.unverifiedTools.isEmpty)
        #expect(mirror.home(home) == nil && mirror.home("/home/ann") != nil)
    }

    /// A Kimi index names its session directories by path, and the path is
    /// the account's to write. One naming another home's session would show
    /// that home's state as this one's, whether the other home stands beside
    /// this one or inside it.
    @Test(arguments: ["/home/v", "/home"])
    func aKimiIndexNamingAnotherHomesSessionReadsNothing(home: String) throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        try writeKimiSession()
        try write(
            "{\"sessionId\":\"session_b\",\"sessionDir\":\"/home/u/.kimi-code/sessions/wd_proj_ab12/session_a\",\"workDir\":\"/home/v/proj\"}\n",
            remote: home + "/.kimi-code/session_index.jsonl")
        let result = discover(snapshot(
            homes: [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: home, user: "v")], processes: []))
        #expect(result.frozenHomes.isEmpty)
        #expect(result.sessions[.kimiCode]?.map(\.remoteOwner) == ["u"])
        #expect(result.warnings.contains { $0.contains("/home/u/.kimi-code/sessions/wd_proj_ab12/session_a") })
    }

    /// A compromised helper names a home's owner with megabytes of text, or
    /// with line breaks and bidi marks. The home is read, its processes
    /// matched by the helper's exact spelling, but no row or warning
    /// carries the name, and its rows, whose owner cannot be told, are not
    /// read as anybody's to answer. Every other home is as it was.
    @Test(arguments: [false, true])
    func anImplausibleOwnerIsNeverShownAndTakesNoKeys(huge: Bool) throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let user = huge ? String(repeating: "x", count: 1 << 20) : "root\n\u{202E}root"
        try writeKimiSession()
        let other = UUID()
        try write(
            try fixture("claude-working"),
            remote: "/home/v/.claude/projects/-home-v-demo/\(other.uuidString.lowercased()).jsonl")
        let homes = [RemoteHome(path: "/home/u", user: user), RemoteHome(path: "/home/v", user: "v")]
        let kimi = Rig.record(300, "kimi-code", cwd: "/home/u/proj")
        let process = RemoteProcessRecord(
            pid: kimi.pid, ppid: 1, user: user, comm: kimi.comm, args: kimi.args, cwd: kimi.cwd,
            tty: "pts/1", pane: nil, open: [], openFailed: false, screen: nil)

        let result = discover(snapshot(homes: homes, processes: [process]))
        let row = try #require(result.sessions[.kimiCode]?.first)
        #expect(row.processAlive)
        #expect(row.pid == 300)
        #expect(row.remoteOwner == RemoteHome.unnamedOwner)
        #expect(RemoteRowLabel.badge(for: row) == "unknown user@devbox")
        let theirs = try #require(result.sessions[.claudeCode]?.first)
        #expect(theirs.remoteOwner == "v")
        // Only a row whose owner is known may take keys or a reply.
        #expect(RemoteDiscovery.carryingFrozenHomes(result, previous: [:]).read == [theirs.id: "v"])

        // Left out over the helper's process budget, it is still matched by
        // its exact name, and still never quoted.
        let cut = discover(snapshot(homes: homes, processes: [], over: [user]))
        #expect(cut.frozenHomes == ["/home/u"])
        #expect(cut.warnings.count == 1)
        for warning in cut.warnings + result.warnings {
            #expect(!warning.contains(user))
            #expect(DisplayText.line(warning) == warning)
        }
    }

    /// A path in a warning is the host's to choose too, and one no mirror
    /// could hold can be any length.
    @Test func aWarningQuotesAPathAsOneBoundedLine() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let long = "/home/u/" + String(repeating: "d\n", count: 1 << 19)
        let index = (0..<200).map {
            "{\"sessionId\":\"session_\($0)\",\"sessionDir\":\"/home/u/../../etc/\($0)\",\"workDir\":\"/home/u/p\"}\n"
        }
        try write(index.joined(), remote: "/home/v/.kimi-code/session_index.jsonl")
        let result = discover(snapshot(
            homes: [RemoteHome(path: long, user: "u"), RemoteHome(path: "/home/v", user: "v")], processes: []))
        #expect(result.warnings.contains { $0.hasPrefix("skipped home /home/u/d d d") })
        // Every refused directory is counted, and only the first few named.
        let named = result.warnings.filter { $0.hasPrefix("skipped session directory /home/u/../../etc/") }
        #expect(Set(named).count == RemoteDiscovery.maxNamedDirectories)
        #expect(result.warnings.contains { $0.contains("184 more session directories") })
        #expect(result.warnings.count == 1 + RemoteDiscovery.maxNamedDirectories + 1)
        for warning in result.warnings {
            #expect(warning.unicodeScalars.count <= DisplayText.maxScalars + 100)
            #expect(!warning.unicodeScalars.contains("\n"))
        }
    }

    /// The Codex enumerator returns real paths, so the mirror root under
    /// /var/folders comes back as /private/var/folders. Eviction has to
    /// reach entries spelled that way, or a rollout that left the window
    /// would stay cached for good.
    @Test func codexEvictsStaleEntriesUnderTheRealRoot() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        try write(
            try fixture("codex-running"),
            remote: "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-0198a6b9-1111-7abc-9def-0123456789ab.jsonl")
        let root = try #require(mirror.local("/home/u/.codex/sessions"))
        let real = try #require(CodexMonitor.realPath(root.path))
        let stale = URL(fileURLWithPath: real + "/2026/07/01/rollout-gone-\(UUID().uuidString.lowercased()).jsonl")
        let modified = Date()
        _ = CodexMonitor.tailCache.value(for: stale, size: 1, modified: modified) { "stale" }

        let result = discover(snapshot(homes: [RemoteHome(path: "/home/u", user: "u")], processes: []))
        #expect(result.sessions[.codex]?.count == 1)

        var recomputed = false
        _ = CodexMonitor.tailCache.value(for: stale, size: 1, modified: modified) {
            recomputed = true; return "again"
        }
        #expect(recomputed)
    }

    /// One shared tail cache serves this Mac and every remote home. A
    /// remote pass must evict only beneath the roots it scanned, or it
    /// would throw away the local monitor's tails on every poll.
    @Test func remoteDiscoveryLeavesOtherRootsCached() throws {
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-elsewhere-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: mirror.root)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        let cached = elsewhere.appendingPathComponent(".claude/projects/-home-x/\(UUID().uuidString).jsonl")
        let modified = Date()
        _ = ClaudeCodeMonitor.tailCache.value(for: cached, size: 1, modified: modified) { "seeded" }

        try write(
            try fixture("claude-working"),
            remote: "/home/u/.claude/projects/-home-u-demo/\(UUID().uuidString.lowercased()).jsonl")
        let result = discover(snapshot(homes: [RemoteHome(path: "/home/u", user: "u")], processes: []))
        #expect(result.sessions[.claudeCode]?.count == 1)

        var recomputed = false
        let value = ClaudeCodeMonitor.tailCache.value(for: cached, size: 1, modified: modified) {
            recomputed = true; return "again"
        }
        #expect(!recomputed)
        #expect(value == "seeded")
    }
}

@Suite("Remote process facts")
struct RemoteProcessFactsTests {
    private let mirror = RemoteMirror(root: URL(fileURLWithPath: "/tmp/remote-facts-mirror"))

    private func facts(_ records: [RemoteProcessRecord], failed: Bool = false) -> RemoteProcessFacts {
        RemoteProcessFacts(processes: records, failed: failed, mirror: mirror)
    }

    private func local(_ remote: String) -> String {
        mirror.local(remote)!.path
    }

    /// find_01BavP8BeTkYG8rvykxoMueh: a pid read from a Grok or Claude
    /// record is that tool's process only when the table names it after the
    /// tool and, where the helper ships a start time, it started no later
    /// than the record that names it. The table is already the home
    /// owner's alone (RemoteDiscovery), so that is name, owner and start.
    @Test func aRecordedPidIsTheToolsOnlyByNameAndStart() {
        let recorded = Date(timeIntervalSince1970: 1_800_000_000)
        var own = Rig.record(60, "grok", cwd: "/home/u/a")
        own.startedAt = recorded.timeIntervalSince1970 - 100
        var newer = Rig.record(61, "grok", cwd: "/home/u/a")
        newer.startedAt = recorded.timeIntervalSince1970 + 600
        var codex = Rig.record(62, "codex", cwd: "/home/u/a")
        codex.startedAt = recorded.timeIntervalSince1970 - 100
        let unstarted = Rig.record(63, "grok", cwd: "/home/u/a")
        let table = facts([own, newer, codex, unstarted])
        let names = ProcessIdentity.grokNames
        #expect(table.isAgent(60, names: names, recordedAt: recorded))
        // Started after the record: a later process handed the number.
        #expect(!table.isAgent(61, names: names, recordedAt: recorded))
        // Another agent at that number, however early it started.
        #expect(!table.isAgent(62, names: names, recordedAt: recorded))
        #expect(!table.isAgent(62, names: names, recordedAt: nil))
        #expect(!table.isAgent(99, names: names, recordedAt: recorded))
        // A start time with no record time to hold it to proves nothing.
        #expect(!table.isAgent(60, names: names, recordedAt: nil))
        // An older helper ships no start time, so the name is all there is
        // to check. Such a row keeps its pid, but takes no keys or reply
        // (RemoteMonitorSupervisor.paneTarget).
        #expect(table.isAgent(63, names: names, recordedAt: recorded))
        #expect(table.isNamedAgent(60, names: names))
        #expect(!table.isNamedAgent(62, names: names))
    }

    @Test func livenessIsMembershipInTheTable() {
        let table = facts([Rig.record(10, "claude", cwd: "/home/u/a")])
        #expect(table.isAlive(10))
        #expect(!table.isAlive(11))
    }

    @Test func countsByCwdAmongNamedProcesses() {
        let table = facts([
            Rig.record(10, "kimi", cwd: "/home/u/a"),
            Rig.record(11, "kimi-code", cwd: "/home/u/a"),
            Rig.record(12, "claude", cwd: "/home/u/a"),
            Rig.record(13, "kimi-code", cwd: "/home/u/b"),
        ])
        #expect(table.directoryCounts(processNames: ["kimi", "kimi-code"]) == ["/home/u/a": 2, "/home/u/b": 1])
        #expect(table.directoryCounts(processNames: ["opencode"]).isEmpty)
    }

    @Test func nameOrCommandPatternMatches() {
        let node = RemoteProcessRecord(
            pid: 20, ppid: 1, user: "u", comm: "node",
            args: "node /opt/bearcode-cli/apps/kimi-code/dist/main.mjs", cwd: "/home/u/c",
            tty: "", pane: nil, open: [], openFailed: false, screen: nil)
        let table = facts([Rig.record(21, "bearcode", cwd: "/home/u/d"), node])
        #expect(table.directoryCounts(
            processName: "bearcode", orCommandPattern: "bearcode-cli/apps/kimi-code/dist/main.mjs")
            == ["/home/u/c": 1, "/home/u/d": 1])
    }

    @Test func codexRolloutsKeyByTheLocalSuffix() {
        let uuid = "0198a6b9-1111-7abc-9def-0123456789ab"
        let root = "/home/u/.codex/sessions"
        let table = facts([
            Rig.record(30, "codex", cwd: "/home/u/a", open: [
                "\(root)/2026/08/01/rollout-2026-08-01T10-00-00-\(uuid.uppercased()).jsonl",
                "/home/u/elsewhere/rollout-x.jsonl",
            ]),
        ])
        #expect(table.codexPidsBySessionSuffix(sessionsRoot: local(root)) == ["\(uuid).jsonl": 30])
    }

    @Test func heldFilesAreRemotePathsUnderTheDirectory() {
        let presence = "/home/u/.gemini/antigravity-cli/presence"
        let table = facts([
            Rig.record(40, "agy", cwd: "/home/u/a", open: ["\(presence)/conv-1.lock", "/home/u/other.lock"]),
            Rig.record(41, "claude", cwd: "/home/u/a", open: ["\(presence)/conv-2.lock"]),
        ])
        #expect(table.heldFiles(processName: "agy", inDirectory: local(presence))
            == ["\(presence)/conv-1.lock": 40])
    }

    @Test func unknownOpenFilesContributeNothingAndAreReported() {
        let presence = "/home/u/.gemini/antigravity-cli/presence"
        let table = facts([
            Rig.record(50, "agy", cwd: "/home/u/a", openFailed: true),
            Rig.record(51, "agy", cwd: "/home/u/b", open: ["\(presence)/conv-9.lock"]),
        ])
        #expect(table.heldFiles(processName: "agy", inDirectory: local(presence))
            == ["\(presence)/conv-9.lock": 51])
        #expect(table.unreadablePids == [50])
        // Liveness by working directory does not need open files.
        #expect(table.directoryCounts(processNames: ["agy"]) == ["/home/u/a": 1, "/home/u/b": 1])
        #expect(table.isAlive(50))
    }

    @Test func pidByCwdIsTheNewestMatch() {
        let table = facts([
            Rig.record(60, "opencode", cwd: "/home/u/a"),
            Rig.record(75, "opencode", cwd: "/home/u/a"),
            Rig.record(90, "opencode", cwd: "/home/u/b"),
            Rig.record(99, "claude", cwd: "/home/u/a"),
        ])
        #expect(table.pid(processNames: ["opencode"], cwd: "/home/u/a") == 75)
        #expect(table.pid(processNames: ["opencode"], cwd: "/home/u/z") == nil)
        #expect(table.cwd(pid: 90) == "/home/u/b")
        #expect(table.cwd(pid: 1) == nil)
    }

    @Test func aFailedTableAnswersNothing() {
        let table = facts([Rig.record(70, "claude", cwd: "/home/u/a")], failed: true)
        #expect(!table.isAlive(70))
        #expect(table.directoryCounts(processNames: ["claude"]).isEmpty)
        #expect(table.cwd(pid: 70) == nil)
        #expect(table.pid(processNames: ["claude"], cwd: "/home/u/a") == nil)
    }
}
