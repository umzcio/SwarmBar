import Foundation

/// Which remote Codex and Antigravity rows were built from state files the
/// snapshot that built them actually read.
///
/// A file the helper lists in `omitted` ("too large", "ships later", "cannot
/// read"), or one the mirror refuses as oversized, keeps whatever copy the
/// mirror already held, because "could not look" is not "nothing there". An
/// omitted directory keeps its whole subtree. Discovery then re-parses that
/// old copy and draws the same row, request included, while the session may
/// have moved on to another one. Codex's `y` and agy's walk name no request,
/// so an answer aimed by such a row approves whatever is on screen. Only a
/// row whose state files this snapshot shipped or listed as unchanged may
/// therefore be answered by keystroke, and the fresh-state wait counts only
/// such a snapshot (RemoteMonitorSupervisor.performAnswer).
///
/// The state files are the ones the request is read from: a Codex session's
/// rollout, and an Antigravity conversation's database and its WAL.
enum RemoteStateVouch {
    /// What one snapshot read, by remote path.
    struct Index: Sendable {
        /// Files shipped or listed unchanged, which the mirror also took.
        var listed: Set<String>
        /// Paths whose mirror copy, or subtree, is kept as it was: the
        /// helper's omissions and the records the mirror refused. With
        /// them, every open rollout the snapshot says nothing of.
        var omitted: Set<String>
    }

    /// With `mirror`, a record whose name it cannot hold counts as omitted
    /// too: apply skips it, so nothing this snapshot read stands behind it.
    /// So does one whose name this Mac folds onto another record's
    /// (RemoteMirror.collidingFiles).
    nonisolated static func index(_ snapshot: RemoteSnapshot, mirror: RemoteMirror? = nil) -> Index {
        var listed = Set<String>(), omitted = Set(snapshot.omitted.map(\.path))
        let colliding = mirror?.collidingFiles(in: snapshot) ?? []
        for record in snapshot.files {
            let unheld = mirror.map { mirror in mirror.local(record.path).map { !mirror.holds($0) } ?? true } ?? false
            if unheld || colliding.contains(record.path) || RemoteMirror.keepsOldCopy(of: record) {
                omitted.insert(record.path)
            } else {
                listed.insert(record.path)
            }
        }
        omitted.formUnion(openRollouts(in: snapshot).subtracting(listed))
        return Index(listed: listed, omitted: omitted)
    }

    /// The Codex rollouts a process has open, each in the home of the user
    /// running it.
    ///
    /// Codex stops writing a rollout exactly while its prompt waits, so a
    /// thread can be asking however long ago its file changed. A helper from
    /// before that was understood leaves such a rollout out by age and says
    /// nothing, and a row drawn without it offered Approve while the `y`
    /// answered a thread nobody had read. One that is open and not listed
    /// was not read, so it counts as omitted.
    ///
    /// Only the home owner's own Codex counts, so no other account can take
    /// Approve from a home by holding a file in it. Matched by the home's
    /// path as the snapshot spells it, which is how a row gets its pid
    /// (RemoteProcessFacts): a session whose process is found that way has
    /// its threads' rollouts under the same spelling.
    private nonisolated static func openRollouts(in snapshot: RemoteSnapshot) -> Set<String> {
        let owners = Dictionary(
            snapshot.homes.map { (directory($0.path, ".codex/sessions"), $0.user) },
            uniquingKeysWith: { first, _ in first })
        var open = Set<String>()
        for process in snapshot.processes where process.comm == "codex" {
            for path in process.open {
                // The owner by bytes, as the host tells accounts apart.
                guard let below = path.range(of: "/.codex/sessions/", options: .literal),
                      let owner = owners[String(path[..<below.upperBound])],
                      owner.utf8.elementsEqual(process.user.utf8), isRollout(name(of: path))
                else { continue }
                open.insert(path)
            }
        }
        return open
    }

    private nonisolated static func isRollout(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
    }

    private nonisolated static func name(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
    }

    /// The Codex rollouts of `home` that the snapshot left out, by remote
    /// path. Which session each belongs to is what `state` needs to be told,
    /// so a pass reads their heads (DiscoveryContext.rolloutsLeftOut).
    nonisolated static func rolloutsLeftOut(_ index: Index, home: String) -> [String] {
        let root = directory(home, ".codex/sessions")
        return index.omitted.filter { $0.hasPrefix(root) && isRollout(name(of: $0)) }
    }

    /// Whether the row discovery built for `localID` in `home` came from
    /// state files this snapshot read. `state` answers it for every row of a
    /// home at the cost of one.
    nonisolated static func vouches(
        _ index: Index, home: String, tool: AgentTool, localID: UUID,
        sessionOfRollout: (String) -> String? = { _ in nil }
    ) -> Bool {
        state(index, home: home, tool: tool, sessionOfRollout: sessionOfRollout).vouches(localID)
    }

