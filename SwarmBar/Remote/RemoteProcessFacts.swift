import Foundation

/// A remote host's process table, as the helper shipped it, answering the
/// questions discovery asks of this Mac's. Discovery runs against the
/// mirror, so every directory it asks about is a mirror path; each one is
/// turned back into the host's own path before it is matched, because the
/// process records name the host's files.
///
/// Where the local answers come from parsing lsof output, these build the
/// same output from the records and hand it to the same parser, so the
/// rules for which files count stay in one place.
struct RemoteProcessFacts: ProcessFacts {
    private let processes: [RemoteProcessRecord]
    private let failed: Bool
    private let mirror: RemoteMirror

    /// Pids whose open files the helper could not read. Their `open` is
    /// empty because it is unknown, not because they hold nothing, so
    /// RemoteDiscovery reports them rather than letting the gap pass.
    let unreadablePids: [Int]

    nonisolated init(processes: [RemoteProcessRecord], failed: Bool, mirror: RemoteMirror) {
        // When ps itself failed there is no table at all, so nothing can be
        // vouched for and every question gets an empty answer. RemoteDiscovery
        // marks every tool unverified in that case, so those answers are
        // never synced as sessions having ended.
        self.processes = failed ? [] : processes
        self.failed = failed
        self.mirror = mirror
        self.unreadablePids = failed ? [] : processes.filter(\.openFailed).map(\.pid)
    }

    nonisolated func isAlive(_ pid: Int) -> Bool {
        processes.contains { $0.pid == pid }
    }

    /// A pid a tool wrote into its own record (Claude's sessions/<pid>.json,
    /// Grok's active_sessions.json) outlives its process, and the number
    /// goes to whatever the host starts next. Bare membership in the table
    /// let a dead session's record bind its row to another agent of the
    /// same user, sitting at its own prompt. So, as ProcessIdentity on this
    /// Mac: the process must carry one of the tool's names, and, where the
    /// helper shipped its start time, have started no later than the record
    /// (a start time with no record time proves nothing). The table holds
    /// only the home owner's processes, which is the owner check.
    ///
    /// An older helper ships no start time, so the name is all there is.
    /// Such a row keeps its pid and stays alive, as it did, but takes no
    /// keys or reply (RemoteMonitorSupervisor.paneTarget), and an older
    /// helper is never aimed at anyway.
    nonisolated func isAgent(_ pid: Int, names: Set<String>, recordedAt: Date?) -> Bool {
        guard let record = processes.first(where: { $0.pid == pid }), names.contains(record.comm)
        else { return false }
        guard let started = record.startedAt else { return true }
        guard let recordedAt else { return false }
        return Date(timeIntervalSince1970: started) <= recordedAt.addingTimeInterval(ProcessIdentity.slack)
    }

    /// One of `names`, run by the home's owner: enough to keep a row
    /// alive, never to bind it to the pid.
    nonisolated func isNamedAgent(_ pid: Int, names: Set<String>) -> Bool {
        processes.contains { $0.pid == pid && names.contains($0.comm) }
    }

    /// Whether the process that ran a row of `tool` when it was last read
    /// has gone. By its pid, or for a tool whose sessions are only matched by
    /// directory, by there being none of it left there. False when nothing
    /// says, as when one of them is somewhere the helper could not see. The
    /// table is gone through once, however many rows are asked of.
    nonisolated func hasEnded(_ tool: AgentTool) -> (AgentSession) -> Bool {
        switch tool {
        case .claudeCode, .codex, .grokBuild, .antigravity:
            let pids = Set(running(tool).map(\.pid))
            return { row in row.processAlive && row.pid.map { !pids.contains(Int($0)) } ?? false }
        case .kimiCode, .bearCode, .openCode:
            guard let directories = directories(of: tool) else { return { _ in false } }
            return { row in row.processAlive && row.projectPath.map { directories[$0.path] == nil } ?? false }
        }
    }

