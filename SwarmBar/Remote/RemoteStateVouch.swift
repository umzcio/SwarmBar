import Foundation

/// Which remote Codex, Grok and Antigravity rows were built from state files
/// the snapshot that built them actually read.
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
/// rollout, an Antigravity conversation's database and its WAL, and all of
/// what a Grok prompt is told from (readsGrokPrompt).
enum RemoteStateVouch {
    /// What one snapshot read, by remote path.
    struct Index: Sendable {
        /// Files shipped or listed unchanged, which the mirror also took.
        var listed: Set<String>
        /// Paths whose mirror copy, or subtree, is kept as it was: the
        /// helper's omissions and the records the mirror refused.
        var omitted: Set<String>

        /// Whether the snapshot read the file at `path`, and left out no
        /// directory above it: that keeps a whole subtree as it was.
        nonisolated func reads(_ path: String) -> Bool {
            guard listed.contains(path), !omitted.contains(path) else { return false }
            let bytes = path.utf8
            return !bytes.indices.contains { slash in
                bytes[slash] == UInt8(ascii: "/")
                    && (omitted.contains(String(path[..<slash])) || omitted.contains(String(path[...slash])))
            }
        }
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
        return Index(listed: listed, omitted: omitted)
    }

    /// Whether the row discovery built for `localID` in `home` came from
    /// state files this snapshot read. Always true for a tool whose answer
    /// is bound to its request some other way.
    ///
    /// A Codex row's Approve also rests on the session's other threads,
    /// the subagents that write their own rollouts and prompt in the same
    /// pane (CodexMonitor.otherThreadMayBeAsking). An old mirror copy of one
    /// may say it is quiet while it asks, so a rollout of this session that
    /// the snapshot did not read leaves the row unvouched. Which session an
    /// omitted rollout belongs to is read from its mirror copy's head by
    /// `sessionOfRollout` (remote path in, session_meta's session_id out);
    /// one it cannot name may be this session's, and counts.
    nonisolated static func vouches(
        _ index: Index, home: String, tool: AgentTool, localID: UUID,
        sessionOfRollout: (String) -> String? = { _ in nil }
    ) -> Bool {
        switch tool {
        case .codex:
            let root = directory(home, ".codex/sessions")
            let suffix = "\(localID.uuidString.lowercased()).jsonl"
            func isRollout(_ name: String) -> Bool {
                name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
            }
            guard vouches(index, root: root, role: { name in
                guard isRollout(name) else { return nil }
                return name.lowercased().hasSuffix(suffix) ? .state(primary: true) : .other
            }) else { return false }
            return index.omitted.allSatisfy { path in
                let name = path.split(separator: "/").last.map(String.init) ?? ""
                guard path.hasPrefix(root), isRollout(name), !name.lowercased().hasSuffix(suffix)
                else { return true }
                guard let session = sessionOfRollout(path).flatMap(UUID.init(uuidString:)) else { return false }
                return session != localID
            }
        case .antigravity:
            let root = directory(home, ".gemini/antigravity-cli/conversations")
            return vouches(index, root: root) { name in
                let conversation: Substring, primary: Bool
                if name.hasSuffix(".db") {
                    (conversation, primary) = (name.dropLast(3), true)
                } else if name.hasSuffix(".db-wal") {
                    (conversation, primary) = (name.dropLast(7), false)
                } else {
                    return nil
                }
                return StableID.uuid(for: String(conversation)) == localID
                    ? .state(primary: primary) : .other
            }
        case .grokBuild:
            return grokSessions(index, home: home).contains(localID)
        case .claudeCode, .kimiCode, .bearCode, .openCode:
            return true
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
    /// active_sessions.json which process it is in: one process moves from
    /// session to session, and the keys go to whatever that one shows.
    nonisolated static func readsGrokPrompt(_ index: Index, home: String, directory: String) -> Bool {
        index.reads(Self.directory(home, ".grok") + "active_sessions.json")
            && ["summary.json", "events.jsonl", "updates.jsonl"].allSatisfy { index.reads(directory + "/" + $0) }
    }

    /// What a file name under a tool's state directory is to one session.
    private enum Role {
        /// One of its state files; `primary` is the one that must exist.
        case state(primary: Bool)
        /// Another session's state file.
        case other
    }

    /// `root` ends in "/". `role` reads the last component of a path
    /// beneath it, and is nil for anything it cannot attribute.
    private nonisolated static func vouches(
        _ index: Index, root: String, role: (String) -> Role?
    ) -> Bool {
        var primary: [String] = [], state: [String] = []
        for path in index.listed.union(index.omitted) where path.hasPrefix(root) {
            let name = path.split(separator: "/").last.map(String.init) ?? ""
            switch role(name) {
            case .state(let isPrimary):
                state.append(path)
                if isPrimary { primary.append(path) }
            case .other:
                continue
            case nil:
                // An omitted directory beneath the root keeps a subtree
                // nobody can attribute, which may hold an old copy of this
                // very session's file.
                if index.omitted.contains(path) { return false }
            }
        }
        // Exactly one, as CodexAnswerCheck.livePending requires: two files
        // claiming one session cannot say which is asking.
        guard primary.count == 1 else { return false }
        return state.allSatisfy(index.reads)
    }

    private nonisolated static func directory(_ home: String, _ relative: String) -> String {
        var base = home
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + relative + "/"
    }
}
