import Foundation

/// What of one tool's state in one home a host's stream has not shown yet.
///
/// A helper that has just started ships every file anew, into a mirror that
/// has just been emptied. What it leaves out of a snapshot then, a home it
/// ran out of time for or a file that ships later, is in no older copy
/// either, as it would be later on the same stream (RemoteStateVouch). Read
/// as it stands, that is a home whose sessions have all ended: their rows
/// went, and came back a poll or two later with a second alert for a
/// question that had been up all along. A connection that breaks is enough,
/// where a home has more to ship than fits in one snapshot.
///
/// So a pass says what was not there to be read, and the rows that may have
/// cost keep their last reading (RemoteDiscovery.carryingFrozenHomes). It
/// says no more than that: a home can be left out for good, or one file of
/// it, and everything else in it still has to come and go as it is read.
///
/// How much that is, the host cannot say. A helper that stops part way
/// through a home names the home, and has shipped some of it. So a session
/// is judged by which of its own files are here: what only the others tell
/// stands as it was last read, and nothing else does.
struct RemoteUnseen: Sendable {
    /// What a row says that only one of its session's files tells.
    struct Told: OptionSet, Sendable {
        let rawValue: Int
        /// That it waits at a prompt: Grok's events, Antigravity's database.
        static let prompt = Told(rawValue: 1)
        /// All else it is at, a question that ends a turn among it: Grok's
        /// updates, Antigravity's transcript, the wire log of the Kimi family
        /// and OpenCode's database.
        static let turn = Told(rawValue: 2)
        /// Which process has it: Grok's list of the open ones, and the record
        /// that each process of Claude Code keeps.
        static let process = Told(rawValue: 4)
        /// What has come of a prompt or a turn since: the log beside a
        /// database that is here, which without its newest pages is an older
        /// one and may ask what was answered long ago.
        static let log = Told(rawValue: 8)

        /// What of these a tool has in a file of its own. All else that a row
        /// of Claude Code or Codex says is in the one that makes the row, and
        /// the process table says who has the sessions of the rest.
        nonisolated static func all(of tool: AgentTool) -> Told {
            switch tool {
            case .claudeCode: .process
            case .codex: []
            case .kimiCode, .bearCode, .openCode: .turn
            case .grokBuild: [.prompt, .turn, .process]
            case .antigravity: [.prompt, .turn]
            }
        }
    }

    /// The sessions with files of their own among it, by the ids of their
    /// rows, and whether any other session may be one of them.
    var sessions: Set<UUID> = []
    var mayHideRows = false
    /// What is not here to be told, of every session and of each.
    var untold: Told = []
    var untoldOf: [UUID: Told] = [:]
    /// When what is here of an Antigravity session without its transcript was
    /// last written.
    var written: [UUID: Date] = [:]
    /// The processes whose record is here, for the tool that keeps one each.
    var recorded: Set<Int> = []
    /// The sessions that a process has open, where that is known of all: from
    /// the files the processes hold, or from Grok's list.
    var open: Set<UUID>?
    /// How long a question that was up is taken to be though its session has
    /// done something since, by the files that are here. That may have been
    /// the answer, or a note the tool made for itself, and the file that says
    /// which is not here. Longer than the helper takes to ship all that one
    /// home may have here, at twenty megabytes a poll: what has not come by
    /// then may never.
    var doubt: TimeInterval = 10 * 60
    /// What the home's owner has running, by the same snapshot.
    let processes: RemoteProcessFacts

    /// The part of a home that `path`, beneath it, is or is in: the folder at
    /// its top that some tool keeps its state in, the same one for all of
    /// Claude Code's. Empty for the home itself, and nil for what is no
    /// tool's and can hide no row. By its bytes, since the host names it.
    nonisolated static func part(at path: some Collection<UInt8>) -> String? {
        let name = Array(path.prefix { $0 != UInt8(ascii: "/") })
        if name.starts(with: ".claude".utf8) { return ".claude" }
        return ["", ".codex", ".kimi-code", ".bearcode", ".local", ".grok", ".gemini"].first { name.elementsEqual($0.utf8) }
    }

