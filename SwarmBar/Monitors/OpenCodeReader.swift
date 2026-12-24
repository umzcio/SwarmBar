import Foundation
import SQLite3

// sqlite3_bind_text needs a destructor telling SQLite whether to copy the
// buffer; -1 cast to the destructor type is SQLite's own SQLITE_TRANSIENT,
// which isn't imported as a symbol by the Swift overlay.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Pure, testable reader over OpenCode's SQLite state at
/// ~/.local/share/opencode/opencode.db. Opens read-only and never writes.
/// A missing database is one with no sessions; one that is there and could
/// not be read is not (`read`).
///
/// OpenCode 2 moved to session_v2 and session_message; see
/// openCode2Sessions. OpenCode 1's schema (only the columns read):
///   session(id TEXT, directory TEXT, title TEXT,
///           time_created INTEGER ms, time_updated INTEGER ms)
///   message(id TEXT, session_id TEXT, time_created INTEGER ms)
///   part(id TEXT, message_id TEXT, data TEXT)  -- JSON blob
/// part.data's JSON carries at least a "type" (one of text / step-start /
/// step-finish / ...); text parts also carry "text".
enum OpenCodeReader {
    nonisolated static let discoveryWindow: TimeInterval = 8 * 60 * 60
    nonisolated static let waitingAfter: TimeInterval = 30 * 60
    nonisolated static let recentPartLimit = 20
    /// The most sessions one read lists, newest first: as many as a remote
    /// home may contribute.
    nonisolated static let maxSessions = RemoteDiscovery.maxSessionsPerToolAndHome
    /// A part longer than this is left unread. The ones a status is read
    /// from are a few bytes (step-start) or an answer's text; what runs to
    /// megabytes is a pasted image or a tool's output, and twenty of those
    /// for each session would spend the pass on nothing.
    nonisolated static let maxPartBytes = 1 << 20
    /// The same for an OpenCode 2 message, which holds a whole step.
    nonisolated static let maxMessageBytes = 4 << 20
    /// Every table the queries below read, for SQLiteSnapshot to hold to
    /// being ordinary tables. The 2.x pair is absent from a 1.x database.
    nonisolated static let tables = ["session", "message", "part", "session_v2", "session_message"]
    /// What a session must keep to, to be listed: an id no longer than any
    /// name and a directory no longer than any path. Asked in the query, so
    /// that a value past it is never loaded: it takes up nothing the list
    /// may hold, and is not there to be compared (see BoundedRead.name).
    private nonisolated static let ordinaryNames = """
        octet_length(id) <= \(BoundedRead.maxNameBytes)
          AND ifnull(octet_length(directory), 0) <= \(BoundedRead.maxPathBytes)
        """

    /// The sessions of one database, read on a budget of its own, or none
    /// where it could not be read.
    ///
    /// liveDirectories: cwds of running opencode processes; sessions in any
    /// other directory read idle. Pass nil to skip the liveness filter
    /// (tests exercise status mapping without processes).
    nonisolated static func sessions(
        dbPath: String,
        liveDirectories: Set<String>? = nil,
        now: Date = .now
    ) -> [AgentSession] {
        read(dbPath: dbPath, liveDirectories: liveDirectories, now: now, budget: SQLiteSnapshot.Budget())
            .value ?? []
    }

    /// The same on the budget of a pass, saying what came of it: a database
    /// given up for what it costs, or that broke partway, is not one with no
    /// sessions.
    nonisolated static func read(
        dbPath: String, liveDirectories: Set<String>?, now: Date, budget: SQLiteSnapshot.Budget
    ) -> SQLiteSnapshot.Outcome<[AgentSession]> {
        guard FileManager.default.fileExists(atPath: dbPath) else { return .value([]) }
        // OpenCode runs its database in WAL mode too, so this needs the same
        // copy-and-read fallback Antigravity did. It has never actually
        // fired here: opencode leaves a readable -shm beside the database,
        // which is the only reason the plain read-only connection has been
        // working. That is a property of how the tool happens to run, not a
        // guarantee, and when it stops holding the whole tool goes silently
        // empty. See SQLiteSnapshot for why the failure is so quiet.
        return SQLiteSnapshot.outcome(dbPath: dbPath, tables: tables, budget: budget) { db in
            sessions(db: db, liveDirectories: liveDirectories, now: now, budget: budget)
        }
    }

