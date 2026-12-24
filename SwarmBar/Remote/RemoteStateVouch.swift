import Foundation

/// Which remote Codex, Grok and Antigravity rows were built from state files
/// the snapshot that built them actually read.
///
/// A file the helper lists in `omitted` ("too large", "ships later", "cannot
/// read"), or one the mirror refuses as oversized, keeps whatever copy the
/// mirror already held, because "could not look" is not "nothing there". An
/// omitted directory keeps its whole subtree. Discovery then re-parses that
/// old copy and draws the same row, request included, while the session may
/// have moved on to another one. What a file says is asked is what the screen
/// and Codex's server are then held to, and neither shows all there is about
/// a request. Only a row whose state files this snapshot shipped or listed as
/// unchanged may therefore be answered, and when an answer reads them again
/// it goes by such a snapshot only (RemoteMonitorSupervisor.performAnswer).
///
/// The state files are the ones the request is read from: a Codex session's
/// rollout, an Antigravity conversation's database and its WAL, and all of
/// what a Grok prompt is told from (readsGrokPrompt).
enum RemoteStateVouch {
    /// What one snapshot read, by remote path.
    struct Index: Sendable {
        /// Files shipped or listed unchanged, which the mirror also took.
        let listed: Set<String>
        /// Paths whose mirror copy, or subtree, is kept as it was: the
        /// helper's omissions and the records the mirror refused. With
        /// them, every open rollout the snapshot says nothing of.
        let omitted: Set<String>
        /// The directories with something in them that was left out.
        private let incomplete: Set<String>

        nonisolated init(listed: Set<String>, omitted: Set<String>) {
            self.listed = listed
            self.omitted = omitted
            incomplete = Set(omitted.compactMap { path in
                let name = path.utf8.last == UInt8(ascii: "/") ? path.dropLast() : path[...]
                return name.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(name[..<$0]) }
            })
        }

        /// Whether the snapshot read the file at `path`, and left out no
        /// directory above it: that keeps a whole subtree as it was.
        nonisolated func reads(_ path: String) -> Bool {
            listed.contains(path) && !isOmitted(path)
        }

        /// Whether the snapshot left something out at `path`: the file or
        /// directory there, one above it, or something right in it. What the
        /// mirror has there is then not what the host had.
        nonisolated func leavesOut(_ path: String) -> Bool {
            incomplete.contains(path) || isOmitted(path)
        }

