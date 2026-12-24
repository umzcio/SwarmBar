import Foundation
import SQLite3

/// Antigravity (the `agy` CLI, which replaced Google's retired `gemini`)
/// keeps one row per conversation in
/// ~/.gemini/antigravity-cli/conversation_summaries.db. Opened read only and
/// never written, like the OpenCode reader.
///
/// This is by far the friendliest state of any tool SwarmBar watches: the
/// table already carries the session id, a human title, a preview of the
/// last step, the workspace, an activity timestamp, and, unusually, the
/// parent link that says whether a conversation is a subagent. Everything
/// else needed a directory walk and a parser.
///
/// Two columns are read defensively because no sample of them exists yet.
/// Every row on the machine this was written against had an empty `status`
/// and `not_fully_idle` = 0, the newest being weeks old, so the vocabulary
/// of `status` is unknown. Until a live session provides one, recency
/// decides the status the same way it did for Kimi before its wire events
/// were sampled. See `AntigravitySessionState.status(for:)`.
enum AntigravityReader {
    /// A row as it exists on disk, before any interpretation.
    struct Row: Sendable, Equatable {
        let conversationID: String
        let title: String
        let preview: String
        let workspace: String?
        let status: String
        let notFullyIdle: Bool
        let killed: Bool
        let parentID: String
        let lastModified: Date
    }

    /// One conversation's workspace and the time its last prompt was sent,
    /// as recorded in history.jsonl.
    struct HistoryEntry: Sendable, Equatable {
        let workspace: String
        let prompt: String
        /// Nil when the line carries no time within PlausibleDate's range.
        let sentAt: Date?
    }

    /// Antigravity's state directory under a user's home, this Mac's by
    /// default.
    nonisolated static func defaultHome(
        userHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        userHome.appendingPathComponent(".gemini/antigravity-cli")
    }

    nonisolated static func defaultDatabasePath() -> String {
        databasePath(home: defaultHome())
    }

    nonisolated static func databasePath(home: URL) -> String {
        home.appendingPathComponent("conversation_summaries.db").path
    }

    /// Where a live session's own state lives. The id is the conversation
    /// id, which the presence lock names outright.
    nonisolated static func transcriptPath(home: URL, conversationID: String) -> URL {
        home
            .appendingPathComponent("brain")
            .appendingPathComponent(conversationID)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }

    /// When anything of a live conversation was last written: its
    /// transcript, or its database, whose log is what a step waiting on
    /// the user touches. Told by the files' own times, unread.
    nonisolated static func lastTouched(home: URL, conversationID: String) -> Date? {
        let database = AntigravityConversation.conversationPath(home: home, conversationID: conversationID)
        return [
            transcriptPath(home: home, conversationID: conversationID),
            database,
            URL(fileURLWithPath: database.path + "-wal", isDirectory: false),
        ]
        .compactMap { BoundedRead.facts(of: $0)?.modified }
        .max()
    }

    nonisolated static func presenceDirectory(home: URL) -> URL {
        home.appendingPathComponent("presence")
    }

    /// The conversation id a presence lock is named for, or nil if the path
    /// is not one.
    nonisolated static func conversationID(fromLockPath path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard BoundedRead.name(name) != nil, name.hasSuffix(".lock") else { return nil }
        let id = String(name.dropLast(".lock".count))
        return id.isEmpty ? nil : id
    }

    /// Every live conversation, mapped to the pid running it. `processes`
    /// answers who holds each lock: lsof on this Mac by default, the
    /// helper's table when discovery reads a remote host.
    nonisolated static func liveConversations(
        home: URL = defaultHome(),
        processes: any ProcessFacts = LocalProcessFacts()
    ) -> [String: Int] {
        let held = processes.heldFiles(
            processName: "agy", inDirectory: presenceDirectory(home: home).path)
        var live: [String: Int] = [:]
        for (path, pid) in held {
            guard let id = conversationID(fromLockPath: path) else { continue }
            live[id] = pid
        }
        return live
    }

    /// history.jsonl is the only place a RUNNING session's workspace is
    /// written down: the summaries table gains its row when a conversation
    /// ends, so a live one has no row to read a workspace from. One line per
    /// prompt, newest last, and the last line for an id wins because that is
    /// the workspace the session is in now.
    ///
    /// Read from the newest line back, for as long as `budget` lasts. A
    /// conversation it did not get to is missing here, and then takes its
    /// workspace from its process.
    nonisolated static func history(
        atPath path: String, tail: String? = nil, budget: SQLiteSnapshot.Budget = SQLiteSnapshot.Budget()
    ) -> [String: HistoryEntry] {
        budget.timed {
            if let tail { return history(in: Data(tail.utf8), budget: budget) }
            guard case .data(let lines) = BoundedRead.tail(of: URL(fileURLWithPath: path)) else { return [:] }
            return history(in: lines, budget: budget)
        }
    }

    private nonisolated static func history(
        in lines: Data, budget: SQLiteSnapshot.Budget
    ) -> [String: HistoryEntry] {
        var entries: [String: HistoryEntry] = [:]
        for record in BoundedRead.Records(lines) {
            guard !budget.isSpent else { break }
            guard let json = BoundedRead.json(record) as? [String: Any],
                  let id = BoundedRead.name(json["conversationId"]), !id.isEmpty, entries[id] == nil,
                  let workspace = BoundedRead.path(json["workspace"]), !workspace.isEmpty
            else { continue }
            // Milliseconds since the epoch, unlike every timestamp in the
            // summaries table, which are datetime strings. Any number can
            // stand here, and a live session with no transcript step yet is
            // dated by it, so one outside a plausible range is no time.
            let millis = (json["timestamp"] as? Double) ?? 0
            entries[id] = HistoryEntry(
                workspace: workspace,
                prompt: json["display"] as? String ?? "",
                sentAt: PlausibleDate.epoch(millis / 1000)
            )
        }
        return entries
    }

