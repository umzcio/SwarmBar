import Foundation
import SQLite3
import Testing
@testable import SwarmBar

// Discovery reads whatever a home holds, and on a remote host the home is
// any account's to fill. Homes are read one after another, so what one of
// them can make a pass cost is what every other user of the host waits.

/// One pass over a Kimi Code or BearCode home.
@MainActor
struct KimiPassBudgetTests {
    private let now = Date.now
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("kimi-budget-\(UUID().uuidString)")

    private func write(_ data: Data, to url: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    /// A state.json of exactly `size` bytes, or as short as it comes.
    private func state(workDir: String, updatedAt: Date, size: Int? = nil) -> Data {
        let iso = ISO8601DateFormatter().string(from: updatedAt)
        let open = "{\"workDir\":\"\(workDir)\",\"updatedAt\":\"\(iso)\",\"pad\":\"", close = "\"}"
        let pad = size.map { $0 - open.utf8.count - close.utf8.count } ?? 0
        return Data((open + String(repeating: "x", count: pad) + close).utf8)
    }

    private let wire = Data("{\"type\":\"usage.record\"}\n".utf8)

    /// One session directory under `root`, last written `ago` before now,
    /// and what reading it costs.
    @discardableResult
    private func addSession(
        _ name: String, workDir: String, ago: TimeInterval = 5, stateSize: Int? = nil, wire: Data? = nil
    ) throws -> Int {
        let date = now.addingTimeInterval(-ago)
        let dir = root.appendingPathComponent(name)
        let state = state(workDir: workDir, updatedAt: date, size: stateSize)
        try write(state, to: dir.appendingPathComponent("state.json"), modified: date)
        let log = wire ?? self.wire
        try write(log, to: dir.appendingPathComponent("agents/main/wire.jsonl"), modified: date)
        return state.count + log.count
    }

    private func line(_ id: String, _ dir: String, workDir: String? = nil) -> String {
        "{\"sessionId\":\"\(id)\",\"sessionDir\":\"\(dir)\"\(workDir.map { ",\"workDir\":\"\($0)\"" } ?? "")}\n"
    }

    private func writeIndex(_ text: String) throws {
        try write(Data(text.utf8), to: root.appendingPathComponent("session_index.jsonl"))
    }

    /// Session directories are named "/<name>" in these indexes and found
    /// under `root`, as a host's paths are found in its mirror.
    private func discover(
        budget: BoundedRead.Budget = BoundedRead.Budget(bytes: KimiMonitor.passBytes),
        liveCounts: [String: Int]? = nil, tool: AgentTool = .kimiCode
    ) -> [AgentSession] {
        KimiMonitor.discover(
            root: root, liveCounts: liveCounts, now: now, tool: tool,
            locate: { URL(fileURLWithPath: root.path + $0) }, budget: budget)
    }

    /// An index as long as any read of it, every id in it naming one
    /// directory, whose state.json is as large as one that is read at all.
    /// The pass used to parse that file once per id. It is read once, it is
    /// one row, and the sessions beside it are read as ever.
    @Test(arguments: [AgentTool.kimiCode, .bearCode])
    func anIndexFullOfIdsForOneDirectoryReadsItOnce(tool: AgentTool) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let flood = try addSession("f", workDir: "/tmp/flood", stateSize: BoundedRead.wholeFileLimit)
        var honest = 0
        for name in ["session_a", "session_b"] {
            honest += try addSession(name, workDir: "/tmp/\(name)")
        }
        // One honest line older than the flood, one newer.
        var index = line("session_a", "/session_a")
        let last = line("session_b", "/session_b")
        var ids = 0
        while index.utf8.count + 64 + last.utf8.count < ClaudeCodeMonitor.maxTailBytes {
            index += line("s\(ids)", "/f")
            ids += 1
        }
        try writeIndex(index + last)
        #expect(ids > 50_000)

        let budget = BoundedRead.Budget(bytes: KimiMonitor.passBytes)
        let sessions = discover(budget: budget, tool: tool)
        #expect(Set(sessions.map(\.projectName)) == ["flood", "session_a", "session_b"])
        #expect(sessions.count == 3)
        #expect(sessions.allSatisfy { $0.tool == tool && $0.status == .waitingInput(prompt: "") })
        #expect(KimiMonitor.passBytes - budget.remaining == flood + honest)
    }

    /// Two ids naming one directory are one session under two names. The
    /// row takes the id the directory is named for, which is the one the
    /// tool's hooks report, wherever its line sits; with no such line, the
    /// newest.
    @Test func twoIdsForOneDirectoryAreOneRow() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addSession("session_a", workDir: "/tmp/a")
        let own = line("session_a", "/session_a"), other = line("session_z", "/session_a")
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("session_a"))
        let linked = line("session_z", "/link")
        for index in [own + other, other + own, own + linked, linked + own] {
            try writeIndex(index)
            #expect(discover().map(\.id) == [StableID.uuid(for: "session_a")])
        }
        try writeIndex(line("session_y", "/session_a") + other)
        #expect(discover().map(\.id) == [StableID.uuid(for: "session_z")])
    }

    /// Other spellings of a directory, and links to it, are the same
    /// session. A directory of its own that links another's state file is
    /// not, and must not take that session's place, but the file is still
    /// read once.
    @Test func noSpellingOrLinkReadsAFileTwice() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let cost = try addSession("session_a", workDir: "/tmp/a", stateSize: 1 << 20)
        let fm = FileManager.default
        try fm.createSymbolicLink(
            at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("session_a"))
        for twin in ["twin1", "twin2"] {
            try fm.createDirectory(
                at: root.appendingPathComponent("\(twin)/agents/main"), withIntermediateDirectories: true)
            for file in ["state.json", "agents/main/wire.jsonl"] {
                try fm.linkItem(
                    at: root.appendingPathComponent("session_a/\(file)"),
                    to: root.appendingPathComponent("\(twin)/\(file)"))
            }
        }
        try writeIndex(line("session_a", "/session_a")
            + line("s1", "/session_a/") + line("s2", "//session_a") + line("s3", "/./session_a")
            + line("s4", "/link") + line("s5", "/twin1/../session_a")
            + line("twin1", "/twin1") + line("twin2", "/twin2"))
        let budget = BoundedRead.Budget(bytes: KimiMonitor.passBytes)
        let sessions = discover(budget: budget)
        #expect(Set(sessions.map(\.id)) == Set(["session_a", "twin1", "twin2"].map(StableID.uuid(for:))))
        #expect(sessions.count == 3)
        #expect(sessions.allSatisfy { $0.projectName == "a" && $0.status == .waitingInput(prompt: "") })
        #expect(KimiMonitor.passBytes - budget.remaining == cost)
    }

    /// The files' own dates and the process table come before the parse:
    /// a session last written before the window is not read at all, and a
    /// wire log only for a session that may be live and moved lately.
    @Test func whatCannotMatterIsNotRead() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = KimiMonitor.staleAfter, window = KimiMonitor.discoveryWindow
        try addSession("old", workDir: "/tmp/live", ago: window + 60)
        let quiet = try addSession("quiet", workDir: "/tmp/live", ago: stale + 60)
        let closed = try addSession("closed", workDir: "/tmp/closed")
        try writeIndex(line("old", "/old") + line("quiet", "/quiet") + line("closed", "/closed"))
        let budget = BoundedRead.Budget(bytes: KimiMonitor.passBytes)
        let sessions = discover(budget: budget, liveCounts: ["/tmp/live": 1])
        #expect(sessions.count == 2)
        #expect(sessions.allSatisfy { $0.status == .idle })
        #expect(KimiMonitor.passBytes - budget.remaining == quiet + closed - 2 * wire.count)
    }

    /// No more than `maxSessions` are examined, whatever the index names:
    /// one that may be live first, however long it has been still, and
    /// then the newest. A directory with no session in it takes no place.
    @Test func theNewestAndTheLiveAreExaminedFirst() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = KimiMonitor.maxSessions
        try addSession("waiting", workDir: "/tmp/waiting", ago: 7 * 60 * 60)
        var index = line("waiting", "/waiting", workDir: "/tmp/waiting")
        for number in 0..<(limit + 20) {
            // The oldest have the newest lines.
            try addSession("s\(number)", workDir: "/tmp/s\(number)", ago: TimeInterval(60 + number))
            index += line("s\(number)", "/s\(number)", workDir: "/tmp/s\(number)")
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("empty\(number)"), withIntermediateDirectories: true)
            index += line("e\(number)", "/empty\(number)", workDir: "/tmp/waiting")
        }
        try writeIndex(index)
        let sessions = discover(liveCounts: ["/tmp/waiting": 1])
        #expect(Set(sessions.map(\.projectName))
            == Set(["waiting"] + (0..<(limit - 1)).map { "s\($0)" }))
        #expect(sessions.first { $0.projectName == "waiting" }?.processAlive == true)
    }

    /// Looking for a directory is cheap, but not free, and an index holds
    /// tens of thousands of names. The newest are looked for, each once,
    /// in the index's order.
    @Test func onlySoManyDirectoriesAreLookedFor() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addSession("session_a", workDir: "/tmp/a")
        let names = (0..<(KimiMonitor.maxDirectories + 100)).map { "/gone/\($0)" }
        let index = names.enumerated().map { line("s\($0.offset)", $0.element) }.joined()
        try writeIndex(index + line("again", names[names.count - 1]) + line("session_a", "/session_a"))
        var looked: [String] = []
        let sessions = KimiMonitor.discover(root: root, now: now, locate: { path in
            looked.append(path)
            return URL(fileURLWithPath: root.path + path)
        })
        #expect(sessions.map(\.projectName) == ["a"])
        #expect(looked == names.suffix(KimiMonitor.maxDirectories - 1) + ["/session_a"])
    }

    /// Past the budget a session keeps its row, with what its index line
    /// and its files' dates say: not looked at is not gone. A smaller file
    /// after one that did not fit is still read.
    @Test func aSessionPastTheBudgetKeepsItsRow() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let small = try addSession("small", workDir: "/tmp/small", ago: 200)
        try addSession("big", workDir: "/tmp/moved", ago: 100, stateSize: 1 << 20)
        try writeIndex(line("small", "/small") + line("big", "/big", workDir: "/tmp/big"))

        let budget = BoundedRead.Budget(bytes: small + wire.count)
        let sessions = discover(budget: budget, liveCounts: ["/tmp/small": 1, "/tmp/big": 1])
        let big = try #require(sessions.first { $0.id == StableID.uuid(for: "big") })
        #expect(big.projectName == "big")
        #expect(big.processAlive)
        #expect(abs(big.lastActivityAt.timeIntervalSince(now.addingTimeInterval(-100))) < 1)
        #expect(sessions.first { $0.projectName == "small" }?.status == .waitingInput(prompt: ""))
        #expect(budget.remaining == 0)

        // With nothing left at all, every one is listed by its recency, one
        // too new to have a wire log included: its state file's date is all
        // there is to go by.
        try addSession("new", workDir: "/tmp/new", ago: 50)
        try FileManager.default.removeItem(at: root.appendingPathComponent("new/agents"))
        try writeIndex(["small", "big", "new"].map { line($0, "/\($0)", workDir: "/tmp/\($0)") }.joined())
        let none = discover(budget: BoundedRead.Budget(bytes: 0), liveCounts: ["/tmp/big": 1])
        #expect(Set(none.map(\.projectName)) == ["small", "big", "new"])
        #expect(none.first { $0.projectName == "big" }?.status == .working(activity: "Working…"))
    }

    /// A long wire log costs what was read of its end, not its length, and
    /// one whose end holds no whole record costs the most a tail reads.
    @Test func aWireLogCostsItsTail() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let record = Data("{\"type\":\"usage.record\"}\n".utf8)
        var long = Data()
        while long.count < 8 << 20 { long.append(record) }
        let state = try addSession("long", workDir: "/tmp/long", wire: long) - long.count
        try writeIndex(line("long", "/long"))
        let budget = BoundedRead.Budget(bytes: KimiMonitor.passBytes)
        #expect(discover(budget: budget).map(\.status) == [.waitingInput(prompt: "")])
        let spent = KimiMonitor.passBytes - budget.remaining - state
        #expect(spent > 0 && spent <= ClaudeCodeMonitor.tailBytes)

        try addSession("long", workDir: "/tmp/long", wire: Data(repeating: 0x61, count: 8 << 20))
        let unread = BoundedRead.Budget(bytes: KimiMonitor.passBytes)
        #expect(discover(budget: unread).map(\.status) == [.working(activity: "Working…")])
        #expect(KimiMonitor.passBytes - unread.remaining == state + ClaudeCodeMonitor.maxTailBytes)
    }
}

