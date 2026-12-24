import Foundation
import Synchronization

/// A remote host's sessions, found by running every local monitor's own
/// discovery against that host's mirror. Nothing here reads agent state
/// itself: the mirror holds the host's files at their own paths, the
/// process table answers the liveness questions, and the monitors do the
/// rest exactly as they do for this Mac.
enum RemoteDiscovery {
    struct Result: Sendable {
        /// Every tool, always, so a tool that vanished from the host clears
        /// its rows rather than leaving them behind.
        var sessions: [AgentTool: [AgentSession]]
        /// What discovery could not see: homes and session directories the
        /// mirror refused, and process records whose open files could not
        /// be read. Worth logging, because each can hide a running session.
        var warnings: [String]
        /// True when the host's ps failed, so no row could be confirmed
        /// alive.
        var processesFailed: Bool
        /// Tools whose rows this pass cannot vouch for. Callers must NOT
        /// sync an unverified tool: they keep its previous rows instead.
        /// Its sessions here may read as ended, or be missing outright,
        /// only because the evidence of liveness could not be read, and
        /// syncing them would turn "could not look" into "nothing there".
        ///
        /// A failed process list, or a home the mirror refuses, leaves
        /// every tool unverified. (Codex and Antigravity know a session is
        /// alive only from the files its process holds, so one of their
        /// processes with unreadable open files leaves that tool unread,
        /// but only in its own user's homes: see frozenTools.)
        var unverifiedTools: Set<AgentTool>
        /// The Codex, Grok and Antigravity rows, by their remote id, whose
        /// state files this snapshot shipped or listed unchanged
        /// (RemoteStateVouch). Any other row of theirs was drawn from a
        /// mirror copy nothing read this time, and takes no keystrokes.
        var vouched: Set<UUID> = []
        /// Each home's sessions, by tool, as this pass read them, so a home
        /// a later pass cannot look at can keep them (carryingFrozenHomes).
        var byHome: [String: [AgentTool: [AgentSession]]] = [:]
        /// Homes this pass did not look at: because the helper left their
        /// user's processes out over its budget, or because they share a
        /// directory in the mirror with another home, so that neither's
        /// state is only its own (RemoteMirror.sharedHomes). Callers keep
        /// their previous rows, through carryingFrozenHomes, and sync the
        /// rest.
        var frozenHomes: Set<String> = []
        /// Per home, the tools this pass did not look at there: Codex or
        /// Antigravity when a process of the home's user named after it
        /// holds open files the helper could not list, and OpenCode or one
        /// of the Kimi family when its state could not be read in full or
        /// costs more to read than one home may spend. Those tools keep
        /// that home's previous rows, through carryingFrozenHomes, and
        /// every other home and tool syncs, so one account's unreadable
        /// process freezes only its own rows.
        var frozenTools: [String: Set<AgentTool>] = [:]
        /// Per home this pass did look at, what of each tool's state there
        /// the host's stream has yet to show. What was read stands, and the
        /// earlier rows it may only have missed stand beside it, through
        /// carryingFrozenHomes.
        var unseen: [String: [AgentTool: RemoteUnseen]] = [:]
        /// The owner of the home each row this pass read came from, by the
        /// row's remote id: the user the snapshot's `homes` names for it,
        /// in the helper's exact spelling. Only such a row may take keys or
        /// a reply, and only into a process that user runs
        /// (RemoteMonitorSupervisor.paneTarget). A home whose owner cannot
        /// be named (RemoteHome.owner) puts none of its rows here.
        var owners: [UUID: String] = [:]
        /// Every home the snapshot listed, read or not. The record kept for
        /// frozen homes holds these and no others (carryingFrozenHomes).
        var listedHomes: Set<String> = []
        /// Per home, the sessions that a Codex server runs and that have
        /// stood still, by their own ids. Only that server can tell whether
        /// one waits on an approval that its rollout says nothing of.
        var codexStandingStill: [String: [UUID]] = [:]
    }