    /// `workspace_uris` is a JSON array of file URLs. The first entry is the
    /// session's working directory; additional entries come from --add-dir
    /// and are not the project.
    ///
    /// One longer than a path is with every byte of it escaped names no
    /// directory.
    nonisolated static func workspacePath(fromURIs json: String) -> String? {
        guard let uris = BoundedRead.json(Data(json.utf8)) as? [String],
              let first = BoundedRead.name(uris.first, maxBytes: 3 * BoundedRead.maxPathBytes)
        else { return nil }
        if let url = URL(string: first), url.isFileURL { return BoundedRead.path(url.path) }
        return first.hasPrefix("/") ? BoundedRead.path(first) : nil
    }

    /// The conversations that have ended, leaving out in the query itself
    /// those that ended before `since`: a table holds every one there has
    /// been, and dating a row costs more than reading it.
    ///
    /// None when the table could not be read to its end or `budget` has run
    /// out, which is noted there and leaves out only history: a live
    /// conversation is found by its lock.
    nonisolated static func rows(
        dbPath: String = defaultDatabasePath(), since: Date? = nil,
        budget: SQLiteSnapshot.Budget = SQLiteSnapshot.Budget()
    ) -> [Row] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        let outcome = SQLiteSnapshot.outcome(dbPath: dbPath, tables: ["conversation_summaries"], budget: budget) {
            query(db: $0, since: since, budget: budget)
        }
        switch outcome {
        case .value(let rows): return rows
        case .refused: return []
        case .unreadable, .broken, .overBudget:
            budget.leaveOut("left the ended \(AgentTool.antigravity.rawValue) sessions unread")
            return []
        }
    }

    /// The longest title, preview or list of workspaces read of an ended
    /// conversation. The longest seen of any was a few hundred bytes.
    nonisolated static let maxTextBytes = 64 * 1024

    /// Returns nil when the database cannot be read, which is different from
    /// an empty table and is what lets SQLiteSnapshot fall back to a copy.
    private nonisolated static func query(
        db: OpaquePointer, since: Date?, budget: SQLiteSnapshot.Budget
    ) -> [Row]? {
        // Values far longer than agy writes are not loaded (see
        // BoundedRead.name): a conversation without a plausible id or date
        // is no row, and any other column then reads as empty. An id is a
        // file's name as well, and a date a few dozen bytes.
        let name = BoundedRead.maxNameBytes
        func upTo(_ bytes: Int, _ column: String) -> String {
            "CASE WHEN octet_length(\(column)) <= \(bytes) THEN \(column) END"
        }
        let sql = """
            SELECT conversation_id, \(upTo(maxTextBytes, "title")), \(upTo(maxTextBytes, "preview")),
                   \(upTo(maxTextBytes, "workspace_uris")), \(upTo(name, "status")),
                   not_fully_idle, killed, parent_conversation_id, last_modified_time
            FROM conversation_summaries
            WHERE last_modified_time >= ? AND octet_length(last_modified_time) <= 64
              AND octet_length(conversation_id) <= \(name)
              AND ifnull(octet_length(parent_conversation_id), 0) <= \(name)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        // By the day, and a day early: the column is text in either of the
        // spellings below, perhaps in another zone, and both open with the
        // date.
        let days = ISO8601DateFormatter()
        days.formatOptions = [.withFullDate]
        let oldest = since.map { days.string(from: $0.addingTimeInterval(-24 * 60 * 60)) } ?? ""
        sqlite3_bind_text(statement, 1, oldest, -1, SQLiteSnapshot.transient)

        var rows: [Row] = []
        var cursor = SQLiteSnapshot.Cursor(budget)
        while SQLiteSnapshot.nextRow(statement, &cursor) {
            func text(_ column: Int32) -> String {
                guard let c = sqlite3_column_text(statement, column) else { return "" }
                return String(cString: c)
            }
            let id = text(0)
            guard !id.isEmpty else { continue }
            guard let modified = parseTimestamp(text(8)) else { continue }
            rows.append(Row(
                conversationID: id,
                title: text(1),
                preview: text(2),
                workspace: workspacePath(fromURIs: text(3)),
                status: text(4),
                notFullyIdle: sqlite3_column_int64(statement, 5) != 0,
                killed: sqlite3_column_int64(statement, 6) != 0,
                parentID: text(7),
                lastModified: modified
            ))
        }
        return rows
    }

    /// The column is declared `datetime`, which SQLite stores as whatever
    /// the writer put there. Go's driver writes RFC3339; the shell renders
    /// "YYYY-MM-DD HH:MM:SS". Both are accepted, and an unparseable value
    /// drops the row rather than dating it to now, which would park a
    /// months-old conversation at the top of Active.
    nonisolated static func parseTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let iso = makeISO(fractional: true).date(from: trimmed) { return iso }
        if let plain = makeISO(fractional: false).date(from: trimmed) { return plain }
        return makeSQLite().date(from: trimmed)
    }

    /// Built per call rather than cached. Formatters are not Sendable, and
    /// a handful of rows every five seconds does not justify the ceremony
    /// of making a shared one safe.
    private nonisolated static func makeISO(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return f
    }

    private nonisolated static func makeSQLite() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }
}