// MARK: - Databases

/// A clock for a budget that moves only as a test says: by `step` each time
/// it is looked at, and by whatever a stand-in for slow work adds.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private let step: UInt64
    private var time: UInt64 = 1

    init(step: TimeInterval = 0) {
        self.step = UInt64(step * 1_000_000_000)
    }

    func budget(_ seconds: TimeInterval) -> SQLiteSnapshot.Budget {
        SQLiteSnapshot.Budget(seconds: seconds) {
            self.lock.withLock {
                self.time += self.step
                return self.time
            }
        }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { time += UInt64(seconds * 1_000_000_000) }
    }

    var elapsed: TimeInterval {
        lock.withLock { TimeInterval(time) / 1_000_000_000 }
    }
}

private func isOverBudget<T>(_ outcome: SQLiteSnapshot.Outcome<T>) -> Bool {
    if case .overBudget = outcome { return true }
    return false
}

private func makeDatabase(at url: URL, _ sql: String, blobs: [(sql: String, blob: Data)] = []) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    for (sql, blob) in blobs {
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
        blob.withUnsafeBytes { bytes in
            _ = sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil)
            #expect(sqlite3_step(statement) == SQLITE_DONE)
        }
        sqlite3_finalize(statement)
    }
}

/// What the databases of one pass may cost: time, whatever it is spent on,
/// shared by all of them, and the bytes one connection hands over.
@MainActor
struct SQLiteBudgetTests {
    private let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("sqlite-budget-\(UUID().uuidString)")

