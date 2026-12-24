import Foundation
import SQLite3

/// Read-only access to a database another process is actively writing.
///
/// Two of the tools SwarmBar watches keep their state in SQLite, and both
/// run it in WAL mode. A read-only connection cannot create the `-shm` file
/// SQLite needs to read a write-ahead log, and the failure is nastier than
/// it sounds: against a real database the OPEN succeeded and only the first
/// prepare came back SQLITE_CANTOPEN. A reader that checks the open alone
/// reports an empty table rather than an error, so the tool's sessions
/// vanish from the popover with nothing to say why.
///
/// `immutable=1` also opens such a database, and is wrong: it promises
/// SQLite the file cannot change, so the WAL is ignored and the newest
/// rows, the only ones a status bar cares about, are the exact ones
/// missing.
///
/// So read the file directly when that works, and otherwise read a copy.
/// Nothing here ever writes to the original, which is the rule for every
/// monitor.
///
/// The file is not always the tool's. A remote host's databases are
/// mirrored here as the host shipped them, and any account on that host
/// can author the bytes at its own state path. Its schema can define the
/// name a reader queries as a view that never stops producing rows, or as
/// a table whose generated columns compute values as large as SQLite
/// allows, so every connection is held to fixed bounds: each name a reader
/// queries must be an ordinary table with stored columns, no value may
/// pass `maxValueBytes`, and the whole read, its reader's own work
/// included, must fit in the `Budget` of the pass it belongs to. A database
/// that breaks any of these is not read.
enum SQLiteSnapshot {
    /// The most rows a reader takes from one statement (see `nextRow`).
    nonisolated static let maxRows = 50_000
    /// The largest string or blob any statement may produce. A value in a
    /// stored column is no larger than its file, and the helper ships a
    /// database whole only up to 16 MB.
    nonisolated static let maxValueBytes: Int32 = 16 * 1024 * 1024
    /// The most text and blob bytes a reader takes from one statement.
    nonisolated static let maxResultBytes = 32 * 1024 * 1024
    /// The most it takes from every statement on one connection together.
    /// A reader that runs a query per session decodes what each hands it,
    /// and the statements' own caps add up to as many times 32 MB as there
    /// are sessions.
    nonisolated static let maxConnectionBytes = 2 * maxResultBytes
    /// Wall-clock allowance for one pass over a home (`Budget`). An honest
    /// one takes milliseconds.
    nonisolated static let timeBudget: TimeInterval = 3
    /// The same for one read a click is waiting on.
    nonisolated static let pressTimeBudget: TimeInterval = 1

    /// What one pass over a home may cost in time, shared by its databases
    /// and by the files read beside them.
    ///
    /// Whoever owns a home decides how many databases it holds and how
    /// their rows are laid out. The clock used to start again for each
    /// database, and was looked at only once a statement had run for a
    /// thousand instructions. A reader that runs one short query per
    /// session and parses what it returns spends nearly all its time
    /// outside any statement, so a read could go on for minutes, once per
    /// database, on every poll, while every other home on the host waited
    /// its turn. So the clock runs for the whole of a read, is looked at
    /// before every row (`nextRow`), and carries on into the next one.
    ///
    /// Between two looks a reader handles one row, one line or one file, so
    /// a pass ends soon after its time does only while no single value can
    /// take long by itself: see BoundedRead's `json` and `name`.
    ///
    /// A pass runs on one thread, so nothing here is locked.
    final class Budget: @unchecked Sendable {
        private let limit: UInt64
        private let clock: @Sendable () -> UInt64
        private var used: UInt64 = 0
        /// When the clock was last started, nil while it is stopped.
        private var started: UInt64?
        /// Text and blob bytes the open connection has handed over.
        fileprivate var connectionBytes = 0
        /// The open connection's reader has given it up.
        fileprivate var isGivenUp = false
        /// A step on the open connection failed.
        fileprivate var hasFailed = false
        /// What the pass left out of its answer for what it would cost, in
        /// words for a log.
        private(set) var leftOut: [String] = []