    /// A session as its own row lists it. Its status is put off, because
    /// for most sessions it is settled without the query and the parse it
    /// costs (see `sessions(db:)`).
    private struct Listed {
        let id: String
        let directory: String?
        let createdAt: Date
        let updatedAt: Date
        let status: () -> SessionStatus
    }

    /// Returns nil when the database cannot be read, which is different
    /// from having no sessions and is what lets SQLiteSnapshot fall back.
    ///
    /// Every opencode launch auto-creates a session in its directory, and
    /// the database has no record of which sessions still have a live TUI,
    /// so restarts leave a trail of ghosts that would all read as waiting.
    /// Only the most recently active session per directory keeps its
    /// status, and only while opencode runs there; the rest are idle (same
    /// policy as Grok's same-pid session-switch dedupe). So only those are
    /// looked into.
    private nonisolated static func sessions(
        db: OpaquePointer,
        liveDirectories: Set<String>?,
        now: Date,
        budget: SQLiteSnapshot.Budget
    ) -> [AgentSession]? {
        guard let first = openCode1Sessions(db: db, now: now, budget: budget),
              let second = openCode2Sessions(db: db, now: now, budget: budget)
        else { return nil }
        let all = first + second
        if all.count > maxSessions {
            budget.leaveOut("kept the newest \(maxSessions) of \(all.count) \(AgentTool.openCode.rawValue) sessions")
        }

        var newestByDirectory: [String: Date] = [:]
        var results: [AgentSession] = []
        for found in all.sorted(by: { $0.updatedAt > $1.updatedAt }).prefix(maxSessions) {
            // For every row, not only the ones that are looked into: to
            // place a session in its directory is work of its own.
            guard !budget.isOver else { return nil }
            let projectPath = found.directory.map(URL.workingDirectory)
            var session = AgentSession(
                id: StableID.uuid(for: found.id),
                tool: .openCode,
                projectName: projectPath?.lastPathComponent ?? found.id,
                projectPath: projectPath,
                status: .idle,
                startedAt: found.createdAt,
                lastActivityAt: found.updatedAt
            )
            // Newest first, so the first seen of a directory is its newest.
            let directory = projectPath?.path ?? found.id
            let newest = newestByDirectory[directory] ?? found.updatedAt
            newestByDirectory[directory] = newest
            let live = liveDirectories.map { directories in
                projectPath.map { directories.contains($0.path) } ?? false
            }
            if found.updatedAt >= newest, live != false {
                session.status = autoreleasepool { found.status() }
                session.processAlive = live == true && session.status != .idle
            }
            results.append(session)
        }
        return results.sorted { $0.startedAt > $1.startedAt }
    }

    /// The last moment a session may have been updated and still be listed,
    /// for a query to leave older ones out itself: a table's oldest rows
    /// come first, and would use up the rows a statement may hand over
    /// before the newest were reached.
    private nonisolated static func bindWindow(_ statement: OpaquePointer?, now: Date) {
        let oldest = now.addingTimeInterval(-discoveryWindow).timeIntervalSince1970 * 1000
        sqlite3_bind_int64(statement, 1, Int64(oldest))
    }

    /// Whether the last statement could not be prepared for want of what it
    /// names. OpenCode 1's database has none of OpenCode 2's tables, and
    /// then there is nothing to read, which is not a failure to read.
    private nonisolated static func isAbsent(_ db: OpaquePointer) -> Bool {
        sqlite3_errcode(db) == SQLITE_ERROR
    }