    private func makeTable(_ name: String = "state.db") throws -> String {
        let url = dir.appendingPathComponent(name)
        try makeDatabase(at: url, "CREATE TABLE t(x); INSERT INTO t VALUES (1), (2), (3);")
        return url.path
    }

    /// Every row of one short query, as a reader's nested query takes them.
    private func rows(_ db: OpaquePointer, _ sql: String, _ budget: SQLiteSnapshot.Budget) -> Int? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        var cursor = SQLiteSnapshot.Cursor(budget)
        while SQLiteSnapshot.nextRow(statement, &cursor) {}
        return cursor.rows
    }

    /// A reader that runs one short query after another and works on what
    /// each returns is never inside a statement long enough for SQLite to
    /// look at the clock. Its own work counts, and it is stopped at the
    /// next row it asks for.
    @Test func workBetweenShortQueriesIsOnTheClock() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try makeTable()
        let clock = TestClock()
        let budget = clock.budget(1)
        var worked = 0
        let outcome = SQLiteSnapshot.outcome(dbPath: path, tables: ["t"], budget: budget) { db -> Int? in
            for _ in 0..<1000 where (rows(db, "SELECT x FROM t LIMIT 1", budget) ?? 0) > 0 {
                worked += 1
                clock.advance(0.1)
            }
            return worked
        }
        #expect(isOverBudget(outcome))
        #expect(worked == 10)

        // The same within the budget is an answer.
        let enough = clock.budget(200)
        #expect(SQLiteSnapshot.read(dbPath: path, tables: ["t"], budget: enough) { rows($0, "SELECT x FROM t", enough) } == 3)
    }

    /// The next database starts with what the last one left, and is not
    /// opened when that is nothing.
    @Test func everyDatabaseOfAPassSharesItsTime() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = TestClock()
        let budget = clock.budget(3)
        var opened = 0, read = 0, given = 0
        for number in 0..<20 {
            let outcome = SQLiteSnapshot.outcome(
                dbPath: try makeTable("\(number).db"), tables: ["t"], budget: budget
            ) { _ -> Bool? in
                opened += 1
                clock.advance(0.8)
                return true
            }
            if outcome.value == true { read += 1 }
            if isOverBudget(outcome) { given += 1 }
        }
        #expect((opened, read, given) == (4, 3, 17))
        #expect(clock.elapsed < 3.3)
    }

    /// Text and blobs are counted across every statement on a connection.
    /// Each of these is well inside a statement's own cap.
    @Test func bytesAreCappedAcrossAConnection() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try makeTable()
        let each = 10_000_000, fit = SQLiteSnapshot.maxConnectionBytes / each
        func read(_ statements: Int) -> SQLiteSnapshot.Outcome<Int> {
            let budget = SQLiteSnapshot.Budget(seconds: 60)
            return SQLiteSnapshot.outcome(dbPath: path, tables: ["t"], budget: budget) { db in
                (0..<statements).reduce(0) { sum, _ in
                    sum + (rows(db, "SELECT zeroblob(\(each))", budget) ?? 0)
                }
            }
        }
        #expect(read(fit).value == fit)
        #expect(isOverBudget(read(fit + 1)))
        #expect(isOverBudget(read(10 * fit)))
    }

    /// A copy holds the same rows, so a read that ran out of time is not
    /// begun again on one. One that could not be read there still is.
    @Test func aSpentBudgetIsNotRetriedOnACopy() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try makeTable()
        for (cost, tries) in [(0.0, 2), (5.0, 1)] {
            let clock = TestClock()
            var tried = 0
            let outcome = SQLiteSnapshot.outcome(dbPath: path, tables: ["t"], budget: clock.budget(3)) { _ -> Int? in
                tried += 1
                clock.advance(cost)
                return nil
            }
            #expect(tried == tries)
            #expect(isOverBudget(outcome) == (cost > 0))
        }
    }

    /// Work inside work is counted once, and a wait taken off the clock not
    /// at all.
    @Test func timeIsCountedOnceAndWaitsAreNot() {
        let clock = TestClock()
        let budget = clock.budget(3)
        budget.timed {
            clock.advance(1)
            budget.timed { clock.advance(1) }
            budget.untimed { clock.advance(100) }
        }
        clock.advance(100)
        #expect(!budget.isSpent)
        budget.untimed { clock.advance(100) }
        budget.timed {
            clock.advance(0.9)
            #expect(!budget.isSpent)
            clock.advance(0.1)
            #expect(budget.isSpent)
        }
        #expect(budget.isSpent)
    }

    /// A loop that ended before its statement did says so, whether a cap
    /// stopped it or the file is broken.
    @Test func aLoopThatStoppedShortSaysSo() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = try makeTable()
        func cursor(_ sql: String) throws -> SQLiteSnapshot.Cursor {
            let budget = SQLiteSnapshot.Budget()
            return try #require(SQLiteSnapshot.read(dbPath: path, tables: ["t"], budget: budget) { db in
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
                defer { sqlite3_finalize(statement) }
                var cursor = SQLiteSnapshot.Cursor(budget)
                while SQLiteSnapshot.nextRow(statement, &cursor) {}
                return cursor
            })
        }
        let whole = try cursor("SELECT x FROM t")
        #expect(whole.rows == 3 && !whole.isCut && !whole.hasFailed)
        let tooLong = try cursor("SELECT CASE x WHEN 2 THEN zeroblob(\(Int(SQLiteSnapshot.maxValueBytes) + 1)) END FROM t")
        #expect(tooLong.rows == 1 && tooLong.isCut)
        let broken = try cursor("SELECT CASE x WHEN 2 THEN json(x || '{') END FROM t")
        #expect(broken.rows == 1 && broken.hasFailed && !broken.isCut)
    }
}

