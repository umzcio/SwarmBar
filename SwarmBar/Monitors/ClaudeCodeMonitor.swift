import Foundation

/// Claude Code: discovers sessions as ~/.claude*/projects/<escaped-cwd>/
/// <session-uuid>.jsonl (profiles share one store via symlink; roots are
/// deduped by resolved path) and polls the tail of each recent file.
/// Read-only; polling every few seconds is the phase 3 baseline, with
/// FSEventStream and hook integration as later sharpening.
struct ClaudeCodeMonitor: SessionMonitor {
    nonisolated static let discoveryWindow: TimeInterval = 8 * 60 * 60
    nonisolated static let tailBytes = 64 * 1024
    /// Ceiling for the growing tail read. A single record larger than this is
    /// pathological; giving up keeps a runaway file from being read whole on
    /// every poll.
    nonisolated static let maxTailBytes = 4 * 1024 * 1024

    func start(into store: SessionStore) async {
        while !Task.isCancelled {
            if !store.isPaused {
                let now = Date.now
                let sessions = await Task.detached { Self.read(now: now, context: .local()) }.value
                if let sessions { store.sync(tool: .claudeCode, sessions: sessions) }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    nonisolated static func roots(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
        var seen = Set<String>()
        var roots: [URL] = []
        for entry in entries where entry.lastPathComponent.hasPrefix(".claude") {
            let projects = entry.appendingPathComponent("projects").resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: projects.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  seen.insert(projects.path).inserted
            else { continue }
            roots.append(projects)
        }
        return roots
    }

    /// The most sessions one pass gives, the newest there are.
    nonisolated static let maxSessions = RemoteDiscovery.maxSessionsPerToolAndHome

    /// Caches only the raw tail, never the parsed status: parse takes
    /// `now` and can downgrade a status to idle once it goes stale, so a
    /// cached parse would freeze that time-dependent verdict and the row
    /// would stop updating even though the file itself is fine. Re-parsing
    /// a cached tail is cheap; re-reading the file is the expensive part.
    /// Internal rather than private so a test can show that one home's
    /// discovery leaves another root's entries alone.
    nonisolated static let tailCache = TailCache<Data>()

    nonisolated static func discover(
        now: Date, context: DiscoveryContext = .local()
    ) -> [AgentSession] {
        read(now: now, context: context) ?? []
    }

    /// One pass over a home, on the time it has for transcripts
    /// (DiscoveryContext.textBudget), the newest first.
    ///
    /// Nil when that ran out before every recent transcript was read: not
    /// looked at, which must not clear the rows as no sessions would.
    nonisolated static func read(now: Date, context: DiscoveryContext) -> [AgentSession]? {
        context.textBudget.timed { sessions(now: now, context: context, budget: context.textBudget) }
    }

    private nonisolated static func sessions(
        now: Date, context: DiscoveryContext, budget: SQLiteSnapshot.Budget
    ) -> [AgentSession]? {
        let fm = FileManager.default
        var recent: [(file: URL, project: String, id: UUID, size: Int, created: Date?, modified: Date)] = []
        let livePids = TerminalFocuser.claudePidsBySession(
            home: context.home,
            isLive: {
                context.processes.isAgent($0, names: ProcessIdentity.claudeNames, recordedAt: $1)
            },
            isOver: { budget.isSpent })
        let scanned = roots(home: context.home)
        for root in scanned {
            let projectDirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for projectDir in projectDirs {
                guard !budget.isSpent else { return nil }
                let files = (try? fm.contentsOfDirectory(
                    at: projectDir,
                    includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
                )) ?? []
                for file in files where file.pathExtension == "jsonl" {
                    guard let values = try? file.resourceValues(
                            forKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey]),
                          let mtime = values.contentModificationDate,
                          now.timeIntervalSince(mtime) < discoveryWindow,
                          let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent)
                    else { continue }
                    recent.append((
                        file, projectDir.lastPathComponent, id, values.fileSize ?? 0, values.creationDate, mtime))
                }
            }
        }
        if recent.count > maxSessions {
            budget.leaveOut("kept the newest \(maxSessions) of \(recent.count) \(AgentTool.claudeCode.rawValue) sessions")
        }
        recent.sort { $0.modified > $1.modified }

        var sessions: [AgentSession] = []
        for found in recent.prefix(maxSessions) {
            let tail = tailCache.value(for: found.file, size: found.size, modified: found.modified) {
                guard case .data(let lines) = BoundedRead.tail(of: found.file) else { return nil }
                return lines
            }
            let parsed = tail.flatMap { ClaudeSessionParser.parse(tail: $0, now: now, isOver: { budget.isSpent }) }
            // Nor does one it ran out in the middle of say anything.
            guard !budget.isSpent else { return nil }
            guard let parsed else { continue }
            let cwd = parsed.cwd ?? ClaudeSessionParser.decodeProjectDir(found.project)
            let projectPath = cwd.map { URL(fileURLWithPath: $0) }
            let pid = livePids[found.id.uuidString.lowercased()]
            sessions.append(AgentSession(
                id: found.id,
                tool: .claudeCode,
                projectName: projectPath?.lastPathComponent ?? found.project,
                projectPath: projectPath,
                status: parsed.status,
                startedAt: found.created ?? found.modified,
                lastActivityAt: found.modified,
                pid: pid.flatMap { pid_t(processID: $0) },
                processAlive: pid != nil,
                attentionEventID: parsed.attentionEventID
            ))
        }
        tailCache.retain(paths: Set(recent.map(\.file.path)), under: scanned.map(\.path))
        return sessions.sorted { $0.startedAt > $1.startedAt }
    }

    /// The trailing complete lines of a JSONL file. Starts at `tailBytes` and
    /// doubles until the window holds at least one full record, because a
    /// single record larger than the window would otherwise yield only a
    /// fragment and drop the session from discovery entirely. Reading from
    /// offset 0 always counts as complete.
    ///
    /// `start` lets a caller that found nothing readable in the default
    /// window ask for a bigger one; the ceiling is the same either way.
    nonisolated static func tail(of file: URL, startingAt start: Int = tailBytes) -> String? {
        tailText(of: file, startingAt: start)?.text
    }

    /// `tail(of:startingAt:)` plus whether the text runs from the file's
    /// real start. A remote mirror holds a file at its true size with
    /// zeros wherever the helper shipped nothing, so reading it from
    /// offset 0 is not reading it from the start. JSON never holds a raw
    /// NUL, which is how a hole is told from the file.
    nonisolated static func tailText(
        of file: URL, startingAt start: Int = tailBytes
    ) -> (text: String, fromStart: Bool)? {
        try? tailText(of: file, startingAt: start, paying: { _ in })
    }

    /// `tailText(of:startingAt:)` for a caller that keeps what it finds.
    /// Nil says the file was read and holds no complete record in reach. One
    /// that could not be read throws, since that says nothing of it.
    ///
    /// `paying` is asked before each window is read, with its size, by a
    /// caller whose reads share a budget. What it throws ends the look.
    nonisolated static func tailText(
        of file: URL, startingAt start: Int, paying: (Int) throws -> Void
    ) throws -> (text: String, fromStart: Bool)? {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()

        var window = UInt64(min(start, maxTailBytes))
        while true {
            let offset = size > window ? size - window : 0
            try paying(Int(size - offset))
            try handle.seek(toOffset: offset)
            guard let data = try handle.readToEnd() else { return nil }
            if offset == 0 { return (String(decoding: data, as: UTF8.self), !data.contains(0)) }
            // The window's first newline marks the end of the partial first
            // line, unless it is the file's own trailing newline, in which
            // case the whole window is occupied by one oversized record with
            // nothing complete after it, so this window doesn't hold a full
            // record yet and needs to grow. Looked for in the bytes: a
            // remote mirror's hole is up to 4 MB of them, and going through
            // it as text took a hundred times as long.
            let newline: Int? = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress,
                      let found = memchr(base, Int32(UInt8(ascii: "\n")), raw.count)
                else { return nil }
                return base.distance(to: UnsafeRawPointer(found))
            }
            if let newline, newline + 1 < data.count {
                return (String(decoding: data.dropFirst(newline + 1), as: UTF8.self), false)
            }
            if window >= UInt64(maxTailBytes) { return nil }
            window = min(window * 2, UInt64(maxTailBytes))
        }
    }
}
