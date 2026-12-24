import Foundation

/// Every question discovery asks about running processes. Locally the
/// answers come from pgrep, lsof and kill on this Mac; for a remote host
/// they come from the process table the helper ships, read against a
/// mirror of that host's files. Keeping the questions behind one protocol
/// is what lets the same discovery code run in both places.
protocol ProcessFacts: Sendable {
    func isAlive(_ pid: Int) -> Bool
    /// Whether `pid`, read from a tool's own record written at
    /// `recordedAt`, is still that tool's process (one of `names`) rather
    /// than whatever got the number after it exited.
    func isAgent(_ pid: Int, names: Set<String>, recordedAt: Date?) -> Bool
    /// Whether `pid` is one of `names`, run by this user, with no record
    /// time to hold its start to. Enough to keep a row alive, never to bind
    /// a session to the pid.
    func isNamedAgent(_ pid: Int, names: Set<String>) -> Bool
    /// Whether `pid` is Codex's own background server, which has the prompts
    /// of its sessions in its hands and takes answers to them by itself.
    func isCodexServer(_ pid: Int) -> Bool
    func directoryCounts(processNames: [String]) -> [String: Int]
    func directoryCounts(processName: String, orCommandPattern: String) -> [String: Int]
    /// The process holding each Codex rollout beneath `sessionsRoot` open,
    /// by the "<uuid>.jsonl" its name ends in, or nil when that could not
    /// be read. The two differ: a rollout no process has open is asking
    /// nothing, and one whose holder is unknown may be.
    func codexPidsBySessionSuffix(sessionsRoot: String) -> [String: Int]?
    func heldFiles(processName: String, inDirectory: String) -> [String: Int]
    func cwd(pid: Int) -> String?
    func pid(processNames: [String], cwd: String) -> Int?
}

extension ProcessFacts {
    /// A table that knows nothing of start times or names can only say the
    /// pid is there. This Mac's and a remote host's tables both know more,
    /// and answer for themselves (ProcessIdentity, RemoteProcessFacts).
    nonisolated func isAgent(_ pid: Int, names: Set<String>, recordedAt: Date?) -> Bool {
        isAlive(pid)
    }

    /// Nothing weaker than `isAgent` to offer, and `isAgent` already
    /// ignores the record time here.
    nonisolated func isNamedAgent(_ pid: Int, names: Set<String>) -> Bool { false }

    nonisolated func isCodexServer(_ pid: Int) -> Bool { false }
}

extension pid_t {
    /// `value` as a process id, or nil when it cannot be one. Discovery's
    /// pids come from tool state files and from a remote host's process
    /// table, so any Int may arrive, and the plain `pid_t(_:)` traps on one
    /// past 32 bits, which would take the whole app down on every poll. Zero
    /// and negatives are refused too: kill() reads them as a process group
    /// or every process, never as one pid.
    nonisolated init?(processID value: Int) {
        guard value > 0, let pid = pid_t(exactly: value) else { return nil }
        self = pid
    }
}

extension URL {
    /// A session's working directory, from the path its tool or its host
    /// gave. Said to be a directory rather than looked up:
    /// `URL(fileURLWithPath:)` asks the disk which it is, and a remote
    /// host's directory is not on this disk. /home is worse than missing,
    /// since macOS keeps it for an automounter that takes some 25 ms to
    /// find nothing there, so a Linux host's rows cost a second a poll for
    /// every forty.
    nonisolated static func workingDirectory(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true)
    }
}

/// This Mac's process table. Each method calls the code discovery called
/// before the protocol existed, unchanged, so a user with no remote hosts
/// runs exactly the same pgrep and lsof invocations, with the same flags,
/// as before.
struct LocalProcessFacts: ProcessFacts {
    nonisolated init() {}

    /// Signal 0 delivers nothing and only checks that the pid exists, which
    /// is how every liveness check here has always been made.
    nonisolated func isAlive(_ pid: Int) -> Bool {
        guard let pid = pid_t(processID: pid) else { return false }
        return kill(pid, 0) == 0
    }

    /// Name, owner and start time, not mere existence: see ProcessIdentity.
    nonisolated func isAgent(_ pid: Int, names: Set<String>, recordedAt: Date?) -> Bool {
        ProcessIdentity.isProcess(pid, names: names, recordedAt: recordedAt)
    }

    nonisolated func isNamedAgent(_ pid: Int, names: Set<String>) -> Bool {
        ProcessIdentity.isNamedProcess(pid, names: names)
    }