/// OpenCode's one database, which holds every session its owner has had.
@MainActor
struct OpenCodeBudgetTests {
    private let now = Date.now
    private let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("opencode-budget-\(UUID().uuidString)")

    private var database: URL { OpenCodeMonitor.defaultDBPath(home: home) }

    private func millis(_ ago: TimeInterval) -> Int {
        Int(now.addingTimeInterval(-ago).timeIntervalSince1970 * 1000)
    }

    /// Ordinary tables holding `sessions` rows that all name one session,
    /// so that each of them leads to the same parts. `directory` and `ago`
    /// are SQL for row `i`.
    private func makeDatabase(sessions: Int, directory: String, ago: String = "60", parts: String) throws {
        try SwarmBarTests.makeDatabase(at: database, """
            CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT);
            CREATE TABLE message(id TEXT, session_id TEXT, time_created INTEGER);
            CREATE TABLE part(id TEXT, message_id TEXT, data TEXT);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(sessions))
              INSERT INTO session SELECT 's1', \(directory), 't', 1, \(millis(0)) - 1000 * (\(ago)), NULL FROM n;
            INSERT INTO message VALUES ('m1', 's1', 1);
            \(parts)
            """)
    }

    /// Twenty parts of about `bytes` each, a JSON array of zeros apiece,
    /// which is as slow to parse as JSON gets for its size.
    private func largeParts(_ bytes: Int) -> String {
        """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20)
          INSERT INTO part SELECT 'p' || i, 'm1',
            '{"type":"tool","a":[' || replace(hex(zeroblob(\(bytes / 2))), '00', '0,') || '0]}' FROM n;
        """
    }

    private func read(_ budget: SQLiteSnapshot.Budget) -> SQLiteSnapshot.Outcome<[AgentSession]> {
        OpenCodeReader.read(dbPath: database.path, liveDirectories: nil, now: now, budget: budget)
    }

    /// Sessions that each lead to ten megabytes of JSON, a gigabyte between
    /// them, out of a database a helper would ship. Every query is short,
    /// so nothing ever interrupted this: it ran for as long as the parsing
    /// took. Now it is given up at the bytes one connection may hand over,
    /// or at its time, whichever is first.
    @Test func manySessionsOfLargeJSONAreGivenUp() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try makeDatabase(sessions: 100, directory: "'/tmp/p' || i", parts: largeParts(500_000))
        #expect(isOverBudget(read(SQLiteSnapshot.Budget(seconds: 600))))

        // A fiftieth of a second for every row: the list takes two of the
        // three seconds and the parts of two or three sessions the rest,
        // long before the bytes run out. It stops there, not at the end of
        // the hundred.
        let clock = TestClock(step: 0.02)
        #expect(isOverBudget(read(clock.budget(3))))
        #expect((3..<3.2).contains(clock.elapsed))