    /// What the paths `left` out of `home` are to each tool that keeps its
    /// state there, by the layout the tools give it (SPECS in
    /// swarmbar-helper.py), and what the mirror has of it, whose copy of the
    /// home is at `mirrored`. `rowID` is the id of the row of a session, by
    /// the tool's own. With `isOut`, no time is left to tell one path or
    /// session from another, and it may be any of them.
    nonisolated static func byTool(
        _ left: [String], of home: String, at mirrored: URL, processes: RemoteProcessFacts,
        isOut: () -> Bool = { false }, rowID: (UUID) -> UUID
    ) -> [AgentTool: RemoteUnseen] {
        var found: [AgentTool: RemoteUnseen] = [:]
        func note(_ tool: AgentTool, hides: Bool = false, session: UUID? = nil, untold: Told = []) {
            var unseen = found[tool] ?? RemoteUnseen(processes: processes)
            unseen.mayHideRows = unseen.mayHideRows || hides
            unseen.untold.formUnion(untold)
            if let session { unseen.sessions.insert(rowID(session)) }
            found[tool] = unseen
        }
        let above = home.utf8.split(separator: UInt8(ascii: "/")).count
        for path in left {
            guard !isOut() else { break }
            let names = path.utf8.split(separator: UInt8(ascii: "/")).dropFirst(above).prefix(4)
                .map { String(decoding: $0, as: UTF8.self) }
            func name(_ place: Int) -> String? { place < names.count ? names[place] : nil }
            switch part(at: (name(0) ?? "").utf8) {
            case "":
                for tool in AgentTool.allCases { note(tool, hides: true, untold: tool == .claudeCode ? .process : []) }
            case ".claude":
                // <root>/projects/<project>/<session>.jsonl, and which
                // process has which session in <root>/sessions.
                switch (name(1), name(3)) {
                case ("projects", let file?):
                    if file.hasSuffix(".jsonl"), let id = UUID(uuidString: String(file.dropLast(6))) {
                        note(.claudeCode, session: id)
                    }
                case ("projects", nil): note(.claudeCode, hides: true)
                case ("sessions", _): note(.claudeCode, untold: .process)
                case (nil, _): note(.claudeCode, hides: true, untold: .process)
                default: break
                }
            case ".codex":
                // Whose a rollout is stands in its first line, which is not
                // here.
                note(.codex, hides: true)
            case let folder? where [".kimi-code", ".bearcode"].contains(folder):
                // sessions/<project>/<session>/... and the index of them.
                let session = name(1) == "sessions" ? name(3).map(StableID.uuid(for:)) : nil
                note(folder == ".bearcode" ? .bearCode : .kimiCode, hides: session == nil, session: session)
            case ".local":
                note(.openCode, hides: true)
            case ".grok":
                // sessions/<project>/<session>/..., and the list of open ones.
                let session = name(1) == "sessions" ? name(3).map(grokID) : nil
                note(.grokBuild, hides: session == nil && name(1) != "active_sessions.json", session: session)
            case ".gemini":
                // antigravity-cli/conversations/<session>.db and its log,
                // and antigravity-cli/brain/<session>/... with a transcript.
                let session: String? = switch name(2) {
                case "brain": name(3)
                case "conversations": name(3)?.components(separatedBy: ".db").first
                default: nil
                }
                note(.antigravity, hides: session == nil, session: session.map(StableID.uuid(for:)))
            default:
                break
            }
        }
        for tool in found.keys { found[tool]?.look(at: mirrored, for: tool, isOut: isOut, rowID: rowID) }
        guard isOut() else { return found }
        // It may all be here, and then what is newer is the answer.
        return Dictionary(uniqueKeysWithValues: AgentTool.allCases.map {
            ($0, RemoteUnseen(mayHideRows: true, untold: .all(of: $0), doubt: 0, processes: processes))
        })
    }