    /// OpenCode 1 sessions, or nil when their table cannot be read.
    private nonisolated static func openCode1Sessions(
        db: OpaquePointer, now: Date, budget: SQLiteSnapshot.Budget
    ) -> [Listed]? {
        // parent_id is set on a session spawned by another session. Filtering
        // in SQL rather than in Swift keeps subagents from ever becoming rows.
        // No local database had a non-null parent_id when this was written,
        // so this is here to stop the leak the other tools already showed
        // rather than to fix an observed one.
        let sql = """
            SELECT id, directory, time_created, time_updated FROM session
            WHERE parent_id IS NULL AND time_updated > ? AND \(ordinaryNames)
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return isAbsent(db) ? [] : nil }
        defer { sqlite3_finalize(stmt) }
        bindWindow(stmt, now: now)

        var results: [Listed] = []
        var cursor = SQLiteSnapshot.Cursor(budget)
        while SQLiteSnapshot.nextRow(stmt, &cursor) {
            guard let idText = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idText)
            let directory = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let timeCreated = sqlite3_column_int64(stmt, 2)
            let timeUpdated = sqlite3_column_int64(stmt, 3)
            guard timeUpdated > 0 else { continue }

            let updatedAt = Date(timeIntervalSince1970: TimeInterval(timeUpdated) / 1000)
            let age = now.timeIntervalSince(updatedAt)
            guard age < discoveryWindow else { continue }
            let createdAt = timeCreated > 0
                ? Date(timeIntervalSince1970: TimeInterval(timeCreated) / 1000)
                : updatedAt

            results.append(Listed(id: id, directory: directory, createdAt: createdAt, updatedAt: updatedAt) {
                status(for: recentParts(db: db, sessionId: id, budget: budget), age: age)
            })
        }
        // Past what one statement hands over, the newest may be among the
        // ones left out.
        if cursor.isCut { budget.giveUp() }
        return results
    }

    /// OpenCode 2 sessions, or nil when their table cannot be read. 2.x
    /// writes session_v2 and session_message and leaves the 1.x tables as
    /// they were, so read alone those made every 2.x session invisible.
    ///
    /// The session row records its own state: time_busy when a turn
    /// starts, time_idle and idle_outcome (succeeded, failed, interrupted)
    /// when it ends, time_suspended when its runner stops mid-turn. A
    /// succeeded turn shows its last assistant text, as a finished 1.x turn
    /// does; a failed, interrupted or suspended one asks nothing.
    /// Subagents (parent_id) and archived sessions are never rows.
    private nonisolated static func openCode2Sessions(
        db: OpaquePointer, now: Date, budget: SQLiteSnapshot.Budget
    ) -> [Listed]? {
        let sql = """
            SELECT id, directory, time_created, time_updated, time_busy, time_idle,
                   idle_outcome = 'succeeded', time_suspended
            FROM session_v2
            WHERE parent_id IS NULL AND time_archived IS NULL AND time_updated > ? AND \(ordinaryNames)
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return isAbsent(db) ? [] : nil }
        defer { sqlite3_finalize(stmt) }
        bindWindow(stmt, now: now)
        func optionalInt(_ column: Int32) -> Int64? {
            sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, column)
        }
        var results: [Listed] = []
        var cursor = SQLiteSnapshot.Cursor(budget)
        while SQLiteSnapshot.nextRow(stmt, &cursor) {
            guard let idText = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idText)
            let directory = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let timeCreated = sqlite3_column_int64(stmt, 2)
            let timeUpdated = sqlite3_column_int64(stmt, 3)
            guard timeUpdated > 0 else { continue }
            let updatedAt = Date(timeIntervalSince1970: TimeInterval(timeUpdated) / 1000)
            let age = now.timeIntervalSince(updatedAt)
            guard age < discoveryWindow else { continue }
            let createdAt = timeCreated > 0
                ? Date(timeIntervalSince1970: TimeInterval(timeCreated) / 1000)
                : updatedAt

            let busy = optionalInt(4) ?? 0
            let idle = optionalInt(5) ?? 0
            let succeeded = optionalInt(6) == 1
            let suspended = optionalInt(7) ?? 0
            results.append(Listed(id: id, directory: directory, createdAt: createdAt, updatedAt: updatedAt) {
                if suspended >= max(busy, idle), suspended > 0 { return .idle }
                if busy > idle { return .working(activity: "Working…") }
                guard succeeded, age < waitingAfter else { return .idle }
                let text = lastAssistantText(db: db, sessionId: id, budget: budget)
                return .finishedTurn(fullText: text ?? "", preview: text.map(firstLine) ?? "")
            })
        }
        // Past what one statement hands over, the newest may be among the
        // ones left out.
        if cursor.isCut { budget.giveUp() }
        return results
    }

    /// The text of the newest assistant message: its text content items,
    /// joined, leaving out reasoning and tool calls.
    ///
    /// The newest is found by its number alone and only then read. Sorting
    /// the messages themselves had SQLite copy each one whole to sort it,
    /// wherever no index put them in order.
    private nonisolated static func lastAssistantText(
        db: OpaquePointer, sessionId: String, budget: SQLiteSnapshot.Budget
    ) -> String? {
        let sql = """
            SELECT data FROM session_message
            WHERE session_id = ?1 AND type = 'assistant' AND octet_length(data) <= \(maxMessageBytes)
              AND seq = (SELECT max(seq) FROM session_message WHERE session_id = ?1 AND type = 'assistant')
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId, -1, sqliteTransient)
        var cursor = SQLiteSnapshot.Cursor(budget)
        guard SQLiteSnapshot.nextRow(stmt, &cursor),
              let data = SQLiteSnapshot.bytes(stmt, 0),
              let object = BoundedRead.json(data) as? [String: Any],
              let content = object["content"] as? [[String: Any]]
        else { return nil }
        let texts = content.compactMap { item -> String? in
            guard BoundedRead.name(item["type"]) == "text" else { return nil }
            return item["text"] as? String
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    private struct PartRow {
        /// Nil for a part too long to be read, or of a type too long to be
        /// one.
        var type: String?
        var text: String?
    }

    /// The trailing ~20 parts for a session, newest first (part.rowid DESC),
    /// joined through message to filter by session_id. Which those are is
    /// settled before any of them is read, for the reason
    /// `lastAssistantText` gives, and SQLite tells a value's length from
    /// its row's header, so one too long is not loaded to find that out.
    private nonisolated static func recentParts(
        db: OpaquePointer, sessionId: String, budget: SQLiteSnapshot.Budget
    ) -> [PartRow] {
        let sql = """
        SELECT CASE WHEN octet_length(data) <= \(maxPartBytes) THEN data END FROM part
        WHERE rowid IN (
            SELECT part.rowid FROM part
            JOIN message ON part.message_id = message.id
            WHERE message.session_id = ?
            ORDER BY part.rowid DESC
            LIMIT \(recentPartLimit))
        ORDER BY rowid DESC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId, -1, sqliteTransient)

        var rows: [PartRow] = []
        var cursor = SQLiteSnapshot.Cursor(budget)
        while SQLiteSnapshot.nextRow(stmt, &cursor) {
            guard let data = SQLiteSnapshot.bytes(stmt, 0) else {
                rows.append(PartRow())
                continue
            }
            guard let object = BoundedRead.json(data) as? [String: Any], object["type"] is String else { continue }
            rows.append(PartRow(type: BoundedRead.name(object["type"]), text: object["text"] as? String))
        }
        return rows
    }

    /// The trailing part (parts[0], since parts are newest-first) being a
    /// step-start with nothing after it means the turn is still in flight.
    /// Otherwise, a recent finished turn is treated as waiting on the user,
    /// surfacing the last text part as a preview; anything older is idle.
    private nonisolated static func status(for parts: [PartRow], age: TimeInterval) -> SessionStatus {
        if parts.first?.type == "step-start" {
            return .working(activity: "Working…")
        }
        if age < waitingAfter {
            let text = parts.first(where: { $0.type == "text" })?.text
            return .finishedTurn(
                fullText: text ?? "",
                preview: text.map(firstLine) ?? ""
            )
        }
        return .idle
    }

    /// By scalar, and of no more than a row could show some of: a split
    /// compares Characters, which is quadratic in one that is a long run of
    /// combining marks.
    private nonisolated static func firstLine(_ text: String) -> String {
        let line = String(text.unicodeScalars.prefix(DisplayText.maxInputScalars).prefix { $0 != "\n" })
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count <= 90 ? trimmed : String(trimmed.prefix(90)) + "…"
    }
}
