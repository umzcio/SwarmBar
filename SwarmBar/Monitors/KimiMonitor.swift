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

    // What one pass over a home may cost, whatever its index says. The
    // index is the home's owner's to write, and every id in it once had its
    // directory's state and wire log read and parsed afresh: tens of
    // thousands of ids naming one directory with a large state.json held
    // discovery for hours, and every other home on the host waited.

    /// The directories an index names that are looked for, newest line
    /// first. Looking at one costs a few file times, and this is far more
    /// sessions than anyone keeps.
    nonisolated static let maxDirectories = 16_384
    /// The sessions examined, and so listed: as many as a remote home may
    /// contribute, those that may be live first and then the newest.
    nonisolated static let maxSessions = RemoteDiscovery.maxSessionsPerToolAndHome
    /// The bytes of state files and wire logs read and parsed. Room for
    /// the largest state file there can be beside a full list of honest
    /// ones, which run to a few kilobytes.
    nonisolated static let passBytes = 2 * BoundedRead.wholeFileLimit

    /// Kimi Code's process name, old and new. 2.0.0 runs as `kimi-code`;
    /// earlier builds ran as `kimi`. Matching only the old name made every
    /// live 2.0 session read as closed, and left Approve unable to find the
    /// terminal to read its selector.
    nonisolated static let processNames = ["kimi", "kimi-code"]

    func start(into store: SessionStore) async {
        while !Task.isCancelled {
            if !store.isPaused {
                let now = Date.now
                let sessions = await Task.detached {
                    Self.discover(now: now, context: .local())
                }.value
                store.sync(tool: .kimiCode, sessions: sessions)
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
            while !Task.isCancelled {
                if !store.isPaused {
                    let now = Date.now
                    let sessions = await Task.detached {
                        KimiMonitor.discover(now: now, context: .local(), tool: .bearCode)
                    }.value
                    store.sync(tool: .bearCode, sessions: sessions)
                }
                try? await Task.sleep(for: .seconds(5))
            }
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
    nonisolated static func discover(
        now: Date, context: DiscoveryContext, tool: AgentTool = .kimiCode
    ) -> [AgentSession] {
        let isBearCode = tool == .bearCode
        let root = isBearCode
            ? BearCode.defaultRoot(home: context.home)
            : defaultRoot(home: context.home)
        let liveCounts = isBearCode
            ? context.processes.directoryCounts(
                processName: BearCode.processName, orCommandPattern: BearCode.commandPattern)
            : context.processes.directoryCounts(processNames: processNames)
        let sessions = discover(
            root: root, liveCounts: liveCounts, now: now, tool: tool, locate: context.locate)
        guard context.resolvesPids else { return sessions }
        let names = isBearCode ? [BearCode.processName] : processNames
        return sessions.map { session in
            guard session.processAlive, let cwd = session.projectPath?.path else { return session }
            var session = session
            session.pid = context.processes.pid(processNames: names, cwd: cwd).flatMap { pid_t(processID: $0) }
            return session
        }
    }

    /// The working directory from state.json.
    ///
    /// The 0.34.0 engine renamed this key from `workDir` to `cwd`. Both are
    /// read because a state directory outlives an upgrade: files written by
    /// the old engine sit beside files written by the new one.
    nonisolated static func stateWorkDir(_ json: [String: Any]?) -> String? {
        (json?["workDir"] as? String) ?? (json?["cwd"] as? String)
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

    /// One pass over a root. `budget` is what its state files and wire logs
    /// are read from, each at most once.
    ///
    /// A session the budget did not reach keeps its row, dated by its files
    /// and named by the index, with the status its recency gives, as when
    /// its wire log says nothing.
    nonisolated static func discover(
        root: URL,
        liveCounts: [String: Int]? = nil,
        now: Date,
        tool: AgentTool = .kimiCode,
        locate: (String) -> URL = { URL(fileURLWithPath: $0) },
        budget: BoundedRead.Budget = BoundedRead.Budget(bytes: passBytes)
    ) -> [AgentSession] {
        let indexFile = root.appendingPathComponent("session_index.jsonl")
        // The tail, never the whole file: the helper ships a remote index as
        // its last maxTailBytes at its true size, so a mirrored index can be
        // a hole of any length the host names. The newest lines are the
        // ones that matter, since a later line for a session wins.
        guard let text = ClaudeCodeMonitor.tail(
            of: indexFile, startingAt: ClaudeCodeMonitor.maxTailBytes) else { return [] }
        func isLive(_ workDir: String?) -> Bool {
            guard let liveCounts else { return true }
            return workDir.map { (liveCounts[$0] ?? 0) > 0 } ?? false
        }

        // Judged by what costs nothing to look at, before anything is
        // parsed. A stamp in state.json is no later than the write that put
        // it there, so a session neither of whose files was written inside
        // the window is not in it.
        let recent = indexed(text, locate: locate)
            .compactMap { found -> (found: Indexed, live: Bool, touched: Date)? in
                guard let touched = found.touched(now: now),
                      now.timeIntervalSince(touched) < discoveryWindow
                else { return nil }
                return (found, isLive(found.entry.workDir), touched)
            }
            .sorted { $0.live != $1.live ? $0.live : $0.touched > $1.touched }
            .prefix(maxSessions).map(\.found)

        // Kept by the file itself, so two directories that link one file
        // have it read once.
        var states: [BoundedRead.Facts.Identity: State] = [:]
        var statuses: [BoundedRead.Facts.Identity: SessionStatus?] = [:]
        var sessions: [AgentSession] = []
        for found in recent {
            let state = found.state.map { facts in
                states[facts.identity] ?? readState(of: found.stateFile, facts, now: now, budget: budget)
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
            let projectPath = workDir.map { URL(fileURLWithPath: $0) }
            let live = isLive(workDir)
            let fallback: SessionStatus = live && age < activeAfter
                ? .working(activity: "Working…")
                : .idle
            var parsed: SessionStatus?
            if live, age < staleAfter, let wire = found.wire {
                parsed = statuses[wire.identity]
                    ?? wireStatus(of: found.wireFile, size: wire.size, budget: budget)
                statuses[wire.identity] = .some(parsed)
            }

            sessions.append(AgentSession(
                id: StableID.uuid(for: found.entry.sessionId),
                tool: tool,
                projectName: projectPath?.lastPathComponent ?? found.directory.lastPathComponent,
                projectPath: projectPath,
                status: parsed ?? fallback,
                startedAt: startedAt,
                lastActivityAt: lastActivity,
                processAlive: live
            ))
        }
        if let liveCounts { sessions = capLive(sessions, counts: liveCounts) }
        return sessions.sorted { $0.startedAt > $1.startedAt }
    }

    /// What one state.json says of its session.
    private struct State {
        var workDir: String?
        var updatedAt: Date?
    }

    private nonisolated static func readState(
        of file: URL, _ facts: BoundedRead.Facts, now: Date, budget: BoundedRead.Budget
    ) -> State {
        switch BoundedRead.read(file, budget: budget) {
        case .data(let data):
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return State(workDir: stateWorkDir(json), updatedAt: stateUpdatedAt(json, now: now))
        case .unreadable:
            return State()
        case .overBudget:
            // Not looked at, so dated by when it was written.
            return State(updatedAt: PlausibleDate.check(facts.modified, now: now))
        }
    }

    /// The status the end of a wire log describes, or nil when it says
    /// nothing or `budget` has no room for it. The most a tail can run to
    /// is held back first, since how far back it has to reach is only known
    /// once it has been read, and what it did not use is returned.
    private nonisolated static func wireStatus(
        of file: URL, size: Int, budget: BoundedRead.Budget
    ) -> SessionStatus? {
        let most = min(size, ClaudeCodeMonitor.maxTailBytes)
        guard budget.take(most), let tail = ClaudeCodeMonitor.tail(of: file) else { return nil }
        budget.giveBack(most - min(most, tail.utf8.count))
        return KimiWireParser.parse(tail: tail)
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

    /// The sessions an index names, one per directory.
    ///
    /// The last line for a sessionId wins, since the index can accumulate
    /// repeat entries. Two ids naming one directory are one session, not
    /// two: the directory's one state.json and one wire log are all there
    /// is to say of either, so two rows would only say the same thing
    /// twice, and announce it twice. The row takes the id the directory is
    /// named for, as every directory these tools make is, which is the id
    /// their hooks report; failing that, the newest line's.
    private nonisolated static func indexed(_ text: String, locate: (String) -> URL) -> [Indexed] {
        // From the newest line back, so the newest directories are the ones
        // looked for.
        var ids = Set<String>()
        var entries: [String: Entry] = [:]
        var paths: [String] = []
        for raw in text.split(separator: "\n").reversed() {
            guard let data = raw.data(using: .utf8),
                  let line = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let sessionId = line["sessionId"] as? String,
                  let sessionDir = line["sessionDir"] as? String,
                  ids.insert(sessionId).inserted
            else { continue }
            let entry = Entry(
                sessionId: sessionId, workDir: line["workDir"] as? String,
                isNamed: sessionDir.hasSuffix("/" + sessionId))
            if let known = entries[sessionDir] {
                if entry.isNamed, !known.isNamed { entries[sessionDir] = entry }
            } else if paths.count < maxDirectories {
                entries[sessionDir] = entry
                paths.append(sessionDir)
            }
        }

        // Then in the index's own order. Directories are told apart by what
        // they are, not how they are spelled, so no other spelling of one,
        // or link to it, is a session of its own.
        var places: [BoundedRead.Facts.Identity: Int] = [:]
        var found: [Indexed] = []
        for path in paths.reversed() {
            guard let entry = entries[path] else { continue }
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
    private nonisolated static func capLive(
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
                return demoted
            }
    }
}