    /// `result`'s sessions with each frozen home's previous sessions carried
    /// in, and the per-home record to keep for the next pass. A frozen home
    /// was not looked at, so it keeps what it last read, not nothing; every
    /// other home is what this pass read. Carried rows are never in
    /// `vouched`, so they take no keystrokes.
    ///
    /// Of a home whose stream has yet to show all of it (Result.unseen),
    /// what this pass read stands. Beside it stand the earlier rows it may
    /// only have missed, and in a row it read from part of its files stands
    /// whatever only the others tell (RemoteUnseen). One that asks what was
    /// not read now, or goes by a process that was not, takes no keys either.
    ///
    /// A process is in one session at a time, for the tools that say which,
    /// and is one account's, for all of them. So a row that was not read, and
    /// goes by the process of one that was, is over: the person went on to
    /// another session there, or the number has gone to somebody else's
    /// agent. Left as it was, it would have kept the other from taking keys
    /// too, since two rows that go by one process cannot be told apart.
    ///
    /// No row stands for ever. A home can be left out for good, by its owner
    /// or for want of time, so a row that nobody has read in eight hours goes,
    /// whatever it says. `since` is what this gave of that the last time: for
    /// each row it carried, when it was first carried.
    ///
    /// A tool this pass could not vouch for keeps its earlier reading in
    /// the record too, so a home frozen later never carries in rows that
    /// were never synced. The record holds only homes this snapshot lists:
    /// the host decides which those are, and whether every tool is
    /// unverified, so a home it stopped naming is forgotten rather than
    /// kept for as long as the monitor runs.
    ///
    /// A home or tool not looked at with no earlier reading to keep (the
    /// monitor just started) keeps that tool's rows in `existing` (the
    /// store's, for this host) that name it as their home
    /// (AgentSession.remoteHome) and that nothing else accounts for, as
    /// they are, rather than syncing them away, up to what one pass may
    /// contribute (maxSessionsPerToolAndHome). They are not recorded as the
    /// home's reading, and like any carried row take no keystrokes. Rows of
    /// every other home, and rows that name no home, are synced as usual:
    /// keeping a whole tool's rows for the host let one account, by staying
    /// frozen, keep every other home's ended sessions forever, and grow the
    /// store by whatever fresh ids another home listed each pass.
    ///
    /// `read` is the owner of each row this pass read and its tools sync,
    /// by id (Result.owners): never a carried row, nor a row of a tool the
    /// pass could not vouch for, which keeps the one read before.
    nonisolated static func carryingFrozenHomes(
        _ result: Result, previous: [String: [AgentTool: [AgentSession]]],
        existing: [AgentSession] = [], since: [UUID: Date] = [:], now: Date = .now
    ) -> (sessions: [AgentTool: [AgentSession]], byHome: [String: [AgentTool: [AgentSession]]],
          read: [UUID: String], since: [UUID: Date]) {
        var carried: [UUID: Date] = [:]
        lazy var stored = Dictionary(grouping: existing, by: \.remoteHome)
        /// Whether a row nobody read this time stands once more.
        func stands(_ row: AgentSession) -> Bool {
            let first = since[row.id] ?? now
            guard now.timeIntervalSince(first) < maxCarried else { return false }
            carried[row.id] = first
            return true
        }
        var sessions = result.sessions
        var byHome: [String: [AgentTool: [AgentSession]]] = [:]
        var unknown: [String: Set<AgentTool>] = [:]
        var read: [UUID: String] = [:]
        var holders: [AgentTool: [pid_t: AgentSession]] = [:]
        for (tool, rows) in result.sessions where !result.unverifiedTools.contains(tool) {
            for row in rows {
                read[row.id] = result.owners[row.id]
                if let pid = row.pid { holders[tool, default: [:]][pid] = row }
            }
        }
        /// The rows that were read, with what was not here to be read put
        /// back in them.
        var completed: [UUID: AgentSession] = [:]
        for home in result.listedHomes.sorted() {
            var entry: [AgentTool: [AgentSession]]
            let notRead: Set<AgentTool>
            if result.frozenHomes.contains(home) {
                entry = previous[home] ?? [:]
                notRead = Set(AgentTool.allCases)
            } else {
                entry = result.byHome[home] ?? [:]
                notRead = result.frozenTools[home] ?? []
            }
            for tool in notRead {
                guard let kept = previous[home]?[tool]?.filter(stands) else {
                    unknown[home, default: []].insert(tool)
                    entry[tool] = nil
                    continue
                }
                entry[tool] = kept
                sessions[tool, default: []] += kept
            }
            for (tool, unseen) in result.unseen[home] ?? [:]
            where !notRead.contains(tool) && !result.unverifiedTools.contains(tool) {
                let found = entry[tool] ?? []
                let earlier = previous[home]?[tool] ?? (stored[home] ?? []).filter { $0.tool == tool }
                let (rows, unread) = unseen.kept(
                    of: earlier, beside: found, tool: tool, now: now, since: since, stands: stands)
                entry[tool] = rows
                for id in unread { read[id] = nil }
                let foundIDs = Set(found.map(\.id))
                for row in rows {
                    if foundIDs.contains(row.id) { completed[row.id] = row } else { sessions[tool, default: []].append(row) }
                }
            }
            for tool in result.unverifiedTools { entry[tool] = previous[home]?[tool]?.filter(stands) }
            if !entry.isEmpty { byHome[home] = entry }
        }
        if !unknown.isEmpty {
            let present = Set(sessions.values.joined().map(\.id))
            var left: [String: [AgentTool: [AgentSession]]] = [:]
            for row in existing where !present.contains(row.id) {
                guard let home = row.remoteHome, unknown[home]?.contains(row.tool) == true, stands(row)
                else { continue }
                left[home, default: [:]][row.tool, default: []].append(row)
            }
            for home in left.keys.sorted() {
                for (tool, rows) in left[home] ?? [:] {
                    sessions[tool, default: []] += capped(rows)
                }
            }
        }
        func settled(_ row: AgentSession) -> AgentSession {
            let row = completed[row.id] ?? row
            guard carried[row.id] != nil, let holder = row.pid.flatMap({ holders[row.tool]?[$0] }), holder.id != row.id,
                  RemoteMonitorSupervisor.pidFromOwnRecord(row.tool) || holder.remoteOwner != row.remoteOwner
            else { return row }
            return RemoteUnseen.over(row)
        }
        return (sessions.mapValues { $0.map(settled) }, byHome.mapValues { $0.mapValues { $0.map(settled) } }, read, carried)
    }