        // And by this Mac's own clock.
        let started = ContinuousClock.now
        #expect(isOverBudget(read(SQLiteSnapshot.Budget(seconds: 0.2))))
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    /// A list of sessions that stopped at the most one statement hands over
    /// may have left out the newest, so it is not taken for all there are.
    @Test func aListCutShortIsNotTakenForTheWhole() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let each = 4_000_000, fit = SQLiteSnapshot.maxResultBytes / each
        for (sessions, isWhole) in [(fit, true), (fit + 1, false)] {
            try? FileManager.default.removeItem(at: home)
            try makeDatabase(sessions: sessions, directory: "'/tmp/' || printf('%.*c', \(each), 'x')", parts: "")
            let outcome = read(SQLiteSnapshot.Budget(seconds: 600))
            #expect(outcome.value?.count == (isWhole ? sessions : nil))
            #expect(isOverBudget(outcome) != isWhole)
        }
    }

    /// The same database costs one look when only one of those sessions can
    /// have a status: the newest in its directory, where opencode runs.
    @Test func onlySessionsWhoseStatusMattersAreLookedInto() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try makeDatabase(sessions: 200, directory: "'/tmp/p'", ago: "i", parts: largeParts(500_000))
        let ghosts = try #require(read(SQLiteSnapshot.Budget(seconds: 600)).value)
        #expect(ghosts.count == 200)
        #expect(ghosts.filter { $0.status != .idle }.map(\.lastActivityAt) == [ghosts.map(\.lastActivityAt).max()])

        try FileManager.default.removeItem(at: home)
        try makeDatabase(sessions: 200, directory: "'/tmp/p' || i", parts: largeParts(500_000))
        let closed = try #require(OpenCodeReader.read(
            dbPath: database.path, liveDirectories: ["/tmp/p7"], now: now,
            budget: SQLiteSnapshot.Budget(seconds: 600)).value)
        #expect(closed.count == 200)
        #expect(closed.filter(\.processAlive).map(\.projectName) == ["p7"])
    }

    /// Pasted images and long tool output are not what a status is read
    /// from, and are left unread, so sessions full of them cost next to
    /// nothing. The answer behind them is still found.
    @Test func partsTooLongToMatterCostNothing() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let long = OpenCodeReader.maxPartBytes + 100
        try makeDatabase(sessions: 10, directory: "'/tmp/p' || i", parts: """
            INSERT INTO part VALUES ('p0', 'm1', '{"type":"text","text":"Which one?"}');
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 19)
              INSERT INTO part SELECT 'p' || i, 'm1',
                '{"type":"file","url":"' || printf('%.*c', \(long), 'x') || '"}' FROM n;
            """)
        let sessions = try #require(read(SQLiteSnapshot.Budget(seconds: 600)).value)
        #expect(sessions.count == 10)
        #expect(sessions.allSatisfy { $0.status == .waitingInput(prompt: "Which one?") })
    }

    /// The newest sessions are the ones listed, however many there are and
    /// wherever they sit in the table: more old rows ahead of them than a
    /// statement hands over once left them out.
    @Test func theNewestSessionsAreListedWhateverComesBeforeThem() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let old = SQLiteSnapshot.maxRows + 1, limit = OpenCodeReader.maxSessions
        try makeDatabase(
            sessions: old + limit + 50, directory: "'/tmp/p' || i",
            ago: "CASE WHEN i <= \(old) THEN 100000 ELSE \(old + limit + 50) - i END", parts: "")
        let sessions = try #require(read(SQLiteSnapshot.Budget(seconds: 600)).value)
        #expect(Set(sessions.map(\.projectName)) == Set((0..<limit).map { "p\(old + limit + 50 - $0)" }))
    }

    /// A database given up is not a tool with no sessions, and one that is
    /// not there still is.
    @Test func theMonitorSaysWhenItDidNotLook() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        func discover(_ budget: SQLiteSnapshot.Budget) -> [AgentSession]? {
            var context = DiscoveryContext(
                home: home, processes: table("opencode", home: home),
                locate: { URL(fileURLWithPath: $0) }, screen: { _ in nil })
            context.databaseBudget = budget
            return OpenCodeMonitor.discover(now: now, context: context)
        }
        #expect(discover(SQLiteSnapshot.Budget())?.isEmpty == true)
        try makeDatabase(sessions: 1, directory: "'/tmp/p'", parts: "")
        #expect(discover(SQLiteSnapshot.Budget())?.count == 1)
        #expect(discover(SQLiteSnapshot.Budget(seconds: 0)) == nil)
    }
}

/// A host's process table holding one process, in /tmp/p, with the presence
/// locks of `conversations` open. `home` stands at the root of its mirror.
private func table(_ comm: String, home: URL, conversations: [String] = []) -> RemoteProcessFacts {
    RemoteProcessFacts(
        processes: [RemoteProcessRecord(
            pid: 7, ppid: 1, user: "a", comm: comm, args: comm, cwd: "/tmp/p", tty: "", pane: nil,
            open: conversations.map { "/.gemini/antigravity-cli/presence/\($0).lock" },
            openFailed: false, screen: nil)],
        failed: false, mirror: RemoteMirror(root: home))
}

/// A step's metadata as agy frames a tool call in it.
private func agyCall(_ tool: String, _ json: String) -> Data {
    var data = Data([0x12, UInt8(tool.utf8.count)]) + Data(tool.utf8) + Data([0x1A])
    var length = json.utf8.count
    while length >= 0x80 {
        data.append(UInt8(length & 0x7F) | 0x80)
        length >>= 7
    }
    data.append(UInt8(length))
    return data + Data(json.utf8)
}

/// Antigravity's databases, one for every conversation a home has open.
@MainActor
struct AntigravityBudgetTests {
    private let now = Date.now
    private let userHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("agy-budget-\(UUID().uuidString)")

    private var home: URL { AntigravityReader.defaultHome(userHome: userHome) }
    private nonisolated static let gate = "Allow this?\n> 1. Yes, allow\n  2. No, deny\n\n  ↑/↓ Navigate · enter Select"

    private func path(_ id: String) -> URL {
        AntigravityConversation.conversationPath(home: home, conversationID: id)
    }