        /// `clock` counts nanoseconds, and is injectable so a test decides
        /// how time passes.
        nonisolated init(
            seconds: TimeInterval = timeBudget,
            clock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        ) {
            limit = UInt64(seconds * 1_000_000_000)
            self.clock = clock
        }

        /// Whether the time is gone.
        nonisolated var isSpent: Bool {
            used + (started.map { clock() - $0 } ?? 0) >= limit
        }

        /// Whether the open connection has cost all it may, so that nothing
        /// more read on it could be kept.
        nonisolated var isOver: Bool {
            isGivenUp || connectionBytes > maxConnectionBytes || isSpent
        }

        /// Gives the open connection up as over its budget, for a reader
        /// that was cut short and whose answer is no use in part.
        nonisolated func giveUp() {
            isGivenUp = true
        }

        /// Notes something left out, once however often it is found: a
        /// database is read a second time where the first try fails.
        nonisolated func leaveOut(_ what: String) {
            if !leftOut.contains(what) { leftOut.append(what) }
        }

        /// Runs `work` on the clock. Work inside work is counted once.
        nonisolated func timed<T>(_ work: () -> T) -> T {
            guard started == nil else { return work() }
            started = clock()
            defer { stop() }
            return work()
        }

        /// Runs `work` with the clock stopped, for a wait that is this
        /// Mac's and not the home's, such as asking a terminal for its
        /// screen.
        nonisolated func untimed<T>(_ work: () -> T) -> T {
            guard started != nil else { return work() }
            stop()
            defer { started = clock() }
            return work()
        }

        private nonisolated func stop() {
            if let started { used += clock() - started }
            started = nil
        }
    }

    /// What came of reading a database.
    enum Outcome<T> {
        case value(T)
        /// Could not be read here, which a copy may fix.
        case unreadable
        /// Read, and found to break a bound of its schema. A copy would
        /// break it too.
        case refused
        /// Given up, or never begun, because its pass had spent what it
        /// may. Not looked at, which is never the same as nothing there.
        case overBudget
        /// A step failed partway, here and on a copy: a damaged file, or
        /// one mirrored while its database and log said different things.
        /// What was read is part of the answer at most, so this was not
        /// looked at either.
        case broken

        /// The value, for a caller to whom every way of having none is the
        /// same.
        var value: T? {
            if case .value(let value) = self { return value }
            return nil
        }
    }