    private nonisolated static func grokID(_ session: String) -> UUID {
        UUID(uuidString: session) ?? StableID.uuid(for: session)
    }

    /// Notes what the mirror has of the tool's state in the home it keeps at
    /// `home`. Something of it was left out, so a file that is not here may
    /// have been, and what that would tell is open.
    private nonisolated mutating func look(
        at home: URL, for tool: AgentTool, isOut: () -> Bool, rowID: (UUID) -> UUID
    ) {
        func isHere(_ path: String) -> Bool {
            var info = stat()
            return lstat(home.path + "/" + path, &info) == 0
        }
        func names(in folder: String) -> [String] {
            (try? RemoteMirror.names(in: home.path + "/" + folder)) ?? []
        }
        /// What is untold for want of the database that tells `told`, or of
        /// the log that its 19th byte says it keeps its newest pages in.
        func missing(_ told: Told, from database: String) -> Told {
            guard isHere(database) else { return told }
            guard !isHere(database + "-wal") else { return [] }
            let file = FileHandle(forReadingAtPath: home.path + "/" + database)
            defer { try? file?.close() }
            let head = (try? file?.read(upToCount: 19)) ?? Data()
            return head.count == 19 && head.last == 2 ? told.union(.log) : []
        }
        /// Of every session with a directory of its own beneath `folder`, by
        /// its name, what those of `files` that are not here would tell.
        func lookThrough(_ folder: String, _ files: [(name: String, tells: Told)], id: (String) -> UUID) {
            for project in names(in: folder) {
                for session in names(in: folder + "/" + project) {
                    guard !isOut() else { return }
                    for file in files where !isHere("\(folder)/\(project)/\(session)/\(file.name)") {
                        untoldOf[rowID(id(session)), default: []].formUnion(file.tells)
                    }
                }
            }
        }
        switch tool {
        case .claudeCode:
            for folder in untold.contains(.process) ? names(in: "") : [] where folder.hasPrefix(".claude") {
                recorded.formUnion(names(in: folder + "/sessions").compactMap { Int($0.prefix { $0 != "." }) })
            }
        case .codex:
            open = processes.codexPidsBySessionSuffix(sessionsRoot: home.path + "/.codex/sessions").map { held in
                Set(held.keys.compactMap { UUID(uuidString: String($0.prefix(36))).map(rowID) })
            }
        case .kimiCode, .bearCode:
            lookThrough((tool == .bearCode ? ".bearcode" : ".kimi-code") + "/sessions", [("agents/main/wire.jsonl", .turn)]) {
                StableID.uuid(for: $0)
            }
        case .openCode:
            // One database holds every session there is.
            untold = missing(.turn, from: ".local/share/opencode/opencode.db")
            mayHideRows = !untold.isEmpty
        case .grokBuild:
            // Of a session that is not on Grok's list nothing else is looked at.
            untold = isHere(".grok/active_sessions.json") ? [] : .all(of: tool)
            if untold.isEmpty {
                open = Set(GrokBuildMonitor.activeSessionIDs(
                    root: GrokBuildMonitor.defaultRoot(home: home),
                    isLive: { processes.isAgent($0, names: ProcessIdentity.grokNames, recordedAt: $1) },
                    isNamed: { processes.isNamedAgent($0, names: ProcessIdentity.grokNames) }
                ).map { rowID(Self.grokID($0)) })
            }
            lookThrough(".grok/sessions", [("events.jsonl", .prompt), ("updates.jsonl", .turn)], id: Self.grokID)
        case .antigravity:
            let agy = AntigravityReader.defaultHome(userHome: home), folder = ".gemini/antigravity-cli/"
            let live = AntigravityReader.liveConversations(home: agy, processes: processes)
            open = Set(live.keys.map { rowID(StableID.uuid(for: $0)) })
            for id in live.keys {
                guard !isOut() else { return }
                let row = rowID(StableID.uuid(for: id))
                untoldOf[row] = missing(.prompt, from: folder + "conversations/\(id).db")
                if !isHere(folder + "brain/\(id)/.system_generated/logs/transcript.jsonl") {
                    untoldOf[row, default: []].insert(.turn)
                    written[row] = AntigravityReader.lastTouched(home: agy, conversationID: id)
                }
            }
        }
    }

