import Foundation

/// Turns Antigravity conversations into sessions.
///
/// Antigravity is unusual in splitting live state from finished state
/// completely, and the split is what this monitor is built around.
///
/// A conversation gains its row in `conversation_summaries.db` when it
/// ENDS. While it runs there is no row at all, so the first version of this
/// monitor, which read only that table, listed finished conversations and
/// showed nothing in progress: the exact opposite of what a status bar is
/// for. Live sessions come from three files instead:
///
/// - `presence/<id>.lock`, held open for the life of the session, which
///   names the conversation and hands over the pid running it,
/// - `history.jsonl`, the only record of a running conversation's
///   workspace,
/// - `brain/<id>/.system_generated/logs/transcript.jsonl`, one named step
///   per line, which gives the status.
///
/// The summaries table is still read, for conversations that have ended
/// recently enough to belong in Recent.
///
/// Approve and deny are keystrokes, walked to by label on the terminal's
/// own selector (verified live on both prompt shapes), and on by default
/// through `antigravityKeystrokeAnswers`. The approval row shows the gated
/// call's real arguments from the conversation database, never the
/// model's summary of them; where those cannot be read the row says so
/// and offers the terminal instead of Approve.
struct AntigravityMonitor: SessionMonitor {
    /// Matches the other monitors: a conversation untouched for longer than
    /// this is history, not status.
    nonisolated static let discoveryWindow: TimeInterval = 8 * 60 * 60

    /// The live conversations one pass looks into, newest first. Each is a
    /// transcript, a database and perhaps a screen, and a remote home may
    /// hold up to a thousand locks.
    nonisolated static let maxConversations = 128
    /// The rows one pass lists in all, live conversations first: as many
    /// as a remote home may contribute, so none of them is dropped later in
    /// favour of one that ended more recently.
    nonisolated static let maxSessions = RemoteDiscovery.maxSessionsPerToolAndHome