    /// Runs `body` against a read-only connection to the database, on
    /// `budget`.
    ///
    /// `body` returns nil to mean "could not read this", which is what
    /// triggers the copy. That distinction has to come from the caller,
    /// since only it knows whether an empty result is a real empty table or
    /// a statement that never prepared.
    ///
    /// `tables` names every table `body` queries. Each one present must be
    /// an ordinary table (not a view or virtual table) with no generated
    /// columns, or the database is refused. Neither a refusal nor a spent
    /// budget is retried against a copy: the copy holds the same schema and
    /// the same rows. A step that failed is, since a copy also replays the
    /// log.
    nonisolated static func outcome<T>(
        dbPath: String, tables: [String], budget: Budget, _ body: (OpaquePointer) -> T?
    ) -> Outcome<T> {
        budget.timed {
            // Straight read-only first. It succeeds whenever SQLite can
            // reach the shared-memory file, which is the common case.
            let direct = open(uri: directURI(dbPath), flags: directFlags, tables: tables, budget: budget, body)
            switch direct {
            case .value, .refused, .overBudget: return direct
            case .unreadable, .broken: break
            }

            // The copy is opened read-write so SQLite may replay the log
            // into it. The database is tens of KB, the copy is temporary,
            // and the original is still untouched.
            guard let snapshot = snapshot(of: dbPath) else { return direct }
            defer { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) }
            return open(uri: snapshot.path, flags: SQLITE_OPEN_READWRITE, tables: tables, budget: budget, body)
        }
    }

    /// `outcome`'s value, or nil however there came to be none.
    nonisolated static func read<T>(
        dbPath: String, tables: [String], budget: Budget = Budget(), _ body: (OpaquePointer) -> T?
    ) -> T? {
        outcome(dbPath: dbPath, tables: tables, budget: budget, body).value
    }

    /// The first attempt on its own. Exposed so a test can show that it
    /// really does fail on the database shape this whole type exists for,
    /// rather than passing because the fallback was never needed.
    nonisolated static func readDirect<T>(
        dbPath: String, tables: [String], _ body: (OpaquePointer) -> T?
    ) -> T? {
        open(uri: directURI(dbPath), flags: directFlags, tables: tables, budget: Budget(), body).value
    }

    /// What one statement has handed its reader so far, and the budget of
    /// the pass it is read in.
    struct Cursor {
        fileprivate(set) var rows = 0
        fileprivate(set) var bytes = 0
        /// The statement was stopped at a cap with more to give, so what
        /// was read is only part of the answer.
        fileprivate(set) var isCut = false
        /// A step failed, so the same is true and nothing says how much is
        /// missing.
        fileprivate(set) var hasFailed = false
        fileprivate let budget: Budget

        nonisolated init(_ budget: Budget) {
            self.budget = budget
        }
    }

    /// `sqlite3_step` for a reading loop: true while a row is ready, the
    /// statement has handed over fewer than `maxRows` rows and no more
    /// than `maxResultBytes` of text and blobs, and the budget lasts. Each
    /// stored value is already capped by `maxValueBytes`, but a crafted
    /// file can point many rows at the same overflow pages, so only a
    /// running total bounds what a reader that keeps its rows can be made
    /// to hold. Stopping at a statement's own cap leaves the reader with a
    /// shorter answer, never an unbounded one; a spent budget ends every
    /// loop on the connection and the read is given up.
    ///
    /// Every loop asks before each row, the first included, so no row is
    /// decoded and no further query begun once the budget is gone.
    nonisolated static func nextRow(_ statement: OpaquePointer?, _ cursor: inout Cursor) -> Bool {
        guard !cursor.budget.isOver else { return false }
        guard cursor.rows < maxRows else {
            cursor.isCut = true
            return false
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            break
        case SQLITE_DONE:
            return false
        case SQLITE_TOOBIG:
            // A value past `maxValueBytes`.
            cursor.isCut = true
            return false
        default:
            cursor.hasFailed = true
            cursor.budget.hasFailed = true
            return false
        }
        cursor.rows += 1
        for column in 0..<sqlite3_column_count(statement) {
            // The type first: asking a number for its byte count converts it.
            let type = sqlite3_column_type(statement, column)
            if type == SQLITE_TEXT || type == SQLITE_BLOB {
                let bytes = Int(sqlite3_column_bytes(statement, column))
                cursor.bytes += bytes
                cursor.budget.connectionBytes += bytes
            }
        }
        guard cursor.bytes <= maxResultBytes else {
            cursor.isCut = true
            return false
        }
        return cursor.budget.connectionBytes <= maxConnectionBytes
    }

    private nonisolated static func directURI(_ dbPath: String) -> String { "file:\(dbPath)?mode=ro" }
    private nonisolated static let directFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI

    private nonisolated static func open<T>(
        uri: String, flags: Int32, tables: [String], budget: Budget, _ body: (OpaquePointer) -> T?
    ) -> Outcome<T> {
        budget.connectionBytes = 0
        budget.isGivenUp = false
        budget.hasFailed = false
        guard !budget.isOver else { return .overBudget }
        var db: OpaquePointer?
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return .unreadable
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        harden(db)

        // Every 100 virtual machine instructions, so a statement that would
        // run forever is interrupted soon after the deadline, even one that
        // loads a value of `maxValueBytes` for each row it passes over. The
        // budget reaches the handler through its context pointer, since a C
        // callback captures nothing.
        sqlite3_progress_handler(db, 100, { context in
            guard let context else { return 1 }
            return Unmanaged<Budget>.fromOpaque(context).takeUnretainedValue().isSpent ? 1 : 0
        }, Unmanaged.passUnretained(budget).toOpaque())
        defer { sqlite3_progress_handler(db, 0, nil, nil) }

        let result: Outcome<T>
        switch plainTables(tables, db: db) {
        case .value: result = body(db).map { .value($0) } ?? .unreadable
        case .refused: result = .refused
        case .unreadable, .overBudget, .broken: result = .unreadable
        }
        // An interrupted statement, a loop the budget ended and a step that
        // failed all read as if the table ran out, so what came back is
        // partial and must not be taken as the answer. Settled here for
        // every statement on the connection, whichever reader ran it.
        if budget.isOver { return .overBudget }
        return budget.hasFailed ? .broken : result
    }

    /// Limits for a file whose author is unknown. The value ceiling is what
    /// bounds a single row; the others cut a crafted schema off from
    /// anything a reader never asks for. trusted_schema off stops the
    /// schema's own SQL calling functions with side effects.
    private nonisolated static func harden(_ db: OpaquePointer) {
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, maxValueBytes)
        sqlite3_limit(db, SQLITE_LIMIT_SQL_LENGTH, 100_000)
        sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0)
        sqlite3_limit(db, SQLITE_LIMIT_VDBE_OP, 100_000)
        sqlite3_exec(db, "PRAGMA trusted_schema = OFF", nil, nil, nil)
    }

    /// Whether every one of `tables` that exists is an ordinary table whose
    /// columns are all stored. A view, a virtual table or a generated
    /// column computes rows or values on read, which is how a few kilobytes
    /// of schema make a reader spin or allocate without bound. A name that
    /// is absent passes: the reader's own prepare then fails as it always
    /// has, which for an optional table (OpenCode 2's) is expected.
    private nonisolated static func plainTables(_ tables: [String], db: OpaquePointer) -> Outcome<Void> {
        for table in tables {
            var statement: OpaquePointer?
            // hidden 1 is a virtual table's column and 2 a VIRTUAL generated
            // one, both computed on read. 3 is a STORED generated column,
            // whose bytes are on disk like any other.
            let sql = """
                SELECT type, (SELECT count(*) FROM pragma_table_xinfo(?1) WHERE hidden IN (1, 2))
                FROM pragma_table_list(?1) WHERE schema = 'main'
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                return .unreadable
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, table, -1, transient)
            switch sqlite3_step(statement) {
            case SQLITE_DONE:
                continue
            case SQLITE_ROW:
                let type = sqlite3_column_text(statement, 0).map { String(cString: $0) }
                guard type == "table", sqlite3_column_int64(statement, 1) == 0 else { return .refused }
            default:
                return .unreadable
            }
        }
        return .value(())
    }

    /// A row's text as the bytes it is, nil for NULL. For a value that is
    /// going to be parsed: making a String of it first mends any byte that
    /// is not UTF-8, which for sixteen megabytes of them takes half a
    /// second.
    nonisolated static func bytes(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
        // Asked for as text first, which is what the count is then of.
        guard let text = sqlite3_column_text(statement, column) else { return nil }
        return Data(bytes: text, count: Int(sqlite3_column_bytes(statement, column)))
    }

    /// SQLite's SQLITE_TRANSIENT, which has it copy the text it is bound.
    nonisolated static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Copies the database and its sidecars into a throwaway directory so
    /// the log can be replayed without touching the original. Without the
    /// sidecars the copy is only whatever was last checkpointed.
    private nonisolated static func snapshot(of dbPath: String) -> URL? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("swarmbar-db-\(UUID().uuidString)")
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil
        else { return nil }
        let source = URL(fileURLWithPath: dbPath)
        let destination = dir.appendingPathComponent(source.lastPathComponent)
        guard (try? fm.copyItem(at: source, to: destination)) != nil else {
            try? fm.removeItem(at: dir)
            return nil
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbPath + suffix)
            guard fm.fileExists(atPath: sidecar.path) else { continue }
            try? fm.copyItem(at: sidecar, to: dir.appendingPathComponent(sidecar.lastPathComponent))
        }
        return destination
    }
}
