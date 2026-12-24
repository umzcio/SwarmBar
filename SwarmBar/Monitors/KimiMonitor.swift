import Foundation

/// Kimi Code: ~/.kimi-code/session_index.jsonl maps sessionId -> sessionDir
/// -> workDir (last line wins on duplicate sessionId, since the index can
/// accumulate repeat entries). Each sessionDir has state.json (workDir,
/// updatedAt as an ISO string) and agents/main/wire.jsonl, whose trailing
/// events map to status via KimiWireParser. The wire flushes per settled
/// step (pending approval prompts never reach it in realtime), so the
/// recency heuristic remains the fallback when the parser finds nothing.
struct KimiMonitor: SessionMonitor {
    nonisolated static let discoveryWindow: TimeInterval = 8 * 60 * 60
    nonisolated static let activeAfter: TimeInterval = 2 * 60
    nonisolated static let staleAfter: TimeInterval = 30 * 60

    // What one pass over a home may cost, whatever its index says, beside
    // the time all its tools share (SQLiteSnapshot.Budget). The index is the
    // home's owner's to write, and every id in it once had its directory's
    // state and wire log read and parsed afresh: tens of thousands of ids
    // naming one directory with a large state.json held discovery for hours,
    // and every other home on the host waited.

    /// The directories an index names that are looked for, newest line
    /// first. Looking at one costs a few file times, and this is far more
    /// sessions than anyone keeps.
    nonisolated static let maxDirectories = 16_384
    /// The sessions examined, and so listed: as many as a remote home may
    /// contribute, those that may be live first and then the newest.
    nonisolated static let maxSessions = RemoteDiscovery.maxSessionsPerToolAndHome
    /// The longest state file read. The longest seen is some thirty
    /// kilobytes, and what is wanted of it is a path and a date.
    nonisolated static let maxStateBytes = 1 << 20
    /// The bytes of state files and wire logs read and parsed: a full list
    /// of sessions with the shortest tail of a wire log each.
    nonisolated static let passBytes = 32 << 20

    /// Kimi Code's process name, old and new. 2.0.0 runs as `kimi-code`;
    /// earlier builds ran as `kimi`. Matching only the old name made every
    /// live 2.0 session read as closed, and left Approve unable to find the
    /// terminal to read its selector.
    nonisolated static let processNames = ["kimi", "kimi-code"]

    func start(into store: SessionStore) async {
        await Self.poll(.kimiCode, into: store)
    }