    /// `rows` of `tool` in the home, some read and some only kept, with no
    /// more of them open in a folder than it has processes there: the newest
    /// are, and the rest are over. The tool's own reader has it so when it
    /// reads them all. The other tools say themselves which process has which
    /// session.
    nonisolated func capLive(_ rows: [AgentSession], of tool: AgentTool) -> [AgentSession] {
        switch tool {
        case .claudeCode, .codex, .grokBuild, .antigravity: rows
        case .kimiCode, .bearCode, .openCode: directories(of: tool).map { KimiMonitor.capLive(rows, counts: $0) } ?? rows
        }
    }

    private nonisolated func running(_ tool: AgentTool) -> [RemoteProcessRecord] {
        processes.filter {
            ProbeResult.tool(forProcess: $0.comm) == tool
                || tool == .bearCode && $0.args.contains(KimiMonitor.BearCode.commandPattern)
        }
    }

    /// How many processes of `tool` run in each directory, or nil when one of
    /// them is somewhere the helper could not see.
    private nonisolated func directories(of tool: AgentTool) -> [String: Int]? {
        let running = running(tool)
        return running.contains(where: \.cwd.isEmpty) ? nil : counts(running)
    }

    nonisolated func directoryCounts(processNames: [String]) -> [String: Int] {
        counts(processes.filter { processNames.contains($0.comm) })
    }

    /// The helper already resolves an interpreter-launched BearCode to the
    /// name `bearcode`, so the pattern only matters for a record it could
    /// not resolve. Both are tried, as locally.
    nonisolated func directoryCounts(processName: String, orCommandPattern: String) -> [String: Int] {
        counts(processes.filter { $0.comm == processName || $0.args.contains(orCommandPattern) })
    }

    /// Nil when the table failed, or holds a Codex process whose open files
    /// are unknown: any rollout may be open in that one. (RemoteDiscovery
    /// keeps that home's earlier Codex rows either way.)
    nonisolated func codexPidsBySessionSuffix(sessionsRoot: String) -> [String: Int]? {
        let codex = processes.filter { $0.comm == "codex" }
        guard !failed, !codex.contains(where: \.openFailed), let root = remotePath(sessionsRoot)
        else { return nil }
        return TerminalFocuser.codexPids(inLsofOutput: lsofOutput(codex), sessionsRoot: root)
    }

    /// Keys are the host's paths. Callers only read the last component,
    /// which is the same on both sides.
    nonisolated func heldFiles(processName: String, inDirectory: String) -> [String: Int] {
        guard let directory = remotePath(inDirectory) else { return [:] }
        return ProcessLiveness.heldFiles(
            inLsofOutput: lsofOutput(processes.filter { $0.comm == processName }),
            directory: directory)
    }

    nonisolated func cwd(pid: Int) -> String? {
        processes.first { $0.pid == pid }.flatMap { $0.cwd.isEmpty ? nil : $0.cwd }
    }

    /// The newest match, taken as the highest pid. Locally pgrep's last
    /// line is preferred for the same reason: a fresh launch in a directory
    /// is the one the user is looking at.
    nonisolated func pid(processNames: [String], cwd: String) -> Int? {
        processes
            .filter { processNames.contains($0.comm) && $0.cwd == cwd }
            .map(\.pid)
            .max()
    }

    /// The process's screen, which the helper captures only for tools that
    /// need it.
    nonisolated func screen(pid: Int) -> String? {
        processes.first { $0.pid == pid }?.screen
    }

    private nonisolated func counts(_ matching: [RemoteProcessRecord]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for record in matching where !record.cwd.isEmpty {
            counts[record.cwd, default: 0] += 1
        }
        return counts
    }

    private nonisolated func remotePath(_ mirrorPath: String) -> String? {
        mirror.remote(URL(fileURLWithPath: mirrorPath))
    }

    /// `lsof -F pn` output for these records: a p line, then an n line per
    /// open file. A record whose files are unknown is left out entirely, so
    /// it can never be read as holding nothing in particular. So is a path
    /// with a newline in it, looked for as a byte, since text does not see
    /// one that follows a carriage return.
    private nonisolated func lsofOutput(_ records: [RemoteProcessRecord]) -> String {
        var lines: [String] = []
        for record in records where !record.openFailed {
            lines.append("p\(record.pid)")
            for path in record.open where !path.utf8.contains(UInt8(ascii: "\n")) {
                lines.append("n\(path)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