    /// How long a row stands that nobody can read: as long as discovery
    /// itself follows a session nothing happens in.
    nonisolated static let maxCarried = ClaudeCodeMonitor.discoveryWindow

    /// Which process name proves liveness for a tool through held files
    /// alone. A process of that name whose open files are unknown leaves
    /// the tool unread in its own user's homes (Result.frozenTools).
    private nonisolated static let heldFileTools: [String: AgentTool] = [
        "codex": .codex,
        "agy": .antigravity,
    ]

    nonisolated static func sessions(
        snapshot: RemoteSnapshot, mirror: RemoteMirror, hostID: UUID, hostName: String, now: Date
    ) -> [AgentTool: [AgentSession]] {
        discover(snapshot: snapshot, mirror: mirror, hostID: hostID, hostName: hostName, now: now)
            .sessions
    }

    /// Reads only the snapshot and the mirror and keeps no state of its
    /// own. The monitors it calls do update their shared tail caches, but
    /// each pass evicts only beneath the roots it scanned, so passes for
    /// this Mac and for every remote home run side by side without
    /// disturbing one another. Safe to run detached.
    ///
    /// Homes are read one after another, so every other home waits for what
    /// one costs. `budgetPerHome` makes each its own (DiscoveryContext.budget).
    ///
    /// `codexWaiting` is which sessions of `codexStandingStill` in an earlier
    /// pass over the same snapshot wait on an approval, by home.
    nonisolated static func discover(
        snapshot: RemoteSnapshot, mirror: RemoteMirror, hostID: UUID, hostName: String, now: Date,
        codexWaiting: [String: Set<UUID>] = [:],
        budgetPerHome: () -> SQLiteSnapshot.Budget = { SQLiteSnapshot.Budget() }
    ) -> Result {
        var warnings: [String] = []
        var unverified: Set<AgentTool> = []
        if snapshot.processesFailed {
            warnings.append("process list unavailable, so no remote session can be confirmed alive")
            unverified = Set(AgentTool.allCases)
        }
        var found = Dictionary(uniqueKeysWithValues: AgentTool.allCases.map { ($0, [AgentSession]()) })
        var vouched = Set<UUID>()
        var byHome: [String: [AgentTool: [AgentSession]]] = [:]
        var frozen = Set<String>()
        var frozenTools: [String: Set<AgentTool>] = [:]
        var unseen: [String: [AgentTool: RemoteUnseen]] = [:]
        var owners: [UUID: String] = [:]
        var standingStill: [String: [UUID]] = [:]
        // By their bytes, as RemoteProcessRecord.isRun compares names.
        let over = Set((snapshot.processesOver ?? []).map { Array($0.utf8) })
        let read = mirror.index(of: snapshot), leftOut = mirror.unseen(by: snapshot)
        let refused = RefusedPaths()
        let shared = mirror.sharedHomes(in: snapshot)
        if !shared.isEmpty {
            let names = snapshot.homes.map(\.path).filter(shared.contains).map { DisplayText.line($0) }
            warnings.append("homes \(names.prefix(maxNamedHomes).joined(separator: ", "))"
                + (names.count > maxNamedHomes ? " and \(names.count - maxNamedHomes) more" : "")
                + " share a directory on this Mac, so none of them is read and their sessions keep "
                + "their last reading")
        }

        for home in snapshot.homes {
            guard !shared.contains(home.path) else {
                frozen.insert(home.path)
                continue
            }
            // Its user's processes were left out over the helper's budget,
            // so liveness here was not looked at. Read without them, every
            // session would end; the home keeps its last reading instead,
            // and only this home, so one user cannot freeze the others.
            if over.contains(Array(home.user.utf8)) {
                warnings.append("processes of \(home.ownerLabel) were not listed, so sessions in "
                    + "\(DisplayText.line(home.path)) keep their last reading")
                frozen.insert(home.path)
                continue
            }
            guard let local = mirror.local(home.path) else {
                // Its sessions are not missing, only unreadable here, and any
                // tool could have had some. Syncing would delete them.
                warnings.append("skipped home \(DisplayText.line(home.path)): "
                    + "it cannot be mapped into the mirror")
                unverified = Set(AgentTool.allCases)
                continue
            }
            // One the mirror could not hold, and said so, is not looked at
            // (RemoteMirror.home).
            guard mirror.holds(local) else {
                frozen.insert(home.path)
                continue
            }
            // Only the home's own user's processes. A root process sharing
            // a working directory with a session under /home/u must not
            // mark that session alive or lend it a pid.
            let records = snapshot.processes.filter { $0.isRun(by: home.user) }
            let facts = RemoteProcessFacts(
                processes: records, failed: snapshot.processesFailed, mirror: mirror)
            warnings += facts.unreadablePids.map {
                "open files of pid \($0) unknown, so sessions it holds may read as ended"
            }
            // Only this home's tool is in doubt: the records are its own
            // user's, and a process can hold only that user's sessions.
            // Making the tool unverified for the whole host let any one
            // account freeze everyone's Codex and Antigravity rows.
            var unread = Set<AgentTool>()
            for record in records where record.openFailed && !snapshot.processesFailed {
                if let tool = heldFileTools[record.comm] { unread.insert(tool) }
            }
            if !unread.isEmpty { frozenTools[home.path] = unread }

            let asked = AskedSessions(), waiting = codexWaiting[home.path] ?? []
            let context = DiscoveryContext(
                home: local,
                processes: facts,
                // Kimi's index names its session directories by their path
                // on the host. One the mirror refuses, or one that is not
                // this home's own state but may be another account's, is
                // pointed at a path that is never a directory, so that
                // session is skipped rather than read from somewhere it
                // does not live, and the refusal is reported.
                locate: { path in
                    if let mapped = mirror.local(path, stateOf: local) { return mapped }
                    refused.add(path)
                    return URL(fileURLWithPath: "/dev/null")
                },
                rolloutsLeftOut: RemoteStateVouch.rolloutsLeftOut(read, home: home.path).compactMap(mirror.local),
                isLeftOut: { RemoteStateVouch.leavesOut(read, home: home.path, path: $0) },
                hostNow: Date(timeIntervalSince1970: snapshot.now),
                resolvesPids: true,
                codexSessionsWaiting: { sessions in
                    asked.note(sessions)
                    return waiting
                },
                budget: budgetPerHome(),
                textBudget: budgetPerHome())
            let discovered = discoverAll(now: now, context: context)
            if !asked.sessions.isEmpty { standingStill[home.path] = asked.sessions }
            for tool in AgentTool.allCases where discovered[tool] == nil {
                warnings.append("\(tool.rawValue) sessions in \(DisplayText.line(home.path)) keep their "
                    + "last reading: they could not be read in full within what one home may spend")
                frozenTools[home.path, default: []].insert(tool)
            }
            // What a reader left out it says itself, since what it hands
            // over is within every cap already.
            warnings += (context.budget.leftOut + context.textBudget.leftOut).map {
                "\($0) in \(DisplayText.line(home.path))"
            }
            for (tool, all) in discovered where !unread.contains(tool) {
                let sessions = capped(all)
                if sessions.count < all.count {
                    warnings.append("kept the newest \(sessions.count) of \(all.count) "
                        + "\(tool.rawValue) sessions in \(DisplayText.line(home.path))")
                }
                // What stands behind these rows, where it matters. On the
                // home's clock as well: it is told from every file of the
                // snapshot, and the home's owner decides how many rows and
                // files there are and how they are named. With names full of
                // combining marks this took half a minute. A row the clock
                // ran out on is not vouched for, and takes no keystrokes.
                let vouches = context.budget.timed {
                    RemoteMonitorSupervisor.needsVouch(tool) && !sessions.isEmpty
                        ? RemoteStateVouch.vouching(
                            read, home: home.path, tool: tool,
                            sessionOfRollout: { mirror.local($0).flatMap(CodexMonitor.knownSession(ofRollout:)) },
                            isOut: { context.budget.isSpent }) : { _ in false }
                }
                // Rekeyed per home, because the same local id can sit in
                // two homes and must still give two rows.
                let rekeyed = sessions.map {
                    let id = RemoteIdentity.sessionID(hostID: hostID, home: home.path, localID: $0.id)
                    let localID = $0.id
                    if context.budget.timed({ !context.budget.isSpent && vouches(localID) }) { vouched.insert(id) }
                    if home.owner != nil { owners[id] = home.user }
                    // Whose session this is goes on the row itself, so the
                    // popover can say so (RemoteRowLabel) and a home not
                    // looked at later keeps only its own rows.
                    var row = $0.withID(id, host: hostName)
                    row.remoteHome = home.path
                    row.remoteOwner = home.ownerLabel
                    keepShort(&row)
                    return row
                }
                found[tool, default: []] += rekeyed
                byHome[home.path, default: [:]][tool, default: []] += rekeyed
            }
            if let paths = leftOut[home.path] {
                unseen[home.path] = context.budget.timed {
                    RemoteUnseen.byTool(
                        paths, of: home.path, at: local, processes: facts, isOut: { context.budget.isSpent }
                    ) {
                        RemoteIdentity.sessionID(hostID: hostID, home: home.path, localID: $0)
                    }
                }
            }
        }
        warnings += refused.paths.prefix(maxNamedDirectories).map {
            "skipped session directory \(DisplayText.line($0)): it is not its own home's state"
        }
        if refused.paths.count > maxNamedDirectories {
            warnings.append("skipped \(refused.paths.count - maxNamedDirectories) more session directories "
                + "that are not their own home's state")
        }

        return Result(
            sessions: found, warnings: warnings,
            processesFailed: snapshot.processesFailed, unverifiedTools: unverified,
            vouched: vouched, byHome: byHome, frozenHomes: frozen, frozenTools: frozenTools,
            unseen: unseen, owners: owners, listedHomes: Set(snapshot.homes.map(\.path)),
            codexStandingStill: standingStill)
    }