    nonisolated func isCodexServer(_ pid: Int) -> Bool {
        TerminalInput.Kernel.live.process(pid).map {
            $0.name == "codex" && TerminalInput.isServer($0) && $0.words.contains("app-server")
        } ?? false
    }

    nonisolated func directoryCounts(processNames: [String]) -> [String: Int] {
        ProcessLiveness.directoryCounts(processNames: processNames)
    }

    nonisolated func directoryCounts(processName: String, orCommandPattern: String) -> [String: Int] {
        ProcessLiveness.directoryCounts(processName: processName, orCommandPattern: orCommandPattern)
    }

    nonisolated func codexPidsBySessionSuffix(sessionsRoot: String) -> [String: Int]? {
        TerminalFocuser.codexPidsBySessionSuffix(sessionsRoot: sessionsRoot)
    }

    nonisolated func heldFiles(processName: String, inDirectory: String) -> [String: Int] {
        ProcessLiveness.openFiles(processName: processName, inDirectory: inDirectory)
    }

    nonisolated func cwd(pid: Int) -> String? {
        ProcessLiveness.cwd(pid: pid)
    }

    nonisolated func pid(processNames: [String], cwd: String) -> Int? {
        ProcessLiveness.pid(processNames: processNames, cwd: cwd)
    }
}

/// Where discovery looks and whom it asks. Monitors used to assume this
/// Mac's home directory and process table; taking them from a context
/// lets a remote host's mirrored state go through the very same parsers,
/// so there is one implementation of every tool's rules rather than two
/// that drift apart.
struct DiscoveryContext: Sendable {
    /// The home directory every tool's state hangs off.
    var home: URL
    var processes: any ProcessFacts
    /// A path written inside a state file (Kimi's sessionDir), to where it can be read.
    var locate: @Sendable (String) -> URL
    /// Codex rollouts whose session the caller has to know afterwards
    /// (CodexMonitor.knownSession), whether or not they make a row: the ones
    /// a host's snapshot left out. None on this Mac.
    var rolloutsLeftOut: [URL] = []
    /// Whether the caller's look at a host left something out at this path,
    /// relative to `home`: the file or directory itself, one above it, or,
    /// for a directory, something right in it. What is there is then older
    /// than the rest, or less than there was. Never on this Mac.
    var isLeftOut: @Sendable (String) -> Bool = { _ in false }
    /// When the home was looked at, by the clock of the machine it is on.
    /// That stamped what is in it, and a host's need not agree with this
    /// Mac's. Nil on this Mac.
    var hostNow: Date?
    /// Whether discovery should look up a pid for tools with no session to
    /// pid registry (Kimi, BearCode, OpenCode). That lookup costs a pgrep
    /// and an lsof per live session, and locally nothing reads `pid` from
    /// discovery: the answer path resolves its own. Paying it on every
    /// poll here would only slow the Mac down. A remote host's facts come
    /// from a table already in memory, and remote answering needs the pid.
    var resolvesPids: Bool = false
    /// Which of these sessions wait on an approval, by the word of the Codex
    /// server that runs them. A rollout does not say so of a prompt that a
    /// rule or the `untrusted` policy raises. Nil where nobody is asked: on
    /// this Mac only the app's own pass does, never one made for anything
    /// else, and a host's are asked by its monitor (RemoteHostMonitor).
    var codexSessionsWaiting: (@Sendable ([UUID]) -> Set<UUID>)?
    /// What this pass may spend on the home's databases, on what is read
    /// beside each to make sense of it, and on the Kimi family's files. A
    /// context is made for one pass over one home, and its copies share
    /// this, so a home with a thousand databases has no more to spend than a
    /// home with one.
    var budget = SQLiteSnapshot.Budget()
    /// What the same pass may spend on Claude Code's and Grok's files. Its
    /// own, so that transcripts, which can be long, never leave the readers
    /// above without time.
    var textBudget = SQLiteSnapshot.Budget()

    /// What the row of a live session says when a pass did not get to what
    /// it is doing. That it runs is known and nothing else is, so it must
    /// not read as ended, as asking or as quiet. Short, because a row gives
    /// it one line.
    nonisolated static let notLookedAt = "Not checked. Look at its terminal."

    nonisolated static func local() -> DiscoveryContext {
        DiscoveryContext(
            home: FileManager.default.homeDirectoryForCurrentUser,
            processes: LocalProcessFacts(),
            locate: { URL(fileURLWithPath: $0) },
            resolvesPids: false
        )
    }
}