        private nonisolated func isOmitted(_ path: String) -> Bool {
            let bytes = path.utf8
            return omitted.contains(path) || omitted.contains(path + "/") || bytes.indices.contains { slash in
                bytes[slash] == UInt8(ascii: "/")
                    && (omitted.contains(String(path[..<slash])) || omitted.contains(String(path[...slash])))
            }
        }
    }

    /// Index.leavesOut for a path relative to `home`.
    nonisolated static func leavesOut(_ index: Index, home: String, path: String) -> Bool {
        index.leavesOut(directory(home, path, end: ""))
    }

    /// With `mirror`, a record whose name it cannot hold counts as omitted
    /// too: apply skips it, so nothing this snapshot read stands behind it.
    /// So does one whose name this Mac folds onto another record's
    /// (RemoteMirror.collidingFiles), and one the mirror is still behind
    /// on, however plainly this snapshot lists it (RemoteMirror.behind). A
    /// home that is not read, because it shares its directory here with
    /// another, is omitted whole (RemoteMirror.sharedHomes).
    nonisolated static func index(_ snapshot: RemoteSnapshot, mirror: RemoteMirror? = nil) -> Index {
        var listed = Set<String>(), omitted = Set(snapshot.omitted.map(\.path))
        let colliding = mirror?.collidingFiles(in: snapshot) ?? []
        let behind = mirror?.behind ?? []
        if let mirror { omitted.formUnion(mirror.sharedHomes(in: snapshot)) }
        for record in snapshot.files {
            let unheld = mirror.map { mirror in mirror.local(record.path).map { !mirror.holds($0) } ?? true } ?? false
            if unheld || colliding.contains(record.path) || behind.contains(record.path)
                || RemoteMirror.keepsOldCopy(of: record) {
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
                guard let below = path.range(of: "/.codex/sessions/", options: .literal),
                      let owner = owners[String(path[..<below.upperBound])], process.isRun(by: owner),
                      isRollout(name(of: path))
                else { continue }
                open.insert(path)
            }
        }
        return open
    }

    private nonisolated static func isRollout(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
    }

    /// The thread a rollout is of, which its name ends in.
    private nonisolated static func thread(ofRollout name: String) -> UUID? {
        isRollout(name) ? UUID(uuidString: String(name.dropLast(6).suffix(36))) : nil
    }

    private nonisolated static func name(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path
    }

    /// The Codex rollouts of `home` that the snapshot left out, by remote
    /// path. Which session each belongs to is what `vouching` needs to be
    /// told, so a pass reads their heads (DiscoveryContext.rolloutsLeftOut).
    nonisolated static func rolloutsLeftOut(_ index: Index, home: String) -> [String] {
        let root = directory(home, ".codex/sessions")
        return index.omitted.filter { $0.hasPrefix(root) && isRollout(name(of: $0)) }
    }

    /// Whether the row discovery built for `localID` in `home` came from
    /// state files this snapshot read. `vouching` answers it for every row of
    /// a home at the cost of one.
    nonisolated static func vouches(
        _ index: Index, home: String, tool: AgentTool, localID: UUID,
        sessionOfRollout: (String) -> String? = { _ in nil }
    ) -> Bool {
        vouching(index, home: home, tool: tool, sessionOfRollout: sessionOfRollout)(localID)
    }

    /// Which rows of one tool in one home came from state files the snapshot
    /// read, as something to ask of each by its local id. Every row does for
    /// a tool whose answer is bound to its request some other way.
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
    /// The files are gone through once, for every row of the home. Each row
    /// used to go through every file of the host for itself, and to have the
    /// head of every rollout left out read for it. Whoever owns a home
    /// decides how many it has of both, and five hundred rows beside two
    /// thousand such rollouts kept a host's poll for half a minute. `isOut`
    /// says there is no time left for more, and then no row is vouched for.
    nonisolated static func vouching(
        _ index: Index, home: String, tool: AgentTool,
        sessionOfRollout: (String) -> String? = { _ in nil }, isOut: () -> Bool = { false }
    ) -> (UUID) -> Bool {
        switch tool {
        case .codex:
            let files = stateFiles(index, under: directory(home, ".codex/sessions"), isOut: isOut) { name in
                guard isRollout(name) else { return nil }
                return thread(ofRollout: name).map { .state(of: $0, primary: true) } ?? .other
            }
            guard let files else { return { _ in false } }
            var sessionsLeftOut = Set<UUID>()
            for path in rolloutsLeftOut(index, home: home) {
                guard !isOut(), let session = sessionOfRollout(path).flatMap(UUID.init(uuidString:))
                else { return { _ in false } }
                sessionsLeftOut.insert(session)
            }
            return { [sessionsLeftOut] in !sessionsLeftOut.contains($0) && isRead(files[$0], by: index) }
        case .antigravity:
            let root = directory(home, ".gemini/antigravity-cli/conversations")
            let files = stateFiles(index, under: root, isOut: isOut) { name in
                for (suffix, primary) in [(".db", true), (".db-wal", false)] where name.hasSuffix(suffix) {
                    return .state(of: StableID.uuid(for: String(name.dropLast(suffix.count))), primary: primary)
                }
                return nil
            }
            return { isRead(files?[$0], by: index) }
        case .grokBuild:
            let read = grokSessions(index, home: home)
            return { read.contains($0) }
        case .claudeCode, .kimiCode, .bearCode, .openCode:
            return { _ in true }
        }
    }

    /// The one file that says what the row `id` asks, by its path on the
    /// host, and how much of it the mirror has: a Codex session's rollout, or
    /// an Antigravity conversation's database. Nil unless the newest snapshot
    /// read everything behind the row (`vouching`). Never call it on the main
    /// actor (RemoteMirror.betweenSnapshots).
    nonisolated static func stateFile(
        ofRow id: UUID, tool: AgentTool, hostID: UUID, homes: [String], mirror: RemoteMirror
    ) -> (path: String, size: Int)? {
        let folder: String, localID: (String) -> UUID?
        switch tool {
        case .codex:
            folder = ".codex/sessions"
            localID = thread(ofRollout:)
        case .antigravity:
            folder = ".gemini/antigravity-cli/conversations"
            localID = { $0.hasSuffix(".db") ? StableID.uuid(for: String($0.dropLast(3))) : nil }
        default:
            return nil
        }
        return mirror.betweenSnapshots { read in
            for home in homes where mirror.home(home) != nil && mirror.processes(ofHome: home) != nil {
                let root = directory(home, folder)
                for path in read.listed where path.hasPrefix(root) {
                    guard let local = localID(name(of: path)),
                          RemoteIdentity.sessionID(hostID: hostID, home: home, localID: local) == id
                    else { continue }
                    guard vouches(
                              read, home: home, tool: tool, localID: local,
                              sessionOfRollout: { mirror.local($0).flatMap(CodexMonitor.knownSession(ofRollout:)) }),
                          let copy = mirror.local(path),
                          let size = (try? FileManager.default.attributesOfItem(atPath: copy.path))?[.size] as? Int
                    else { return nil }
                    return (path, size)
                }
            }
            return nil
        }
    }

    /// The Grok sessions of `home` that `vouches` holds for, by row id.
    /// Grok names a session's directory for it, and two of one name, under
    /// two projects, cannot say which is asking.
    ///
    /// All of a home's at once, because the home's owner decides both how
    /// many sessions there are and how many files to look for them among.
    nonisolated static func grokSessions(_ index: Index, home: String) -> Set<UUID> {
        let root = directory(home, ".grok/sessions")
        var directories: [UUID: [String]] = [:]
        for path in [index.listed, index.omitted].joined() where path.hasPrefix(root) {
            let below = path.dropFirst(root.count).split(separator: "/")
            guard below.count == 3, below[2] == "events.jsonl" else { continue }
            let name = String(below[1])
            directories[UUID(uuidString: name) ?? StableID.uuid(for: name), default: []]
                .append(root + below[0] + "/" + name)
        }
        return Set(directories.filter { _, found in
            found.count == 1 && readsGrokPrompt(index, home: home, directory: found[0])
        }.keys)
    }

    /// Whether the snapshot read every file that says what the Grok session
    /// in `directory`, its path on the host, is asking.
    ///
    /// Grok's record of an open prompt, in events.jsonl, names a tool and no
    /// call. Which call it is about is told from updates.jsonl, as the one
    /// of that tool not finished, and the keys are held to events.jsonl
    /// alone (GrokAnswerCheck.remoteBinding). So with new events beside
    /// older calls, the row showed the command before and Approve ran the
    /// next. summary.json says which session the directory is, and
    /// active_sessions.json which process it is in: one process holds several
    /// sessions, and the keys go to whatever that one shows.
    ///
    /// So a prompt also rests on the events of every session whose own could
    /// be in front of it, its subagents among them. Those are weighed where
    /// the request is read, here and at the press (GrokSessions), which takes
    /// what this snapshot left out (Index.leavesOut) for one that may be
    /// asking, and says so on the row.
    nonisolated static func readsGrokPrompt(_ index: Index, home: String, directory: String) -> Bool {
        index.reads(Self.directory(home, ".grok") + "active_sessions.json")
            && ["summary.json", "events.jsonl", "updates.jsonl"].allSatisfy { index.reads(directory + "/" + $0) }
    }

    /// What a file name under a tool's state directory is.
    private enum Role {
        /// One of a session's state files, by the local id of its row;
        /// `primary` is the one that must exist.
        case state(of: UUID, primary: Bool)
        /// A state file of no row there can be.
        case other
    }

    private typealias StateFile = (path: String, primary: Bool)

    /// The state files beneath `root`, which ends in "/", by the local id of
    /// the row each belongs to. `role` reads the last component of a path,
    /// and is nil for anything it cannot attribute. Nil when something left
    /// out may be any row's, or there was no time to look at all of them: an
    /// omitted directory keeps a subtree nobody can attribute, which may hold
    /// an old copy of any session's file.
    private nonisolated static func stateFiles(
        _ index: Index, under root: String, isOut: () -> Bool, role: (String) -> Role?
    ) -> [UUID: [StateFile]]? {
        var files: [UUID: [StateFile]] = [:]
        for (paths, leftOut) in [(index.listed, false), (index.omitted, true)] {
            for path in paths where path.hasPrefix(root) {
                guard !isOut() else { return nil }
                switch role(name(of: path)) {
                case .state(let id, let primary): files[id, default: []].append((path, primary))
                case .other: break
                case nil: if leftOut { return nil }
                }
            }
        }
        return files
    }

    /// Whether a row's state files are there and were all read. Exactly one
    /// primary, as CodexAnswerCheck.livePending requires: two files claiming
    /// one session cannot say which is asking.
    private nonisolated static func isRead(_ files: [StateFile]?, by index: Index) -> Bool {
        guard let files, files.count(where: \.primary) == 1 else { return false }
        return files.allSatisfy { index.reads($0.path) }
    }

    private nonisolated static func directory(_ home: String, _ relative: String, end: String = "/") -> String {
        var base = home
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + relative + end
    }
}