    /// The loop of either member of the family.
    private static func poll(_ tool: AgentTool, into store: SessionStore) async {
        var last = LastReading(tool: tool)
        while !Task.isCancelled {
            if !store.isPaused {
                let now = Date.now
                let sessions = await Task.detached {
                    Self.discover(now: now, context: .local(), tool: tool)
                }.value
                store.sync(tool: tool, sessions: last.updated(by: sessions))
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    nonisolated static func defaultRoot(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(".kimi-code")
    }

    /// BearCode is a fork of the kimi-code engine: identical state layout
    /// under ~/.bearcode, identical wire protocol and hooks.
    ///
    /// Liveness has to match two shapes. From 0.34.0 it sets
    /// `process.title`, so it appears as a bare `bearcode` like Kimi does.
    /// Before that it ran as `node .../bearcode-cli/.../main.mjs` and only
    /// the command line identified it. Matching just one of these silently
    /// breaks the other: when the rename landed, every BearCode session
    /// read as dead and Approve fell through to opening a blank terminal.
    struct BearCode: SessionMonitor {
        nonisolated static let processName = "bearcode"
        nonisolated static let commandPattern = "bearcode-cli/apps/kimi-code/dist/main.mjs"

        func start(into store: SessionStore) async {
            await KimiMonitor.poll(.bearCode, into: store)
        }

        nonisolated static func defaultRoot(
            home: URL = FileManager.default.homeDirectoryForCurrentUser
        ) -> URL {
            home.appendingPathComponent(".bearcode")
        }
    }

    /// Discovery for either member of the family against a context: its
    /// root under the context's home, liveness from the context's process
    /// table matched the way that member's process names itself, and
    /// sessionDir paths translated through `locate`.
    ///
    /// A pid is looked up only when the context asks for one, and only for
    /// a session still live after the per-directory cap. See
    /// `DiscoveryContext.resolvesPids` for why the Mac does not.
    ///
    /// Nil when there is an index and it could not be looked through on what
    /// the context's budget had left: not looked at, which must not clear
    /// the rows as no sessions would.
    nonisolated static func discover(
        now: Date, context: DiscoveryContext, tool: AgentTool = .kimiCode
    ) -> [AgentSession]? {
        let isBearCode = tool == .bearCode
        let root = isBearCode
            ? BearCode.defaultRoot(home: context.home)
            : defaultRoot(home: context.home)
        let liveCounts = isBearCode
            ? context.processes.directoryCounts(
                processName: BearCode.processName, orCommandPattern: BearCode.commandPattern)
            : context.processes.directoryCounts(processNames: processNames)
        let budget = context.budget
        let found = read(
            root: root, liveCounts: liveCounts, now: now, tool: tool, locate: context.locate, budget: budget)
        guard let sessions = found, context.resolvesPids else { return found }
        let names = isBearCode ? [BearCode.processName] : processNames
        return budget.timed {
            sessions.map { session in
                // Without a pid, as past the budget, a row takes no keys.
                guard session.processAlive, !budget.isSpent, let cwd = session.projectPath?.path
                else { return session }
                var session = session
                session.pid = context.processes.pid(processNames: names, cwd: cwd).flatMap { pid_t(processID: $0) }
                return session
            }
        }
    }

    /// The working directory from state.json.
    ///
    /// The 0.34.0 engine renamed this key from `workDir` to `cwd`. Both are
    /// read because a state directory outlives an upgrade: files written by
    /// the old engine sit beside files written by the new one.
    nonisolated static func stateWorkDir(_ json: [String: Any]?) -> String? {
        BoundedRead.path(json?["workDir"]) ?? BoundedRead.path(json?["cwd"])
    }

    /// The last-updated stamp from state.json.
    ///
    /// Also changed in 0.34.0, from an ISO 8601 string to a number. The
    /// number is epoch milliseconds, so it is scaled by magnitude rather
    /// than assumed: a seconds value for any plausible date is far below
    /// the threshold, and reading milliseconds as seconds would place the
    /// session tens of thousands of years in the future and hide it behind
    /// the discovery window forever.
    ///
    /// Returning nil here is not harmless. `discover` skips a session whose
    /// activity cannot be dated at all, so before this parsed, a session
    /// new enough to have no wire log yet would not appear. A date outside
    /// PlausibleDate's range is still nil: the file is the host's to write,
    /// and a far-future one would never leave the discovery window.
    nonisolated static func stateUpdatedAt(_ json: [String: Any]?, now: Date = .now) -> Date? {
        if let text = json?["updatedAt"] as? String {
            return PlausibleDate.check(ClaudeSessionParser.date(text), now: now)
        }
        guard let number = json?["updatedAt"] as? Double, number > 0 else { return nil }
        let seconds = number > 1_000_000_000_000 ? number / 1000 : number
        return PlausibleDate.epoch(seconds, now: now)
    }

    /// The sessions under one root, read on a budget of its own, or none
    /// where its index could not be looked through.
    nonisolated static func discover(
        root: URL,
        liveCounts: [String: Int]? = nil,
        now: Date,
        tool: AgentTool = .kimiCode,
        locate: (String) -> URL = { URL(fileURLWithPath: $0) }
    ) -> [AgentSession] {
        read(root: root, liveCounts: liveCounts, now: now, tool: tool, locate: locate,
             budget: SQLiteSnapshot.Budget()) ?? []
    }

    /// One pass over a root, on the budget of a pass over its home. `bytes`
    /// is what its state files and wire logs are drawn from, each read at
    /// most once.
    ///
    /// Nil when there is an index and it could not be looked through before
    /// the budget ran out, since a session named in what is left of it may
    /// be running. A session whose files neither budget reached keeps its
    /// row, dated by them and named by the index. If it is live the row says
    /// nobody looked, and does not pass for one that has gone quiet.
    nonisolated static func read(
        root: URL,
        liveCounts: [String: Int]?,
        now: Date,
        tool: AgentTool,
        locate: (String) -> URL,
        budget: SQLiteSnapshot.Budget,
        bytes: BoundedRead.Budget = BoundedRead.Budget(bytes: passBytes)
    ) -> [AgentSession]? {
        let indexFile = root.appendingPathComponent("session_index.jsonl")
        guard BoundedRead.facts(of: indexFile) != nil else { return [] }
        return budget.timed {
            sessions(
                index: indexFile, liveCounts: liveCounts, now: now, tool: tool, locate: locate,
                budget: budget, bytes: bytes)
        }
    }

    private nonisolated static func sessions(
        index indexFile: URL,
        liveCounts: [String: Int]?,
        now: Date,
        tool: AgentTool,
        locate: (String) -> URL,
        budget: SQLiteSnapshot.Budget,
        bytes: BoundedRead.Budget
    ) -> [AgentSession]? {
        guard !budget.isSpent else { return nil }
        // The tail, never the whole file: the helper ships a remote index as
        // its last maxTailBytes at its true size, so a mirrored index can be
        // a hole of any length the host names. The newest lines are the
        // ones that matter, since a later line for a session wins.
        guard case .data(let index) = BoundedRead.tail(
            of: indexFile, startingAt: ClaudeCodeMonitor.maxTailBytes) else { return nil }
        func isLive(_ workDir: String?) -> Bool {
            guard let liveCounts else { return true }
            return workDir.map { (liveCounts[$0] ?? 0) > 0 } ?? false
        }

        // Judged by what costs nothing to look at, before anything is
        // parsed. A stamp in state.json is no later than the write that put
        // it there, so a session neither of whose files was written inside
        // the window is not in it.
        guard let indexed = indexed(index, tool: tool, locate: locate, budget: budget) else { return nil }
        var recent: [(found: Indexed, live: Bool, touched: Date)] = []
        for found in indexed {
            guard !budget.isSpent else { return nil }
            guard let touched = found.touched(now: now),
                  now.timeIntervalSince(touched) < discoveryWindow
            else { continue }
            recent.append((found, isLive(found.entry.workDir), touched))
        }
        if recent.count > maxSessions {
            budget.leaveOut("kept the newest \(maxSessions) of \(recent.count) \(tool.rawValue) sessions")
        }
        recent.sort { $0.live != $1.live ? $0.live : $0.touched > $1.touched }

        // Kept by the file itself, so two directories that link one file
        // have it read once.
        var states: [BoundedRead.Facts.Identity: State] = [:]
        var wires: [BoundedRead.Facts.Identity: Wire] = [:]
        var sessions: [AgentSession] = []
        var unread = 0
        for (found, isLiveByIndex, _) in recent.prefix(maxSessions) {
            let state = found.state.map { facts in
                states[facts.identity] ?? autoreleasepool {
                    readState(of: found.stateFile, facts, now: now, budget: budget, bytes: bytes)
                }
            }
            if let state, let facts = found.state { states[facts.identity] = state }

            // lastActivity is the newer of state.json's updatedAt and the
            // wire log's mtime; whichever file was touched most recently.
            // A mirrored file carries the mtime its host named, so it is
            // held to the same range as the state file's stamp.
            let wireModified = PlausibleDate.check(found.wire?.modified, now: now)
            guard let lastActivity = [state?.updatedAt, wireModified].compactMap({ $0 }).max() else { continue }
            let age = now.timeIntervalSince(lastActivity)
            guard age < discoveryWindow else { continue }

            func created(_ url: URL) -> Date? {
                (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            }
            let startedAt = created(found.directory) ?? created(found.wireFile) ?? lastActivity

            let workDir = state?.workDir ?? found.entry.workDir
            let projectPath = workDir.map(URL.workingDirectory)
            let live = state?.workDir.map(isLive) ?? isLiveByIndex
            var status: SessionStatus = live && age < activeAfter
                ? .working(activity: "Working…")
                : .idle
            var isUnread = state?.isUnread ?? false
            if live, age < staleAfter, let facts = found.wire {
                let wire = wires[facts.identity] ?? autoreleasepool {
                    readWire(of: found.wireFile, budget: budget, bytes: bytes)
                }
                wires[facts.identity] = wire
                switch wire {
                case .says(let parsed):
                    status = parsed ?? status
                case .unread:
                    status = .working(activity: DiscoveryContext.notLookedAt)
                    isUnread = true
                }
            }
            if isUnread { unread += 1 }

            sessions.append(AgentSession(
                id: StableID.uuid(for: found.entry.sessionId),
                tool: tool,
                projectName: projectPath?.lastPathComponent ?? found.directory.lastPathComponent,
                projectPath: projectPath,
                status: status,
                startedAt: startedAt,
                lastActivityAt: lastActivity,
                processAlive: live
            ))
        }
        if unread > 0 { budget.leaveOut("left \(unread) \(tool.rawValue) sessions unread") }
        if let liveCounts { sessions = capLive(sessions, counts: liveCounts) }
        return sessions.sorted { $0.startedAt > $1.startedAt }
    }

    /// What one state.json says of its session.
    private struct State {
        var workDir: String?
        var updatedAt: Date?
        /// Neither budget had room for it.
        var isUnread = false
    }

    /// One that says nothing, for whatever reason, is dated by when it was
    /// written, as a wire log is.
    private nonisolated static func readState(
        of file: URL, _ facts: BoundedRead.Facts, now: Date,
        budget: SQLiteSnapshot.Budget, bytes: BoundedRead.Budget
    ) -> State {
        let written = PlausibleDate.check(facts.modified, now: now)
        guard !budget.isSpent else { return State(updatedAt: written, isUnread: true) }
        switch BoundedRead.read(file, limit: maxStateBytes, budget: bytes) {
        case .data(let data):
            guard let json = BoundedRead.json(data) as? [String: Any] else { return State(updatedAt: written) }
            return State(workDir: stateWorkDir(json), updatedAt: stateUpdatedAt(json, now: now))
        case .unreadable:
            return State(updatedAt: written)
        case .overBudget:
            return State(updatedAt: written, isUnread: true)
        }
    }

    /// What came of reading the end of a wire log.
    private enum Wire {
        /// The status it describes, nil for one that describes none.
        case says(SessionStatus?)
        /// Neither budget had room for it.
        case unread
    }

    private nonisolated static func readWire(
        of file: URL, budget: SQLiteSnapshot.Budget, bytes: BoundedRead.Budget
    ) -> Wire {
        guard !budget.isSpent else { return .unread }
        switch BoundedRead.tail(of: file, budget: bytes) {
        case .data(let tail):
            let status = KimiWireParser.parse(tail: tail, budget: budget)
            return status == nil && budget.isSpent ? .unread : .says(status)
        case .unreadable:
            return .says(nil)
        case .overBudget:
            return .unread
        }
    }

    /// What the index says of one directory.
    private struct Entry {
        let sessionId: String
        let workDir: String?
        /// Whether the directory is named for that id.
        let isNamed: Bool
    }

    /// A session directory the index names, with what its files say of
    /// themselves unread.
    private struct Indexed {
        var entry: Entry
        let directory: URL
        let state: BoundedRead.Facts?
        let wire: BoundedRead.Facts?

        var stateFile: URL { directory.appendingPathComponent("state.json") }
        var wireFile: URL { directory.appendingPathComponent("agents/main/wire.jsonl") }

        /// When either file was last written, held to PlausibleDate's
        /// range. Nil when there is neither, and nothing to list.
        func touched(now: Date) -> Date? {
            [state?.modified, wire?.modified]
                .compactMap { PlausibleDate.check($0, now: now) }
                .max()
        }
    }

    /// The sessions an index names, one per directory, or nil when `budget`
    /// ran out before the end of it.
    ///
    /// The last line for a sessionId wins, since the index can accumulate
    /// repeat entries. Two ids naming one directory are one session, not
    /// two: the directory's one state.json and one wire log are all there
    /// is to say of either, so two rows would only say the same thing
    /// twice, and announce it twice. The row takes the id the directory is
    /// named for, as every directory these tools make is, which is the id
    /// their hooks report; failing that, the newest line's.
    ///
    /// A line whose id or directory is longer than any can be names no
    /// session (BoundedRead.name).
    private nonisolated static func indexed(
        _ index: Data, tool: AgentTool, locate: (String) -> URL, budget: SQLiteSnapshot.Budget
    ) -> [Indexed]? {
        // From the newest line back, so the newest directories are the ones
        // looked for. Told apart by their bytes: as text, tens of thousands
        // of names could take seconds to look up (BoundedRead.name).
        var ids = Set<[UInt8]>()
        var known: [[UInt8]: Int] = [:]
        var named: [(path: String, entry: Entry)] = []
        for record in BoundedRead.Records(index) {
            guard !budget.isSpent else { return nil }
            // No directory this Mac could open has a longer path.
            guard let line = BoundedRead.json(record) as? [String: Any],
                  let sessionId = BoundedRead.name(line["sessionId"]),
                  let sessionDir = BoundedRead.name(line["sessionDir"], maxBytes: Int(PATH_MAX)),
                  ids.insert(Array(sessionId.utf8)).inserted
            else { continue }
            let path = Array(sessionDir.utf8), ownName = [UInt8(ascii: "/")] + sessionId.utf8
            let entry = Entry(
                sessionId: sessionId, workDir: BoundedRead.path(line["workDir"]),
                isNamed: path.suffix(ownName.count).elementsEqual(ownName))
            if let place = known[path] {
                if entry.isNamed, !named[place].entry.isNamed { named[place].entry = entry }
            } else if named.count < maxDirectories {
                known[path] = named.count
                named.append((sessionDir, entry))
            } else {
                budget.leaveOut("looked for only the newest \(maxDirectories) \(tool.rawValue) session directories")
            }
        }

        // Then in the index's own order. Directories are told apart by what
        // they are, not how they are spelled, so no other spelling of one,
        // or link to it, is a session of its own.
        var places: [BoundedRead.Facts.Identity: Int] = [:]
        var found: [Indexed] = []
        for (path, entry) in named.reversed() {
            guard !budget.isSpent else { return nil }
            // The index stores an absolute path as the tool wrote it, which
            // for a remote host names a directory on that host, not here.
            let directory = locate(path)
            guard let facts = BoundedRead.facts(of: directory), facts.isDirectory else { continue }
            if let place = places[facts.identity] {
                if entry.isNamed || !found[place].entry.isNamed { found[place].entry = entry }
                continue
            }
            places[facts.identity] = found.count
            found.append(Indexed(
                entry: entry, directory: directory,
                state: BoundedRead.facts(of: directory.appendingPathComponent("state.json")),
                wire: BoundedRead.facts(of: directory.appendingPathComponent("agents/main/wire.jsonl"))))
        }
        return found
    }

    /// Sessions share workDirs across restarts, and a killed session's
    /// wire still parses as working for a while. Only as many sessions per
    /// directory can be non-idle as there are kimi processes running
    /// there; the newest win.
    nonisolated static func capLive(
        _ sessions: [AgentSession],
        counts: [String: Int]
    ) -> [AgentSession] {
        var remaining = counts
        return sessions
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
            .map { session in
                guard session.status != .idle,
                      let directory = session.projectPath?.path
                else { return session }
                if remaining[directory, default: 0] > 0 {
                    remaining[directory]! -= 1
                    return session
                }
                var demoted = session
                demoted.status = .idle
                demoted.processAlive = false
                demoted.pid = nil
                return demoted
            }
    }
}