    func start(into store: SessionStore) async {
        while !Task.isCancelled {
            if !store.isPaused {
                let now = Date.now
                let sessions = await Task.detached {
                    Self.discover(now: now, context: .local())
                }.value
                store.sync(tool: .antigravity, sessions: sessions)
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Every input read from the context: Antigravity's directory under its
    /// home, the summaries table there, the held presence locks from its
    /// process table, and the screen and working directory of a live pid.
    nonisolated static func discover(now: Date, context: DiscoveryContext) -> [AgentSession] {
        let home = AntigravityReader.defaultHome(userHome: context.home)
        let live = AntigravityReader.liveConversations(home: home, processes: context.processes)
        let history = AntigravityReader.history(
            atPath: home.appendingPathComponent("history.jsonl").path, budget: context.budget)
        let running = running(
            home: home, live: live, history: history,
            transcript: { transcript(at: $0) },
            screen: context.screen,
            cwd: { context.processes.cwd(pid: $0) },
            now: now, budget: context.budget
        )
        // Read last, from what the live conversations left of the budget:
        // these are over, and a long history must not cost a prompt.
        let rows = AntigravityReader.rows(
            dbPath: AntigravityReader.databasePath(home: home),
            since: now.addingTimeInterval(-discoveryWindow), budget: context.budget)
        return listing(running, live: live, ended: rows, history: history, now: now, budget: context.budget)
    }

    /// Defaults are inert rather than live, so a test that supplies one
    /// input does not silently pick up this machine's real sessions through
    /// the others.
    ///
    /// `cwd` is where a live process was launched, which is the workspace
    /// whenever history.jsonl cannot name one.
    nonisolated static func discover(
        home: URL = AntigravityReader.defaultHome(),
        rows: [AntigravityReader.Row] = [],
        live: [String: Int] = [:],
        history: [String: AntigravityReader.HistoryEntry] = [:],
        transcript: (URL) -> String? = { transcript(at: $0) },
        screen: (Int) -> String? = { TerminalFocuser.screenText(pid: $0) },
        cwd: (Int) -> String? = { ProcessLiveness.cwd(pid: $0) },
        now: Date,
        budget: SQLiteSnapshot.Budget = SQLiteSnapshot.Budget()
    ) -> [AgentSession] {
        let running = running(
            home: home, live: live, history: history, transcript: transcript, screen: screen, cwd: cwd,
            now: now, budget: budget)
        return listing(running, live: live, ended: rows, history: history, now: now, budget: budget)
    }

    private nonisolated static func transcript(at url: URL) -> String? {
        guard case .data(let lines) = BoundedRead.tail(of: url) else { return nil }
        return String(decoding: lines, as: UTF8.self)
    }

    /// The live conversations.
    ///
    /// `budget` covers everything a home can make this cost: each one's
    /// transcript, database and the judging of its screen, but not the wait
    /// for a terminal to hand a screen over. A conversation it does not
    /// reach, or one past `maxConversations`, still has its row, from its
    /// lock alone (`DiscoveryContext.notLookedAt`): it is alive, and with
    /// nothing read there is no request to approve.
    private nonisolated static func running(
        home: URL, live: [String: Int], history: [String: AntigravityReader.HistoryEntry],
        transcript: (URL) -> String?, screen: (Int) -> String?, cwd: (Int) -> String?,
        now: Date, budget: SQLiteSnapshot.Budget
    ) -> [AgentSession] {
        // Newest first, and by id where nothing dates them, so what a pass
        // does not get to is what has been still the longest, and the same
        // from one pass to the next.
        let touched = budget.timed {
            live.keys.reduce(into: [String: Date]()) { dates, id in
                dates[id] = (budget.isSpent ? nil : AntigravityReader.lastTouched(home: home, conversationID: id))
                    ?? history[id]?.sentAt
            }
        }
        let ordered = live.sorted {
            (touched[$0.key] ?? .distantPast, $0.key) > (touched[$1.key] ?? .distantPast, $1.key)
        }
        var sessions: [AgentSession] = []
        var unread = 0
        for (position, (id, pid)) in ordered.prefix(maxSessions).enumerated() {
            let entry = history[id]
            var steps: [AntigravityTranscript.Step] = []
            var looked: SessionStatus?
            if position < maxConversations, !budget.isSpent {
                looked = budget.timed {
                    autoreleasepool {
                        steps = transcript(
                            AntigravityReader.transcriptPath(home: home, conversationID: id)
                        ).map { AntigravityTranscript.steps(in: $0, budget: budget) } ?? []
                        return status(
                            home: home, id: id, pid: pid, steps: steps, entry: entry,
                            screen: { pid in budget.untimed { screen(pid) } }, budget: budget)
                    }
                }
            }
            if looked == nil { unread += 1 }
            // A session whose process is alive belongs in Active even
            // between turns, so there is no discovery window here: the lock
            // is the evidence, and it outranks any timestamp.
            sessions.append(session(
                id: id,
                // history.jsonl is keyed by conversation id, except on a
                // session's FIRST prompt, where the line carries no id at
                // all: agy writes it before the conversation has one. The
                // process cwd covers that gap, and the two agreed wherever
                // both existed.
                workspace: entry?.workspace ?? cwd(pid),
                title: nil,
                status: looked ?? .working(activity: DiscoveryContext.notLookedAt),
                lastActivity: looked == nil
                    ? touched[id] ?? now
                    : steps.last?.createdAt ?? entry?.sentAt ?? now,
                pid: pid,
                alive: true,
                questionID: looked.flatMap { AntigravityTranscript.questionID($0, in: steps) }
            ))
        }
        if unread > 0 {
            budget.leaveOut("left \(unread) live \(AgentTool.antigravity.rawValue) sessions unread")
        }
        return sessions
    }

    /// Every row of a pass, newest first: those of the live conversations,
    /// and as many as `maxSessions` leaves room for of the newest that ended
    /// inside the window.
    private nonisolated static func listing(
        _ running: [AgentSession], live: [String: Int], ended rows: [AntigravityReader.Row],
        history: [String: AntigravityReader.HistoryEntry], now: Date, budget: SQLiteSnapshot.Budget
    ) -> [AgentSession] {
        budget.timed {
            let ended = rows.filter { row in
                let age = now.timeIntervalSince(row.lastModified)
                // A subagent names its parent, so the parent declares
                // nothing and the child declares itself. Same conclusion as
                // every other tool: read the tool's own statement of
                // parentage, never infer it.
                return live[row.conversationID] == nil && row.parentID.isEmpty
                    && age >= 0 && age < discoveryWindow
            }
            if live.count + ended.count > maxSessions {
                budget.leaveOut("kept the newest \(maxSessions) of \(live.count + ended.count) "
                    + "\(AgentTool.antigravity.rawValue) sessions")
            }
            let sessions = ended.sorted { $0.lastModified > $1.lastModified }
                .prefix(maxSessions - running.count)
                .map { row in
                    let age = now.timeIntervalSince(row.lastModified)
                    return session(
                        id: row.conversationID,
                        workspace: row.workspace ?? history[row.conversationID]?.workspace,
                        title: row.title.isEmpty ? nil : row.title,
                        status: AntigravitySessionState.status(for: row, age: age),
                        lastActivity: row.lastModified,
                        pid: nil,
                        alive: AntigravitySessionState.isAlive(row, age: age)
                    )
                }
            return (running + sessions).sorted { $0.lastActivityAt > $1.lastActivityAt }
        }
    }

    /// A pending question outranks the transcript, because the transcript
    /// cannot see one: it writes a line per FINISHED step, so a prompt
    /// sitting on screen is invisible to it and the session reads as
    /// merely running a tool. That is exactly what the popover showed on
    /// the first live prompt, an orange row's worth of "needs you" filed
    /// quietly under Active.
    ///
    /// Nil when the budget ran out before the transcript and the database
    /// had been read, or the database could not be: the transcript alone
    /// would then pass for the whole answer, and half of one for all of it.
    private nonisolated static func status(
        home: URL,
        id: String,
        pid: Int,
        steps: [AntigravityTranscript.Step],
        entry: AntigravityReader.HistoryEntry?,
        screen: (Int) -> String?,
        budget: SQLiteSnapshot.Budget
    ) -> SessionStatus? {
        let dbPath = AntigravityConversation.conversationPath(home: home, conversationID: id).path
        let look = AntigravityConversation.look(dbPath: dbPath, budget: budget)
        switch look {
        case .value, .refused: break
        case .unreadable, .broken, .overBudget: return nil
        }
        if let pending = look.value ?? nil {
            if let question = pending.question {
                return pending.isApproval
                    ? .waitingApproval(command: pending.prompt)
                    : .waitingInput(prompt: question)
            }
            // An ordinary tool call that has not settled. The database
            // cannot say whether it is held at a permission gate or simply
            // running: sampled live while agy waited on "Allow creation of
            // this file?", the row was an unremarkable write_to_file call
            // with nothing to distinguish it. The terminal is the only
            // thing that knows, so it decides, and only here, where a step
            // is already known to be unsettled.
            //
            // With no readable terminal the row stays Running tool, which
            // is the reading that was already being shown and is wrong
            // only in being too quiet. Only agy's own selector counts, at
            // the bottom of the screen with its key hint under it: any
            // numbered list once did, and the model writes those.
            let showing = screen(pid).map(TuiPromptLayout.endsInAgyGate) ?? false
            return showing
                ? .waitingApproval(command: pending.prompt)
                : .runningTool(activity: pending.summary)
        }
        guard !budget.isSpent else { return nil }
        return AntigravityTranscript.status(for: steps)
            ?? .working(activity: entry?.prompt ?? "Working…")
    }

    private nonisolated static func session(
        id: String,
        workspace: String?,
        title: String?,
        status: SessionStatus,
        lastActivity: Date,
        pid: Int?,
        alive: Bool,
        questionID: String? = nil
    ) -> AgentSession {
        let path = workspace.map(URL.workingDirectory)
        return AgentSession(
            id: StableID.uuid(for: id),
            tool: .antigravity,
            projectName: path?.lastPathComponent
                ?? (title.map { $0.isEmpty ? nil : $0 } ?? nil)
                ?? "agy session",
            projectPath: path,
            status: status,
            startedAt: lastActivity,
            lastActivityAt: lastActivity,
            pid: pid.flatMap { pid_t(processID: $0) },
            title: title,
            processAlive: alive,
            attentionEventID: questionID
        )
    }
}

/// The interpretation half for FINISHED conversations, the ones read from
/// the summaries table. A live session's status comes from its transcript
/// instead, which names its states rather than numbering them.
///
/// Kept separate and pure so it can be tested and, more importantly,
/// corrected once real values have been sampled.
enum AntigravitySessionState {
    /// How recently a conversation must have moved to count as working,
    /// when the database offers nothing better.
    static let activeAfter: TimeInterval = 2 * 60

    /// `not_fully_idle` reads as the flag that means a turn is in flight,
    /// and `killed` as the session being over. Neither has ever been
    /// observed as anything but 0 here, so both are treated as hints that
    /// refine recency rather than as the source of truth. When a live
    /// session finally sets them, this is the function to revisit, and the
    /// `status` string is the field most likely to replace it outright.
    static func status(for row: AntigravityReader.Row, age: TimeInterval) -> SessionStatus {
        if row.killed { return .done(summary: summary(row)) }
        if let mapped = mappedStatus(row.status, row: row) { return mapped }
        if row.notFullyIdle { return .working(activity: activity(row)) }
        if age < activeAfter { return .working(activity: activity(row)) }
        return .idle
    }

    /// Every row sampled so far has an empty `status`, so this maps only
    /// what the column plausibly contains and returns nil otherwise. Nil
    /// means "no opinion", which falls through to recency, so an unknown
    /// value can never invent a state.
    static func mappedStatus(_ raw: String, row: AntigravityReader.Row) -> SessionStatus? {
        switch raw.lowercased() {
        case "":                       return nil
        case "running", "active", "in_progress", "working":
            return .working(activity: activity(row))
        case "waiting", "awaiting_input", "needs_input":
            return .waitingInput(prompt: row.preview)
        case "done", "complete", "completed", "finished", "idle":
            return .done(summary: summary(row))
        default:                       return nil
        }
    }

    static func isAlive(_ row: AntigravityReader.Row, age: TimeInterval) -> Bool {
        if row.killed { return false }
        return row.notFullyIdle || age < activeAfter
    }

    private static func activity(_ row: AntigravityReader.Row) -> String {
        row.preview.isEmpty ? "Working…" : row.preview
    }

    private static func summary(_ row: AntigravityReader.Row) -> String {
        row.preview.isEmpty ? "Finished" : row.preview
    }
}