    /// How many refused session directories, and how many homes that share
    /// a directory, one pass names in its warnings. An account's own index
    /// can name tens of thousands; the rest are counted.
    nonisolated static let maxNamedDirectories = 16
    nonisolated static let maxNamedHomes = 8

    /// The most rows one tool may contribute from one home. A home's state
    /// directories are its user's to fill, and every row found goes into
    /// the store and the popover, so without a ceiling a hostile account
    /// decides how large both grow. Far past any honest discovery window.
    nonisolated static let maxSessionsPerToolAndHome = 500

    /// Cuts what a session's own files say of it down to what the store can
    /// look up on the main actor. At every poll it compares the id of each
    /// question with those of the last ones announced, and tells the newest
    /// finished session of each folder by the folder, and Swift takes two
    /// seconds to compare a quarter of a megabyte of combining marks with
    /// anything (RemoteProcessRecord). Any account on a host can write that.
    ///
    /// An id too long to be one gives way to its hash, which is as good for
    /// telling questions apart. A folder that no file system could name is
    /// none.
    private nonisolated static func keepShort(_ row: inout AgentSession) {
        if let id = row.attentionEventID, id.utf8.count > 128 {
            row.attentionEventID = StableID.uuid(for: id).uuidString
        }
        if let folder = row.projectPath?.path.utf8,
           folder.count > BoundedRead.maxPathBytes
            || folder.split(separator: UInt8(ascii: "/")).contains(where: { $0.count > 3 * Int(NAME_MAX) }) {
            row.projectPath = nil
        }
    }

