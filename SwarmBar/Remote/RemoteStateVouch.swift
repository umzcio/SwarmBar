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
                guard let below = path.range(of: "/.codex/sessions/", options: .literal),
                      owners[String(path[..<below.upperBound])] == process.user,
                      isRollout(path.split(separator: "/").last.map(String.init) ?? "")
                else { continue }
                open.insert(path)
            }
        }
        return open
    }

    private nonisolated static func isRollout(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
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
        case .claudeCode, .kimiCode, .bearCode, .openCode, .grokBuild:
            return true
        }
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
        return state.allSatisfy { path in
            index.listed.contains(path) && !index.omitted.contains { kept in
                path == kept || path.hasPrefix(kept.hasSuffix("/") ? kept : kept + "/")
            }
        }
    }

    private nonisolated static func directory(_ home: String, _ relative: String) -> String {
        var base = home
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + relative + "/"
    }
}