    /// A conversation held at a gate for `command`, last written `ago`
    /// before now, behind `settled` steps that are over. `later` are
    /// unsettled steps after it, by their metadata.
    private func addConversation(
        _ id: String, command: String = "ls", ago: TimeInterval = 0, settled: Int = 0, later: [Data] = []
    ) throws {
        let insert = "INSERT INTO steps(status, metadata) VALUES (9, ?)"
        try makeDatabase(at: path(id), """
            CREATE TABLE steps(idx INTEGER PRIMARY KEY, status INTEGER, metadata BLOB);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(settled))
              INSERT INTO steps SELECT i, 3, NULL FROM n WHERE \(settled) > 0;
            """, blobs: ([agyCall("run_command", "{\"CommandLine\":\"\(command)\"}")] + later).map { (insert, $0) })
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-ago)], ofItemAtPath: path(id).path)
    }

    private func discover(
        live: [String: Int], budget: SQLiteSnapshot.Budget, screen: (Int) -> String? = { _ in Self.gate }
    ) -> [AgentSession] {
        AntigravityMonitor.discover(
            home: home, live: live, transcript: { _ in nil }, screen: screen, cwd: { _ in "/tmp/p" },
            now: now, budget: budget)
    }

    private func approvable(_ sessions: [AgentSession]) -> [AgentSession] {
        sessions.filter {
            if case .waitingApproval(let prompt) = $0.status { return prompt.offersApprove }
            return false
        }
    }

    /// Many live conversations, each with a database that takes a second or
    /// so of a three second budget. Each used to get three seconds of its
    /// own. The pass ends inside the one budget; the newest are read; and
    /// every other one still has its row, alive, saying it was not looked
    /// at, with nothing to approve though its gate is on screen.
    @Test func manyLiveConversationsShareOneBudget() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        let count = 40
        for number in 0..<count {
            try addConversation("c\(number)", command: "echo \(number)", ago: TimeInterval(60 * number), settled: 1500)
        }
        // Ten milliseconds each time the clock is looked at, which is every
        // row and every hundred steps of the machine reading them.
        let clock = TestClock(step: 0.01)
        let sessions = discover(
            live: Dictionary(uniqueKeysWithValues: (0..<count).map { ("c\($0)", 100 + $0) }),
            budget: clock.budget(3))
        #expect(clock.elapsed < 3.2)
        #expect(sessions.count == count)
        #expect(sessions.allSatisfy { $0.processAlive && $0.pid != nil })

        let read = approvable(sessions)
        #expect((1...6).contains(read.count))
        #expect(read.map(\.status) == (0..<read.count).map { .waitingApproval(command: ApprovalPrompt("run_command echo \($0)")) })
        let left = sessions.dropFirst(read.count)
        #expect(left.count == count - read.count)
        #expect(left.allSatisfy { $0.status == .working(activity: AntigravityMonitor.notLookedAt) })
        // Dated by its files, not by now, which would sort it first.
        #expect(abs(try #require(sessions.last).lastActivityAt.timeIntervalSince(
            now.addingTimeInterval(TimeInterval(-60 * (count - 1))))) < 1)
    }

    /// The same with databases that would each take more than the whole
    /// budget: the first uses it up, unread, and the pass is over.
    @Test func databasesThatEachWantTheWholeBudgetShareIt() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        for number in 0..<10 { try addConversation("c\(number)", settled: 30_000) }
        let clock = TestClock(step: 0.01)
        let sessions = discover(
            live: Dictionary(uniqueKeysWithValues: (0..<10).map { ("c\($0)", 100 + $0) }),
            budget: clock.budget(3))
        #expect((3..<3.2).contains(clock.elapsed))
        #expect(sessions.count == 10)
        #expect(sessions.allSatisfy {
            $0.processAlive && $0.status == .working(activity: AntigravityMonitor.notLookedAt)
        })
    }

    /// However little each costs, no more than `maxConversations` are
    /// looked into, the newest, and the rest keep their rows.
    @Test func aPassLooksIntoOnlySoManyConversations() {
        let count = AntigravityMonitor.maxConversations + 20
        let history = Dictionary(uniqueKeysWithValues: (0..<count).map { number in
            ("c\(number)", AntigravityReader.HistoryEntry(
                workspace: "/tmp/p\(number)", prompt: "", sentAt: now.addingTimeInterval(TimeInterval(-number))))
        })
        var looked: [String] = []
        let sessions = AntigravityMonitor.discover(
            home: home, live: history.mapValues { _ in 7 }, history: history,
            transcript: { url in
                looked.append(url.pathComponents[url.pathComponents.count - 4])
                return nil
            },
            screen: { _ in nil }, now: now)
        #expect(looked == (0..<AntigravityMonitor.maxConversations).map { "c\($0)" })
        #expect(sessions.count == count)
        #expect(sessions.filter { $0.status == .working(activity: AntigravityMonitor.notLookedAt) }.count == 20)
    }

    /// iTerm2 can take as long as it likes to hand over a screen, and that
    /// is no conversation's doing.
    @Test func waitingForATerminalIsNotOnTheClock() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        for number in 0..<5 { try addConversation("c\(number)") }
        let clock = TestClock()
        let sessions = discover(
            live: Dictionary(uniqueKeysWithValues: (0..<5).map { ("c\($0)", $0 + 1) }), budget: clock.budget(3),
            screen: { _ in
                clock.advance(2)
                return Self.gate
            })
        #expect(approvable(sessions).count == 5)
    }

    /// A conversation that is waiting comes before the ones that are over,
    /// however long that history is.
    @Test func liveConversationsAreReadBeforeEndedOnes() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        try addConversation("live", settled: 200)
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        try makeDatabase(at: URL(fileURLWithPath: AntigravityReader.databasePath(home: home)), """
            CREATE TABLE conversation_summaries(conversation_id text, title text, preview text, workspace_uris text,
              status text, not_fully_idle numeric, killed numeric, parent_conversation_id text, last_modified_time datetime);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 600)
              INSERT INTO conversation_summaries SELECT 'e' || i, '', '', '[]', '', 0, 1, '', '\(stamp)' FROM n;
            """)
        func discover(_ seconds: TimeInterval) -> [AgentSession] {
            var context = DiscoveryContext(
                home: userHome, processes: table("agy", home: userHome, conversations: ["live"]),
                locate: { URL(fileURLWithPath: $0) }, screen: { _ in Self.gate })
            context.databaseBudget = TestClock(step: 0.01).budget(seconds)
            return AntigravityMonitor.discover(now: now, context: context)
        }
        let short = discover(2)
        #expect(approvable(short).count == 1 && short.count == 1)
        // With time for both, the live one is never among those cut.
        let long = discover(600)
        #expect(approvable(long).count == 1)
        #expect(long.count == AntigravityMonitor.maxSessions)
    }

    /// A history of every conversation there has been is not dated row by
    /// row to find the few that count. Which those are is the column's own
    /// day, a day early, whichever way it is spelled and in any zone.
    @Test func onlyRecentConversationsAreReadFromTheHistory() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        func stamp(_ hours: Double, zone: String = "GMT", _ format: String = "yyyy-MM-dd'T'HH:mm:ssXXX") -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: zone)
            formatter.dateFormat = format
            return formatter.string(from: now.addingTimeInterval(-hours * 3600))
        }
        let path = AntigravityReader.databasePath(home: home)
        try makeDatabase(at: URL(fileURLWithPath: path), """
            CREATE TABLE conversation_summaries(conversation_id text, title text, preview text, workspace_uris text,
              status text, not_fully_idle numeric, killed numeric, parent_conversation_id text, last_modified_time datetime);
            INSERT INTO conversation_summaries VALUES
              ('west', '', '', '[]', '', 0, 0, '', '\(stamp(7.9, zone: "Pacific/Pago_Pago"))'),
              ('east', '', '', '[]', '', 0, 0, '', '\(stamp(7.9, zone: "Pacific/Kiritimati"))'),
              ('shell', '', '', '[]', '', 0, 0, '', '\(stamp(7.9, "yyyy-MM-dd HH:mm:ss"))'),
              ('old', '', '', '[]', '', 0, 0, '', '\(stamp(80))'),
              ('older', '', '', '[]', '', 0, 0, '', '\(stamp(80, "yyyy-MM-dd HH:mm:ss"))');
            """)
        let since = now.addingTimeInterval(-AntigravityMonitor.discoveryWindow)
        #expect(Set(AntigravityReader.rows(dbPath: path, since: since).map(\.conversationID)) == ["west", "east", "shell"])
        #expect(AntigravityReader.rows(dbPath: path).count == 5)
        let context = DiscoveryContext(
            home: userHome, processes: table("agy", home: userHome), locate: { URL(fileURLWithPath: $0) }, screen: { _ in nil })
        #expect(AntigravityMonitor.discover(now: now, context: context).count == 3)
    }

    /// One call that can be read is the only one waiting only when every
    /// unsettled step was. More of them than are read, or a file that
    /// breaks partway through, may hold the call the gate is for.
    @Test func stepsLeftUnreadAreNotTakenForNone() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        let shown = ApprovalPrompt("run_command ls")
        func prompt(_ id: String) -> ApprovalPrompt? {
            let look = AntigravityConversation.look(
                dbPath: path(id).path, budget: SQLiteSnapshot.Budget(seconds: 600))
            return (look.value ?? nil)?.prompt
        }
        let filler = Data(repeating: 0x20, count: AntigravityConversation.maxMetadataBytes / 2)
        try addConversation("whole", later: [filler])
        #expect(prompt("whole") == shown)
        try addConversation("long", later: [filler, filler])
        #expect(try #require(prompt("long")).offersApprove == false)

        // One step to a page. With the last page overwritten the first two
        // steps still read, and must not be taken for all there are.
        let hidden = agyCall("run_command", "{\"CommandLine\":\"\(String(repeating: "h", count: 3000))\"}")
        try addConversation("broken", later: [Data(repeating: 0x20, count: 3500), hidden])
        #expect(try #require(prompt("broken")).offersApprove == false)
        var file = try Data(contentsOf: path("broken"))
        let page = try #require(file.range(of: Data(repeating: UInt8(ascii: "h"), count: 3000))).lowerBound / 4096
        file.replaceSubrange((page * 4096)..<((page + 1) * 4096), with: Data(count: 4096))
        try file.write(to: path("broken"))
        #expect(prompt("broken") == nil)
    }

    /// At press time there is one read, on a small budget of its own.
    @Test func aPressReadsWithItsOwnBudget() throws {
        defer { try? FileManager.default.removeItem(at: userHome) }
        try addConversation("c1", command: "make test")
        let shown = ApprovalPrompt("run_command make test")
        let pending = AntigravityConversation.pending(dbPath: path("c1").path)
        #expect(AntigravityAnswerCheck.mayAnswer(shown: shown, screen: Self.gate, pending: pending))
        #expect(SQLiteSnapshot.pressTimeBudget < SQLiteSnapshot.timeBudget)
        // Not read in time is no evidence, and answers nothing.
        let late = AntigravityConversation.look(dbPath: path("c1").path, budget: SQLiteSnapshot.Budget(seconds: 0))
        #expect(isOverBudget(late))
        #expect(!AntigravityAnswerCheck.mayAnswer(shown: shown, screen: Self.gate, pending: late.value ?? nil))
    }
}