    /// The newest `limit` sessions, by last activity.
    nonisolated static func capped(
        _ sessions: [AgentSession], limit: Int = maxSessionsPerToolAndHome
    ) -> [AgentSession] {
        guard sessions.count > limit else { return sessions }
        return Array(sessions.sorted { $0.lastActivityAt > $1.lastActivityAt }.prefix(limit))
    }

    /// Every tool's sessions under one home. A tool left out was not
    /// looked at, which is not the same as having none.
    private nonisolated static func discoverAll(
        now: Date, context: DiscoveryContext
    ) -> [AgentTool: [AgentSession]] {
        var found: [AgentTool: [AgentSession]] = [
            .codex: CodexMonitor.discover(now: now, context: context),
            .antigravity: AntigravityMonitor.discover(now: now, context: context),
        ]
        // Grok first: a prompt of its is only ever found in its files, and
        // Claude Code's arrive through its hooks.
        found[.grokBuild] = GrokBuildMonitor.read(now: now, context: context)
        found[.claudeCode] = ClaudeCodeMonitor.read(now: now, context: context)
        // After Antigravity, which they share the home's budget with. An
        // Antigravity prompt is only ever found in its database, where
        // theirs arrive through their hooks and OpenCode's plugin.
        found[.kimiCode] = KimiMonitor.discover(now: now, context: context, tool: .kimiCode)
        found[.bearCode] = KimiMonitor.discover(now: now, context: context, tool: .bearCode)
        found[.openCode] = OpenCodeMonitor.discover(now: now, context: context)
        return found
    }

    /// The sessions a pass asked about, collected the same way.
    private final class AskedSessions: Sendable {
        private let storage = Mutex<[UUID]>([])

        nonisolated func note(_ sessions: [UUID]) {
            storage.withLock { $0 += sessions }
        }

        nonisolated var sessions: [UUID] {
            storage.withLock { $0 }
        }
    }

    /// Paths `locate` refused, collected from inside a `@Sendable` closure.
    private final class RefusedPaths: Sendable {
        private let storage = Mutex<[String]>([])

        nonisolated func add(_ path: String) {
            storage.withLock { $0.append(path) }
        }

        nonisolated var paths: [String] {
            storage.withLock { $0 }
        }
    }
}