    /// The rows of `tool` in the home: `found`, those a pass read now, with
    /// what of each was not here to be read put back from `earlier`, the rows
    /// as last read, and beside them the ones of those it may only have
    /// missed. Not one quiet for as long as discovery follows any, which
    /// would not have been found in any case.
    ///
    /// `unread` are the ids of the rows that ask something, or go by a
    /// process, that was not read now, and so take no answer and no reply.
    /// `since` is when each row was first kept, in any part, and `stands`
    /// whether one may be once more.
    nonisolated func kept(
        of earlier: [AgentSession], beside found: [AgentSession], tool: AgentTool, now: Date,
        since: [UUID: Date] = [:], stands: (AgentSession) -> Bool
    ) -> (rows: [AgentSession], unread: Set<UUID>) {
        let isGone = processes.hasEnded(tool)
        /// Whether its process went, or went on to another session.
        func isOver(_ row: AgentSession) -> Bool {
            row.processAlive && open.map { !$0.contains(row.id) } ?? isGone(row)
        }
        let last = Dictionary(earlier.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var unread = Set<UUID>()
        let rows = found.map { row in
            var whole = completed(
                row, by: last[row.id].flatMap { isOver($0) ? nil : $0 }, now: now, since: since[row.id] ?? now)
            // Its time alone is not worth counting.
            let isKept = whole.status != row.status || whole.processAlive != row.processAlive || whole.pid != row.pid
            if isKept, !stands(whole) { whole = completed(row, by: nil, now: now, since: now) }
            if whole.status.needsAttention && whole.status != row.status || whole.processAlive != row.processAlive
                || whole.pid != row.pid {
                unread.insert(row.id)
            }
            return whole
        }
        let read = Set(found.map(\.id))
        let missed = earlier.filter {
            !read.contains($0.id) && (mayHideRows || sessions.contains($0.id))
                && now.timeIntervalSince($0.lastActivityAt) < ClaudeCodeMonitor.discoveryWindow
        }.map { row in
            if isOver(row) { return Self.over(row) }
            var row = Self.aged(row, now: now)
            // Open all the same, in a process that is not the one it was.
            if isGone(row) { row.pid = nil }
            return row
        }
        let room = max(0, RemoteDiscovery.maxSessionsPerToolAndHome - found.count)
        let beside = RemoteDiscovery.capped(missed, limit: room).filter(stands)
        return (processes.capLive(rows + beside, of: tool), unread.union(beside.map(\.id)))
    }

    /// `found`, with what `earlier` says of the session wherever only a file
    /// that is not here could say otherwise. Without that file a Grok session
    /// reads as at work while its prompt waits, or as over. One that asks
    /// something stands: that much was there to be read.
    private nonisolated func completed(
        _ found: AgentSession, by earlier: AgentSession?, now: Date, since: Date
    ) -> AgentSession {
        let untold = untold.union(untoldOf[found.id] ?? [])
        guard !untold.isEmpty else { return found }
        var row = found
        // An old database is not to be believed for being the last there is,
        // neither that a call of its asks something nor that one is running.
        let isOld = switch found.status {
        case _ where !untold.contains(.log): false
        case _ where found.tool == .openCode: found.processAlive
        case .runningTool: true
        default: Self.isAskedInDatabase(found)
        }
        if isOld { row.status = .working(activity: DiscoveryContext.notLookedAt) }
        // The transcript says when an Antigravity session last did anything.
        // Without it the row has the time of the last prompt, or of a file,
        // or of this look, and none is when its database was asked what that
        // says. So the same question keeps its time, and any other gets the
        // latest there is: it would be announced again with a later one.
        let isUndated = found.tool == .antigravity && untold.contains(.turn)
        if isUndated, row.status.needsAttention {
            row.lastActivityAt = row.status == earlier?.status
                ? earlier?.lastActivityAt ?? now : max(now, written[found.id] ?? now)
        }
        guard let earlier else { return row }
        if untold.contains(.process), !found.processAlive, earlier.processAlive,
           earlier.pid.map({ recorded.contains(Int($0)) }) != true {
            (row.processAlive, row.pid) = (true, earlier.pid)
        }
        // Of those three a prompt is something the person did, and leaves
        // nothing that was asked before it in doubt. Its time is exact, where
        // a transcript's are of whole seconds.
        let isPrompt = isUndated && found.lastActivityAt != now && found.lastActivityAt != written[found.id]
        let isNewer = found.lastActivityAt > earlier.lastActivityAt + (isUndated ? 1 : 0) && (isPrompt || !isUndated)
        if isNewer, isPrompt || !earlier.status.needsAttention || now.timeIntervalSince(since) >= doubt { return row }
        // All that OpenCode says is in its one database.
        if found.tool == .openCode { return Self.aged(earlier, now: now) }

        guard earlier.processAlive, row.processAlive else { return row }
        let part: Told = switch earlier.status {
        case .waitingApproval: .prompt
        case .waitingInput: Self.isAskedInDatabase(earlier) ? .prompt : .turn
        case .working, .runningTool, .idle, .done: .turn
        }
        let isTold = switch row.status {
        case .waitingApproval, .waitingInput: true
        // With no transcript here, the database that is says so.
        case .runningTool: !untold.contains(part) || !untold.contains(.prompt)
        // In place of an old database's word, the transcript has what it had
        // while nothing in it is newer.
        case .working, .idle, .done: !untold.contains(part) && (isNewer || !isOld)
        }
        guard !isTold, !Self.isStale(earlier, now: now) else { return row }
        (row.status, row.attentionEventID) = (earlier.status, earlier.attentionEventID)
        row.lastActivityAt = earlier.lastActivityAt
        return row
    }

    /// Whether an Antigravity session asks this in a call, which only its
    /// database has. One can also ask as a turn ends, and then the step it
    /// asked in goes with the question (AntigravityTranscript.questionID).
    private nonisolated static func isAskedInDatabase(_ row: AgentSession) -> Bool {
        row.tool == .antigravity && row.status.needsAttention && row.attentionEventID == nil
    }

    /// Whether the tool's own reader would have let go of what `row` says by
    /// now, had it been read with nothing more in it. Most take a session
    /// that has been quiet for half an hour for one that asks nothing and is
    /// at nothing.
    private nonisolated static func isStale(_ row: AgentSession, now: Date) -> Bool {
        let patience: TimeInterval = switch row.tool {
        case .claudeCode: ClaudeSessionParser.staleAfter
        case .codex: CodexSessionParser.staleAfter
        case .kimiCode, .bearCode: KimiMonitor.staleAfter
        case .openCode: OpenCodeReader.waitingAfter
        case .grokBuild, .antigravity: .infinity
        }
        return switch row.status {
        case .working, .runningTool, .waitingInput: now.timeIntervalSince(row.lastActivityAt) > patience
        case .waitingApproval, .idle, .done: false
        }
    }

    /// `row` as that reader would have it by now.
    private nonisolated static func aged(_ row: AgentSession, now: Date) -> AgentSession {
        var row = row
        if isStale(row, now: now) { row.status = .idle }
        return row
    }

    /// `row` once no process has its session any more. It is over then,
    /// whatever it was doing, and there is no more to wait for.
    nonisolated static func over(_ row: AgentSession) -> AgentSession {
        var row = row
        if row.status.isActive || row.status.needsAttention { row.status = .idle }
        row.processAlive = false
        row.pid = nil
        return row
    }
}