    /// One tool's state files in one home, as a snapshot read them.
    ///
    /// A Codex row's Approve also rests on the session's other threads,
    /// the subagents that write their own rollouts and prompt in the same
    /// pane (CodexMonitor.otherThreadMayBeAsking). An old mirror copy of one
    /// may say it is quiet while it asks, so a rollout of a session that
    /// the snapshot did not read leaves its row unvouched. Which session an
    /// omitted rollout belongs to is read from its mirror copy's head by
    /// `sessionOfRollout` (remote path in, session_meta's session_id out);
    /// one it cannot name may be any row's, and counts for all of them.
    ///
    /// All of it is gone through once, for every row of the home. Each row
    /// used to go through every file of the host for itself, and to have the
    /// head of every rollout left out read for it. Whoever owns a home
    /// decides how many it has of both, and five hundred rows beside two
    /// thousand such rollouts kept a host's poll for half a minute.
    nonisolated static func state(
        _ index: Index, home: String, tool: AgentTool, sessionOfRollout: (String) -> String? = { _ in nil }
    ) -> HomeState {
        switch tool {
        case .codex:
            var state = HomeState(index, root: directory(home, ".codex/sessions")) { name in
                guard isRollout(name) else { return nil }
                return UUID(uuidString: String(name.dropLast(6).suffix(36))).map { .state(of: $0, primary: true) } ?? .other
            }
            for path in rolloutsLeftOut(index, home: home) where !state.unattributed {
                if let session = sessionOfRollout(path).flatMap(UUID.init(uuidString:)) {
                    state.sessionsLeftOut.insert(session)
                } else {
                    state.unattributed = true
                }
            }
            return state
        case .antigravity:
            return HomeState(index, root: directory(home, ".gemini/antigravity-cli/conversations")) { name in
                for (suffix, primary) in [(".db", true), (".db-wal", false)] where name.hasSuffix(suffix) {
                    return .state(of: StableID.uuid(for: String(name.dropLast(suffix.count))), primary: primary)
                }
                return nil
            }
        case .claudeCode, .kimiCode, .bearCode, .openCode, .grokBuild:
            // Its answer is bound to its request some other way.
            return HomeState()
        }
    }

    struct HomeState {
        /// What a file name under the tool's state directory is.
        fileprivate enum Role {
            /// One of a session's state files, by the local id of its row;
            /// `primary` is the one that must exist.
            case state(of: UUID, primary: Bool)
            /// A state file of no row there can be.
            case other
        }

        private let index: Index?
        private var files: [UUID: [(path: String, primary: Bool)]] = [:]
        /// The sessions that have a rollout left out.
        fileprivate var sessionsLeftOut = Set<UUID>()
        /// Something was left out that may be any row's.
        fileprivate var unattributed = false

        /// For a tool whose rows need no vouching.
        fileprivate nonisolated init() {
            index = nil
        }

        /// `root` ends in "/". `role` reads the last component of a path
        /// beneath it, and is nil for anything it cannot attribute.
        fileprivate nonisolated init(_ index: Index, root: String, role: (String) -> Role?) {
            self.index = index
            func add(_ path: String) {
                switch role(name(of: path)) {
                case .state(let id, let primary):
                    files[id, default: []].append((path, primary))
                case .other:
                    break
                case nil:
                    // An omitted directory beneath the root keeps a subtree
                    // nobody can attribute, which may hold an old copy of
                    // any session's file.
                    if index.omitted.contains(path) { unattributed = true }
                }
            }
            for path in index.listed where path.hasPrefix(root) { add(path) }
            for path in index.omitted where path.hasPrefix(root) && !index.listed.contains(path) { add(path) }
        }

        /// Whether the row of `localID` came from state files the snapshot
        /// read.
        nonisolated func vouches(_ localID: UUID) -> Bool {
            guard let index else { return true }
            // Exactly one, as CodexAnswerCheck.livePending requires: two
            // files claiming one session cannot say which is asking.
            guard !unattributed, !sessionsLeftOut.contains(localID),
                  let own = files[localID], own.count(where: \.primary) == 1
            else { return false }
            return own.allSatisfy { index.listed.contains($0.path) && !Self.isLeftOut($0.path, of: index) }
        }

        /// Whether `path`, or a directory it lies in, was left out.
        private nonisolated static func isLeftOut(_ path: String, of index: Index) -> Bool {
            if index.omitted.contains(path) { return true }
            var end = path.endIndex
            while let slash = path[..<end].lastIndex(of: "/") {
                // A directory may be named with a slash after it.
                if index.omitted.contains(String(path[..<slash])) || index.omitted.contains(String(path[...slash])) {
                    return true
                }
                end = slash
            }
            return false
        }
    }

    private nonisolated static func directory(_ home: String, _ relative: String) -> String {
        var base = home
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + relative + "/"
    }
}
