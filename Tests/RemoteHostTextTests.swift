import Foundation
import Testing
@testable import SwarmBar

/// Swift compares and hashes a String in its normal form, and puts a run of
/// combining marks in that form at a cost that grows with the square of its
/// length. An account name of half a megabyte of them took the main actor
/// five seconds each time a host's row in Settings was drawn. So whatever a
/// host sends that the main actor looks up or compares is short by then, or
/// is told by its bytes.
@MainActor
@Suite("A host's text on the main actor")
struct RemoteHostTextTests {
    /// 128 KB of one letter and its marks, which costs a third of a second
    /// to compare with anything.
    private static let marks: String = {
        var text = String.UnicodeScalarView(["c"])
        for place in 0..<(64 << 10) { text.append(place.isMultiple(of: 2) ? "\u{301}" : "\u{323}") }
        return String(text)
    }()

    private func snapshot(
        homes: [[String: Any]] = [["path": "/home/a", "user": "a"]], processes: [[String: Any]] = [],
        stream: String = "s"
    ) throws -> RemoteSnapshot {
        try RemoteSnapshot.decode(JSONSerialization.data(withJSONObject: [
            "ok": true, "protocol": 3, "stream": stream, "hostname": "h", "system": "Linux", "now": 0, "homes": homes,
            "files": [Any](), "dirs": [Any](), "omitted": [Any](), "warnings": [Any](), "processes": processes,
            "processes_failed": false,
        ]))
    }

    private func process(
        _ pid: Int, _ comm: String, user: String = "a", pane: (socket: String, id: String)? = nil, started: String? = nil
    ) -> [String: Any] {
        var record: [String: Any] = [
            "pid": pid, "ppid": 1, "user": user, "comm": comm, "args": comm, "cwd": "/w", "tty": "pts/1", "open": [String](),
        ]
        if let pane { record["pane"] = ["socket": pane.socket, "id": pane.id] }
        if let started { record["started"] = started }
        return record
    }

    /// Settings shows a switch for each tool that runs in a home it watches.
    @Test("the agents of a home's owner are told by the name's bytes, whatever another home's owner is called")
    func agentsOfHomeOwners() throws {
        let composed = "ren\u{E9}e", decomposed = "rene\u{301}e"
        let next = try snapshot(
            homes: [["path": "/home/a", "user": "a"], ["path": "/home/b", "user": Self.marks], ["path": "/home/c", "user": composed]],
            processes: [
                process(1, "claude"), process(2, "codex", user: Self.marks), process(3, "grok", user: decomposed),
                process(4, "opencode", user: composed), process(5, "agy", user: "root"),
            ])
        var agents: [RemoteProcessRecord] = []
        let took = processorSeconds { for _ in 0..<20 { agents = next.agentsOfHomeOwners } }
        #expect(agents.map(\.pid) == [1, 4])
        #expect(took < 0.1, "\(took) s for twenty")
    }

    /// Rows and their buttons are drawn from these again and again, and each
    /// poll compares them with the last one's.
    @Test("what a process is, where it sits and when it started are words short enough to compare")
    func processRecordsAreShort() throws {
        let honest = try snapshot(processes: [
            process(1, "kimi-code", pane: ("/tmp/tmux-1000/default", "%12"), started: "Thu Dec 24 04:52:13 2026"),
            process(2, "claude"),
        ]).processes
        #expect(honest[0].comm == "kimi-code" && honest[0].pane == RemotePane(socket: "/tmp/tmux-1000/default", id: "%12"))
        #expect(honest[0].started == "Thu Dec 24 04:52:13 2026")
        #expect(honest[1].pane == nil && honest[1].started == nil)

        // No agent's name, no pane and no start time, and the rest as it was.
        let marks = Self.marks
        let hostile = try ["\u{300}", "\u{302}"].map { end in
            try snapshot(processes: [
                process(1, marks, pane: (marks + end, "%1"), started: marks),
                process(2, "claude", pane: ("/tmp/tmux-1000/default", marks + end)),
            ])
        }
        for record in hostile[0].processes {
            #expect(record.pane == nil && record.started == nil && record.user == "a")
        }
        #expect(hostile[0].processes.map(\.comm) == ["", "claude"])
        let connection = RemoteHostConnection(
            host: RemoteHost(alias: "devbox"), channel: SSHChannel(launch: .local(python: "/usr/bin/false", script: "", homes: [])),
            mirror: RemoteMirror(root: URL(fileURLWithPath: "/nowhere")))
        let took = processorSeconds {
            for next in hostile + hostile { connection.noteApplied(next) }
            RemoteProcessBinding.noteProcesses(hostID: UUID(), hostile[0].processes)
        }
        #expect(took < 0.1, "\(took) s")
    }