/// A watched host with one home built to cost as much as it can beside an
/// ordinary one, read in that order.
@MainActor
struct HomeBudgetTests {
    private let now = Date.now
    private let hostID = UUID()
    private let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("home-budget-\(UUID().uuidString)"))

    private func local(_ remote: String) throws -> URL {
        let url = try #require(mirror.local(remote))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    /// One OpenCode session, or `sessions` rows naming it, each leading to
    /// ten megabytes of parts when there is more than one.
    private func addOpenCode(home: String, sessions: Int = 1) throws {
        let millis = Int(now.timeIntervalSince1970 * 1000) - 60_000
        try makeDatabase(at: try local("\(home)/.local/share/opencode/opencode.db"), """
            CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT);
            CREATE TABLE message(id TEXT, session_id TEXT, time_created INTEGER);
            CREATE TABLE part(id TEXT, message_id TEXT, data TEXT);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(sessions))
              INSERT INTO session SELECT 's1', '\(home)/p', 't', \(millis), \(millis), NULL FROM n;
            INSERT INTO message VALUES ('m1', 's1', 1);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20)
              INSERT INTO part SELECT 'p' || i, 'm1',
                '{"type":"tool","output":"' || printf('%.*c', 500000, 'x') || '"}' FROM n WHERE \(sessions) > 1;
            """)
    }

    private func addKimi(home: String, ids: Int, stateSize: Int) throws {
        let iso = ISO8601DateFormatter().string(from: now)
        try Data(("{\"workDir\":\"\(home)/p\",\"updatedAt\":\"\(iso)\",\"pad\":\""
            + String(repeating: "x", count: stateSize) + "\"}").utf8)
            .write(to: try local("\(home)/.kimi-code/sessions/w/session_a/state.json"))
        let index = (0..<ids).map {
            "{\"sessionId\":\"session_\($0 == 0 ? "a" : "\($0)")\",\"sessionDir\":\"\(home)/.kimi-code/sessions/w/session_a\"}\n"
        }
        try Data(index.joined().utf8).write(to: try local("\(home)/.kimi-code/session_index.jsonl"))
    }

    private func conversation(_ id: String, home: String) -> String {
        "\(home)/.gemini/antigravity-cli/conversations/\(id).db"
    }

    /// Conversations each held at a gate, copies of one database.
    private func addConversations(_ ids: [String], home: String) throws {
        let first = try local(conversation(ids[0], home: home))
        try makeDatabase(
            at: first, "CREATE TABLE steps(idx INTEGER PRIMARY KEY, status INTEGER, metadata BLOB);",
            blobs: [("INSERT INTO steps(status, metadata) VALUES (9, ?)", agyCall("run_command", "{\"CommandLine\":\"ls\"}"))])
        for id in ids.dropFirst() {
            try FileManager.default.copyItem(at: first, to: try local(conversation(id, home: home)))
        }
    }

    private func processes(user: String, home: String, conversations: [String], pid: Int) -> [RemoteProcessRecord] {
        func record(_ pid: Int, _ comm: String, open: [String] = [], screen: String? = nil) -> RemoteProcessRecord {
            RemoteProcessRecord(
                pid: pid, ppid: 1, user: user, comm: comm, args: comm, cwd: "\(home)/p", tty: "",
                pane: nil, open: open, openFailed: false, screen: screen)
        }
        return [
            record(pid, "opencode"),
            record(pid + 1, "kimi-code"),
            record(pid + 2, "agy", open: conversations.map { "\(home)/.gemini/antigravity-cli/presence/\($0).lock" },
                   screen: "Allow this?\n> 1. Yes, allow\n  2. No, deny\n\n  ↑/↓ Navigate · enter Select"),
        ]
    }

    /// What one home costs is its own loss. The rows it was not read for
    /// are kept as they last were, never cleared as if they had ended, and
    /// none of them can be approved. The home after it is read in full.
    @Test func oneHomesCostIsNoOtherHomes() throws {
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let many = (0..<(AntigravityMonitor.maxConversations + 72)).map { "c\($0)" }
        try addOpenCode(home: "/home/a", sessions: 200)
        try addKimi(home: "/home/a", ids: 2000, stateSize: 4 << 20)
        try addConversations(many, home: "/home/a")
        try addOpenCode(home: "/home/b")
        try addKimi(home: "/home/b", ids: 1, stateSize: 10)
        try addConversations(["ask"], home: "/home/b")

        let snapshot = RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "example-host", system: "Linux", now: 0,
            homes: [RemoteHome(path: "/home/a", user: "a"), RemoteHome(path: "/home/b", user: "b")],
            files: (many.map { conversation($0, home: "/home/a") } + [conversation("ask", home: "/home/b")]).map {
                RemoteFileRecord(path: $0, size: 0, mtime: 0, created: nil, reset: false, chunks: [])
            },
            dirs: [], omitted: [], warnings: [],
            processes: processes(user: "a", home: "/home/a", conversations: many, pid: 100)
                + processes(user: "b", home: "/home/b", conversations: ["ask"], pid: 200),
            processesFailed: false)
        let result = RemoteDiscovery.discover(
            snapshot: snapshot, mirror: mirror, hostID: hostID, hostName: "example-host", now: now)
        func rows(_ tool: AgentTool, _ home: String) -> [AgentSession] {
            (result.sessions[tool] ?? []).filter { $0.remoteHome == home }
        }
        func offersApprove(_ row: AgentSession) -> Bool {
            if case .waitingApproval(let prompt) = row.status { return prompt.offersApprove }
            return false
        }

        #expect(rows(.kimiCode, "/home/a").count == 1)
        let conversations = rows(.antigravity, "/home/a")
        #expect(conversations.count == many.count && conversations.allSatisfy(\.processAlive))
        #expect(conversations.filter { $0.status == .working(activity: AntigravityMonitor.notLookedAt) }.count >= 72)
        #expect(!conversations.contains { $0.status == .idle })

        // A host's directory is taken for one, not looked for on this Mac:
        // under /home that alone cost 25 ms a row.
        #expect(result.sessions.values.joined().allSatisfy { $0.projectPath?.hasDirectoryPath == true })

        #expect(rows(.openCode, "/home/b").map(\.pid) == [200])
        #expect(rows(.kimiCode, "/home/b").map(\.pid) == [201])
        let ask = try #require(rows(.antigravity, "/home/b").first)
        #expect(offersApprove(ask) && result.vouched.contains(ask.id))

        // OpenCode in the first home was not looked at, and says so.
        #expect(rows(.openCode, "/home/a").isEmpty)
        #expect(result.frozenTools == ["/home/a": [.openCode]])
        #expect(result.unverifiedTools.isEmpty)
        #expect(result.warnings.contains { $0.contains("/home/a") && $0.contains("last reading") })
        let earlier = AgentSession(tool: .openCode, projectName: "p", status: .idle, host: "example-host")
        let carried = RemoteDiscovery.carryingFrozenHomes(
            result, previous: ["/home/a": [.openCode: [earlier]], "/home/b": [.openCode: [earlier]]])
        #expect(Set((carried.sessions[.openCode] ?? []).map(\.id))
            == Set([earlier.id] + rows(.openCode, "/home/b").map(\.id)))
        #expect(carried.read[earlier.id] == nil)
    }
}
