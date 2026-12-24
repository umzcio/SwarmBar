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
struct RemoteUnseen: Sendable {
    /// What a row says that only some of its session's files can tell.
    struct Told: OptionSet, Sendable {
        let rawValue: Int
        static let approval = Told(rawValue: 1), question = Told(rawValue: 2)
    }

    /// The sessions whose own files some of it was, by the ids of their rows,
    /// and what those files tell of each. None where only their being there
    /// makes the row.
    var rows: [UUID: Told] = [:]
    /// Whether any other session may be among them as well.
    var mayHideRows = false
    /// Whether something was that every row of the tool is told from: the
    /// file that says which process has which session, or OpenCode's
    /// database.
    var isShared = false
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
    /// swarmbar-helper.py). `rowID` is the id of the row of a session, by
    /// the tool's own. With `isOut`, no time is left to tell one path from
    /// another, and they may be anybody's.
    nonisolated static func byTool(
        _ left: [String], of home: String, processes: RemoteProcessFacts,
        isOut: () -> Bool = { false }, rowID: (UUID) -> UUID
    ) -> [AgentTool: RemoteUnseen] {
        var found: [AgentTool: RemoteUnseen] = [:]
        func note(_ tool: AgentTool, hides: Bool = false, isShared: Bool = false) {
            var unseen = found[tool] ?? RemoteUnseen(processes: processes)
            unseen.mayHideRows = unseen.mayHideRows || hides
            unseen.isShared = unseen.isShared || isShared
            found[tool] = unseen
        }
        func note(_ tool: AgentTool, row: UUID, told: Told) {
            found[tool, default: RemoteUnseen(processes: processes)].rows[rowID(row), default: []].formUnion(told)
        }
        func noteAll() {
            for tool in AgentTool.allCases { note(tool, hides: true, isShared: true) }
        }
        let above = home.utf8.split(separator: UInt8(ascii: "/")).count
        for path in left {
            guard !isOut() else {
                noteAll()
                break
            }
            let names = path.utf8.split(separator: UInt8(ascii: "/")).dropFirst(above).prefix(5)
                .map { String(decoding: $0, as: UTF8.self) }
            func name(_ place: Int) -> String? { place < names.count ? names[place] : nil }
            switch name(0) {
            case nil:
                noteAll()
            case let root? where root.hasPrefix(".claude"):
                // <root>/projects/<project>/<session>.jsonl, and which
                // process has which session in <root>/sessions.
                if name(1) == "projects", let file = name(3) {
                    if file.hasSuffix(".jsonl"), let id = UUID(uuidString: String(file.dropLast(6))) {
                        note(.claudeCode, row: id, told: [])
                    }
                } else {
                    note(.claudeCode, hides: name(1) == nil || name(1) == "projects",
                         isShared: name(1) == nil || name(1) == "sessions")
                }
            case ".codex":
                // Whose a rollout is stands in its first line, which is not
                // here.
                note(.codex, hides: true)
            case ".kimi-code", ".bearcode":
                // sessions/<project>/<session>/state.json and
                // .../agents/main/wire.jsonl, and the index of them.
                let tool: AgentTool = name(0) == ".bearcode" ? .bearCode : .kimiCode
                if name(1) == "sessions", let session = name(3) {
                    note(tool, row: StableID.uuid(for: session), told: name(4) == "state.json" ? [] : .question)
                } else {
                    note(tool, hides: true)
                }
            case ".local":
                note(.openCode, hides: true, isShared: true)
            case ".grok":
                // sessions/<project>/<session>/<file>
                if name(1) == "sessions", let session = name(3) {
                    let row = UUID(uuidString: session) ?? StableID.uuid(for: session)
                    switch name(4) {
                    case nil: note(.grokBuild, row: row, told: [.approval, .question])
                    case "summary.json": note(.grokBuild, row: row, told: [])
                    case "events.jsonl": note(.grokBuild, row: row, told: .approval)
                    case "updates.jsonl": note(.grokBuild, row: row, told: .question)
                    default: break
                    }
                } else {
                    let isList = name(1) == "active_sessions.json"
                    note(.grokBuild, hides: !isList, isShared: isList || name(1) == nil)
                }
            case ".gemini":
                // antigravity-cli/conversations/<session>.db and its log,
                // and antigravity-cli/brain/<session>/... with a transcript.
                switch (name(2), name(3)) {
                case ("brain"?, let session?):
                    note(.antigravity, row: StableID.uuid(for: session), told: .question)
                case ("conversations"?, let file?):
                    for end in [".db", ".db-wal"] where file.hasSuffix(end) {
                        note(.antigravity, row: StableID.uuid(for: String(file.dropLast(end.count))),
                             told: [.approval, .question])
                    }
                default:
                    note(.antigravity, hides: true)
                }
            default:
                break
            }
        }
        return found
    }

    /// What to keep of `earlier`, the rows of the one tool in the home as
    /// last read, beside `found`, those a pass read now: the ones it may only
    /// have missed, and by id the ones that say more than what it found. Not
    /// one quiet for as long as discovery follows any, which would not have
    /// been found in any case.
    nonisolated func kept(
        of earlier: [AgentSession], beside found: [AgentSession], now: Date
    ) -> (missed: [AgentSession], cutShort: [UUID: AgentSession]) {
        guard let tool = earlier.first?.tool else { return ([], [:]) }
        let hasEnded = processes.hasEnded(tool)
        let read = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var missed: [AgentSession] = [], cutShort: [UUID: AgentSession] = [:]
        for row in earlier {
            if let latest = read[row.id] {
                if !hasEnded(row), isCutShort(latest, after: row) { cutShort[row.id] = row }
            } else if mayHideRows || rows[row.id] != nil,
                      now.timeIntervalSince(row.lastActivityAt) < ClaudeCodeMonitor.discoveryWindow {
                missed.append(standing(row, hasEnded: hasEnded(row)))
            }
        }
        return (missed, cutShort)
    }

    /// Whether a pass that found a session can only have read less of it than
    /// `earlier` says: the file that told what it asked was left out, or the
    /// one that says it is open. A Grok session reads as working then while
    /// its prompt waits, or as over.
    ///
    /// What is newer than the earlier reading stands all the same, and so
    /// does one that asks something: that much was there to be read.
    private nonisolated func isCutShort(_ found: AgentSession, after earlier: AgentSession) -> Bool {
        guard earlier.processAlive, !found.status.needsAttention, found.lastActivityAt <= earlier.lastActivityAt
        else { return false }
        let told: Told? = switch earlier.status {
        case .waitingApproval: .approval
        case .waitingInput: .question
        case .working, .runningTool, .idle, .done: nil
        }
        if let told, rows[found.id]?.contains(told) == true || isShared && found.tool == .openCode { return true }
        return isShared && RemoteMonitorSupervisor.pidFromOwnRecord(found.tool) && !found.processAlive
    }

    /// `row` as it stands while its session is out of sight. One whose
    /// process is gone is over, whatever it was doing, and there is no more
    /// to wait for.
    private nonisolated func standing(_ row: AgentSession, hasEnded: Bool) -> AgentSession {
        // Every Antigravity conversation that is open makes a row, seen or
        // not, by the lock its process holds.
        guard hasEnded || row.tool == .antigravity && row.processAlive else { return row }
        var row = row
        row.processAlive = false
        row.pid = nil
        if row.status.isActive || row.status.needsAttention { row.status = .idle }
        return row
    }
}