    /// A helper names its stream in sixteen characters, and each poll
    /// compares it with the last one's.
    @Test("a stream whose name is no helper's is refused")
    func streamNameIsShort() throws {
        #expect(try snapshot(stream: "0123456789abcdef").stream == "0123456789abcdef")
        do {
            _ = try snapshot(stream: Self.marks)
            Issue.record("it was taken")
        } catch RemoteSnapshotError.tooLarge(let detail) {
            #expect(!detail.contains(Self.marks))
        }
    }

    /// Compared with the last poll's, and logged when they differ.
    @Test("a host's warnings are short lines, and neither they nor those about it are more than a helper sends")
    func warningsAreShortLines() {
        let said = ["skipped backup-looking root: /home/a/.claude.bak", "one\nline \u{202E}each"]
        #expect(RemoteHostMonitor.warnings(from: said, about: ["mine"]) == [said[0], DisplayText.line(said[1]), "mine"])
        let flood = Array(repeating: Self.marks, count: 3) + (0..<3_000).map { "warning \($0)" }
        let lines = RemoteHostMonitor.warnings(from: flood, about: [])
        #expect(lines.count == RemoteHostMonitor.maxWarnings + 1)
        #expect(lines.last == "\(3_003 - RemoteHostMonitor.maxWarnings) more warnings, not logged")
        #expect(lines.allSatisfy { $0.unicodeScalars.count <= DisplayText.maxScalars })
        #expect(RemoteHostMonitor.warnings(from: [], about: Array(flood.dropFirst(3)))
            == (0..<RemoteHostMonitor.maxWarnings).map { "warning \($0)" } + ["\(3_000 - RemoteHostMonitor.maxWarnings) more warnings, not logged"])
        let other = RemoteHostMonitor.warnings(
            from: Array(repeating: Self.marks + "x", count: 3) + flood.dropFirst(3), about: [])
        let took = processorSeconds { for _ in 0..<20 { _ = lines == other } }
        #expect(took < 0.1, "\(took) s for twenty")
    }

    /// Both are written in the session's own files, by whichever account has
    /// it, and the store goes by them at every poll: whether a question has
    /// been announced by its id, and which finished session is the newest of
    /// its folder by the folder.
    @Test("a session's folder and the id of its question are short, or stand for what was too long")
    func rowsAreShort() throws {
        let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-text-\(UUID().uuidString)"))
        defer { try? mirror.reset() }
        let store = SessionStore(defaults: TestPreferences())
        var alerts = 0
        store.attentionAlertHandler = { _ in alerts += 1 }
        let id = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        let stamp = ISO8601DateFormatter().string(from: .now)
        func poll(folder: String, question: String) throws -> TimeInterval {
            let files = [
                ("/home/a/.claude/projects/p/\(id).jsonl", [
                    "type": "assistant", "uuid": question, "cwd": "/w/demo",
                    "message": ["content": [["type": "text", "text": "Shall I?"]]],
                ]),
                ("/home/a/.grok/sessions/p/\(other)/summary.json", [
                    "info": ["id": other, "cwd": folder], "created_at": stamp, "updated_at": stamp,
                ]),
            ] as [(String, [String: Any])]
            let records = try files.map { path, object in
                let data = try JSONSerialization.data(withJSONObject: object) + Data("\n".utf8)
                return RemoteFileRecord(
                    path: path, size: data.count, mtime: Date.now.timeIntervalSince1970, created: nil, reset: true,
                    chunks: [RemoteChunk(offset: 0, data: data)])
            }
            let next = RemoteSnapshot(
                ok: true, protocolVersion: 3, stream: "s", hostname: "h", system: "Linux", now: 0,
                homes: [RemoteHome(path: "/home/a", user: "a")], files: records, dirs: [], omitted: [], warnings: [],
                processes: [], processesFailed: false)
            try mirror.apply(next)
            let found = RemoteDiscovery.discover(
                snapshot: next, mirror: mirror, hostID: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!,
                hostName: "devbox", now: .now).sessions
            return processorSeconds {
                for tool in [AgentTool.claudeCode, .grokBuild] {
                    store.sync(tool: tool, host: "devbox", sessions: found[tool] ?? [])
                }
                _ = store.recent.count + store.visibleCount
            }
        }
        func row(_ tool: AgentTool) throws -> AgentSession { try #require(store.sessions.first { $0.tool == tool }) }

        // Honest ones are as they were written.
        _ = try poll(folder: "/w/caf\u{E9}/demo", question: id)
        #expect(try row(.claudeCode).attentionEventID == id && alerts == 1)
        #expect(try row(.grokBuild).projectPath?.path == "/w/caf\u{E9}/demo")

        // A question told by any other name is another question, once.
        let marks = Self.marks
        for (question, count) in [(marks + "\u{300}", 2), (marks + "\u{300}", 2), (marks + "\u{302}", 3)] {
            let took = try poll(folder: "/w/" + marks, question: question)
            #expect(took < 0.1, "\(took) s")
            #expect(alerts == count)
            #expect(try row(.claudeCode).attentionEventID.map { $0.utf8.count <= 128 } == true)
            #expect(try row(.grokBuild).projectPath == nil)
        }
        // Nor is any that no file system could have a folder, for one of its
        // names or for all of them together.
        for folder in ["/w/" + String(repeating: "x", count: 1_000), String(repeating: "/abcdefg", count: 1_000)] {
            _ = try poll(folder: folder, question: id)
            #expect(try row(.grokBuild).projectPath == nil)
        }
    }

    /// Two homes whose names differ only in how an accent is composed are
    /// equal as Strings, and are two accounts' on the host.
    @Test("a session is bound to its own home's owner, not to a like-named home's")
    func boundHomeIsToldByItsBytes() {
        let host = UUID(), id = UUID(), composed = "/home/ren\u{E9}e", decomposed = "/home/rene\u{301}e"
        let homes = [RemoteHome(path: composed, user: "one"), RemoteHome(path: decomposed, user: "two")]
        let agent = RemoteProcessBinding.Agent(pid: 4242, name: "kimi-code", start: "t0")
        defer { RemoteProcessBinding.forget(id) }
        for (home, owner, other) in [(composed, "one", "two"), (decomposed, "two", "one")] {
            RemoteProcessBinding.bind(id, hostID: host, home: home, agent: agent, tool: .kimiCode)
            func isFound(runBy user: String) -> Bool {
                let record = RemoteProcessRecord(
                    pid: 4242, ppid: 1, user: user, comm: "kimi-code", args: "", cwd: "", tty: "", pane: nil, open: [],
                    openFailed: false, screen: nil, started: "t0")
                return RemoteProcessBinding.record(for: id, hostID: host, tool: .kimiCode, in: [record], homes: homes) != nil
            }
            #expect(isFound(runBy: owner) && !isFound(runBy: other))
        }
    }

    /// Removing a host reads what its helper says of it there and then.
    @Test("an uninstall reply is read in no more time than its length takes")
    func uninstallReplyIsReadAtOnce() throws {
        let shown = DisplayText.line(Self.marks), root = HelperLaunch.rootHelperPath
        for (reply, kept) in [
            (["ok": true, "kept": [["path": Self.marks, Self.marks: 1]]], [shown]),
            (["ok": true, "removed": [Self.marks]], []), (["ok": true, Self.marks: 1], []),
            (["ok": true, "kept": [["path": "/home/u/.swarmbar"]], "removed": [root]],
             ["/home/u/.swarmbar", "/home/u/.swarmbar/swarmbar-helper"]),
        ] as [([String: Any], [String])] {
            let data = try JSONSerialization.data(withJSONObject: reply)
            var cleanup: RemoteMonitorSupervisor.Cleanup?
            let took = processorSeconds { cleanup = RemoteMonitorSupervisor.cleanup(from: data, watchAs: .loginUser) }
            #expect(cleanup == .cleaned(kept: kept))
            #expect(took < 0.1, "\(took) s")
        }
    }
}
