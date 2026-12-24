import Foundation
import Testing
@testable import SwarmBar

/// What one discovery pass over a home's rollouts may read, and what its
/// rows say of the ones it could not get to.
struct CodexPassBudgetTests {
    typealias Budget = CodexCellLedger.Budget
    private let mega = 1 << 20
    /// Moments after the records below were written.
    private static let now = ClaudeSessionParser.date("2026-08-01T10:05:00.000Z")!
    /// A clock that never moves, so nothing here depends on how fast a pass
    /// runs.
    private static let still: @Sendable () -> TimeInterval = { 0 }
    /// One that moves when a test says so.
    private final class Clock: @unchecked Sendable { var now: TimeInterval = 0 }

    /// A home whose sessions are written by `write`, given their directory.
    private func inHome<T>(_ write: (URL) throws -> Void, _ body: (URL) throws -> T) throws -> T {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-budget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".codex/sessions/2026/08/01")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try write(dir)
        return try body(home)
    }

    private func rollout(_ dir: URL, _ id: String, _ lines: [String], age: TimeInterval = 0) throws {
        let file = dir.appendingPathComponent(CodexOpenRolloutTests.name(id))
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        try date(file, age)
    }

    private func date(_ file: URL, _ age: TimeInterval) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Self.now.addingTimeInterval(-age)], ofItemAtPath: file.path)
    }

    /// A rollout of `size` bytes that is a hole up to one short record, an
    /// escalation nobody has answered.
    private func sparse(_ dir: URL, _ id: String, size: Int, age: TimeInterval = 0) throws {
        let file = dir.appendingPathComponent(CodexOpenRolloutTests.name(id))
        FileManager.default.createFile(
            atPath: file.path, contents: Data((CodexLines.meta(id: id, session: id) + "\n").utf8))
        let end = Data(("\n" + CodexLines.escalation("ls", id: "call_shown") + "\n").utf8)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(size))
        try handle.seek(toOffset: UInt64(size - end.count))
        try handle.write(contentsOf: end)
        try handle.close()
        try date(file, age)
    }

    /// One pass over `home`. `meanwhile` happens while the look for open
    /// files does.
    private func pass(
        _ home: URL, _ budget: Budget, open: [String]? = [], leftOut: [URL] = [], now: Date = CodexPassBudgetTests.now,
        meanwhile: @escaping @Sendable () -> Void = {}
    ) -> [UUID: AgentSession] {
        let rows = CodexMonitor.discover(
            now: now,
            context: DiscoveryContext(
                home: home,
                processes: CodexHoldersAsked(
                    answer: CodexHolders(open?.map(CodexOpenRolloutTests.name)), meanwhile: meanwhile),
                locate: { URL(fileURLWithPath: $0) }, screen: { _ in nil }, rolloutsLeftOut: leftOut),
            budget: budget)
        return Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func bytes(_ count: Int) -> Budget { Budget(bytes: count, uptime: Self.still) }

    private static let session = CodexOpenRolloutTests.session, sessionID = UUID(uuidString: session)!
    private static let other = CodexOpenRolloutTests.stranger, otherID = UUID(uuidString: other)!
    private static let child = CodexOpenRolloutTests.child

    /// Records the parser passes over: Codex writes them in bulk, and a tail
    /// that holds nothing else says nothing about its session.
    private func bulk(_ count: Int) -> [String] {
        Array(repeating: CodexLines.line(
            "event_msg", #"{"type":"token_count","note":""# + String(repeating: "x", count: 4000) + #""}"#),
              count: count / 4000)
    }

    /// Asked in a turn that opened further back than the tail reaches, with
    /// `reviewer` named there.
    private func askingBehindTheTail(_ id: String, reviewer: String) -> [String] {
        [CodexLines.meta(id: id, session: id)] + CodexLines.turn(reviewer: reviewer)
            + bulk(200_000) + [CodexLines.escalation("ls", id: "call_shown")]
    }

    /// Thousands of rollouts that cost their owner nothing each called for a
    /// 4 MB read, and then a scan, that no budget counted.
    @Test func thousandsOfRolloutsStayWithinTheBudget() throws {
        let count = 2000, budget = bytes(32 * mega)
        let ids = (0..<count).map { StableID.uuid(for: "sparse-\($0)") }
        let rows = try inHome({ dir in
            for id in ids { try sparse(dir, id.uuidString.lowercased(), size: 8 * mega) }
        }) { pass($0, budget) }
        #expect(budget.spent <= 32 * mega)
        #expect(Set(rows.keys) == Set(ids), "a session that was not read is still a session")
        // Each read takes 4 MB, so no more than eight can have been made.
        let prompts = rows.values.filter { $0.status.needsAttention }
        #expect(prompts.count <= 8)
        #expect(!rows.values.contains { $0.offersApprove })
        #expect(rows.values.filter { $0.status == .working(activity: CodexMonitor.unreadActivity) }.count
            == count - prompts.count)
    }

    /// Out of budget, a row never names an exact request: neither one whose
    /// turn was not read whole, nor one whose cells were not.
    @Test func aSpentBudgetNeverNamesAnExactRequest() throws {
        let short = [CodexLines.meta(id: Self.other, session: Self.other)] + CodexLines.turn()
            + [CodexLines.escalation("ls", id: "call_shown")]
        try inHome({ dir in
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"))
            try rollout(dir, Self.other, short)
        }) { home in
            // The short one's own text says a person is asked, budget or not,
            // but its cells were never read.
            let starved = pass(home, bytes(0))[Self.otherID]
            #expect(starved?.status.needsAttention == true)
            #expect(starved?.offersApprove == false)
            for allowance in [0, 1000, 100_000, 300_000] {
                let rows = pass(home, bytes(allowance))
                #expect(rows.count == 2)
                #expect(rows[Self.sessionID]?.offersApprove == false, "\(allowance) bytes")
            }
            // With the budget there, both are what they always were.
            let rows = pass(home, Budget(uptime: Self.still))
            #expect(rows[Self.sessionID]?.status == .waitingApproval(command: "ls"))
            #expect(rows[Self.otherID]?.status == .waitingApproval(command: "ls"))
        }
    }

    /// Codex's own reviewer answers a session under auto_review, and which
    /// one a session has is often named far back. Not having looked is no
    /// reason to tell the person an approval waits.
    @Test func aSpentBudgetRaisesNoAlertUnderAutoReview() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "auto_review"))
        }) { home in
            for allowance in [0, 1000, 100_000] {
                let row = pass(home, bytes(allowance))[Self.sessionID]
                #expect(row != nil)
                #expect(row?.status.needsAttention == false, "\(allowance) bytes")
            }
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.status
                == .runningTool(activity: "Running exec_command"))
        }
    }

    /// A tail of nothing but bulk records needs a longer read to say what
    /// its session is doing. Without it the row used to vanish, taking its
    /// alert history along.
    @Test func aSessionThatWasNotReadKeepsItsRow() throws {
        let busy = [CodexLines.meta(id: Self.session, session: Self.session)] + CodexLines.turn() + bulk(200_000)
        let resting = [CodexLines.meta(id: Self.other, session: Self.other)] + CodexLines.turn() + bulk(200_000)
        try inHome({ dir in
            try rollout(dir, Self.session, busy)
            try rollout(dir, Self.other, resting, age: CodexSessionParser.staleAfter + 60)
        }) { home in
            let starved = pass(home, bytes(0))
            #expect(starved[Self.sessionID]?.status == .working(activity: CodexMonitor.unreadActivity))
            #expect(starved[Self.otherID]?.status == .idle)
            let read = pass(home, Budget(uptime: Self.still))
            #expect(read[Self.sessionID]?.status.isActive == true)
            #expect(read[Self.sessionID]?.status != .working(activity: CodexMonitor.unreadActivity))
        }
    }

    /// Read once, a session keeps saying what it said while later passes
    /// have nothing left to read it with, but a request it showed is no
    /// longer proved the one on screen.
    @MainActor
    @Test func aRowNotReadAgainKeepsItsLastReading() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"))
            try rollout(dir, Self.other, [CodexLines.meta(id: Self.other, session: Self.other), CodexLines.ended])
        }) { home in
            let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
            var alerts = 0
            store.attentionAlertHandler = { _ in alerts += 1 }
            @MainActor func sync(_ budget: Budget) -> AgentSession? {
                store.sync(tool: .codex, sessions: Array(pass(home, budget).values))
                return store.sessions.first { $0.id == Self.sessionID }
            }
            /// More records land, the call still unanswered behind them.
            func grow() throws {
                let dir = home.appendingPathComponent(".codex/sessions/2026/08/01")
                for id in [Self.session, Self.other] {
                    let file = dir.appendingPathComponent(CodexOpenRolloutTests.name(id))
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data((bulk(id == Self.other ? 100_000 : 4000).joined(separator: "\n") + "\n").utf8))
                    try handle.close()
                    try date(file, 0)
                }
            }
            #expect(sync(Budget(uptime: Self.still))?.status == .waitingApproval(command: "ls"))
            // Answered from the row. Codex writes nothing until it has run.
            store.noteKeysAnswered(Self.sessionID, allow: true)
            let sent = store.sessions.first { $0.id == Self.sessionID }?.status

            try grow()
            let starved = pass(home, bytes(0))
            #expect(starved[Self.sessionID]?.status
                == .waitingApproval(command: .unreadable(CodexMonitor.notReadAgainReason)))
            #expect(starved[Self.otherID]?.status == .done(summary: "Tidied."))

            #expect(sync(bytes(0))?.status == sent)
            #expect(sync(Budget(uptime: Self.still))?.status == sent, "the answer sent must outlast a pass that read nothing")
            #expect(alerts == 1)
        }
    }

    /// What there is goes to the sessions written last, and to what the
    /// rows say before the ledger's long reads: a rollout of gigabytes being
    /// read for the first time must not cost every other session its state.
    @Test func theNewestRowsComeFirstAndTheLedgerLast() throws {
        let long = [CodexLines.meta(id: Self.child, session: Self.child)] + CodexLines.turn() + bulk(6 * mega)
            + [CodexLines.ended]
        try inHome({ dir in
            try rollout(dir, Self.child, long)
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"), age: 60)
            try rollout(dir, Self.other, askingBehindTheTail(Self.other, reviewer: "user"), age: 120)
        }) { home in
            // Enough for one of the two that ask.
            let one = pass(home, bytes(700_000))
            #expect(one[Self.sessionID]?.status == .waitingApproval(command: "ls"))
            #expect(one[Self.otherID]?.offersApprove == false)
        }
        // Enough for both, and not for the long one, which was written last.
        try inHome({ dir in
            try rollout(dir, Self.child, long)
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"), age: 60)
            try rollout(dir, Self.other, askingBehindTheTail(Self.other, reviewer: "user"), age: 120)
        }) { home in
            let both = bytes(3 * mega + 100_000)
            let rows = pass(home, both)
            #expect(rows[Self.sessionID]?.status == .waitingApproval(command: "ls"))
            #expect(rows[Self.otherID]?.status == .waitingApproval(command: "ls"))
            #expect(both.spent > 2 * mega, "the ledger has the rest")
        }
    }

    /// A rollout ending in one record longer than any tail is read through
    /// to find that out, once, not at every poll.
    @Test func aRolloutWithNoRecordInReachIsReadOnce() throws {
        let endless = [CodexLines.meta(id: Self.session, session: Self.session),
                       #"{"type":"x","note":""# + String(repeating: "x", count: 5 * mega) + #""}"#]
        try inHome({ dir in try rollout(dir, Self.session, endless) }) { home in
            // The ledger's own first read comes out of the way.
            _ = CodexCellLedger.mayHaveRunningCell(
                try #require(CodexMonitor.realPath(home.path).map {
                    URL(fileURLWithPath: $0 + "/.codex/sessions/2026/08/01/" + CodexOpenRolloutTests.name(Self.session))
                }), budget: Budget(uptime: Self.still))
            let first = Budget(uptime: Self.still), second = Budget(uptime: Self.still)
            #expect(pass(home, first).isEmpty)
            #expect(first.spent > 4 * mega)
            #expect(first.spent <= 8 * mega)
            #expect(pass(home, second).isEmpty)
            #expect(second.spent == 0)
        }
    }

    /// A file that cannot be opened for a moment (no descriptors left, say)
    /// has not been read. It was remembered as one with no record in reach,
    /// and since a rollout does not change while its prompt waits, the row
    /// that asked went and did not come back.
    @Test func aReadThatFailedIsTriedAgain() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent)
            try rollout(dir, Self.child, CodexOpenRolloutTests.asking() + [CodexLines.ended])
        }) { home in
            let files = [Self.session, Self.child].map {
                home.appendingPathComponent(".codex/sessions/2026/08/01/" + CodexOpenRolloutTests.name($0))
            }
            func passUnreadable() -> [UUID: AgentSession] {
                for file in files { chmod(file.path, 0) }
                defer { for file in files { chmod(file.path, 0o644) } }
                return pass(home, Budget(uptime: Self.still))
            }
            #expect(passUnreadable().isEmpty)
            let read = pass(home, Budget(uptime: Self.still))
            #expect(Set(read.keys) == [Self.sessionID])
            #expect(read[Self.sessionID]?.status == .waitingApproval(command: "ls"))
            #expect(read[Self.sessionID]?.projectName == "demo")

            // Known by then, it keeps its row through the same failure,
            // with nothing to approve.
            for file in files {
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data((bulk(4000)[0] + "\n").utf8))
                try handle.close()
                try date(file, 0)
            }
            let known = passUnreadable()
            #expect(Set(known.keys) == [Self.sessionID])
            #expect(known[Self.sessionID]?.projectName == "demo")
            #expect(known[Self.sessionID]?.status
                == .waitingApproval(command: .unreadable(CodexMonitor.notReadAgainReason)))
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.status == .waitingApproval(command: "ls"))
        }
    }

    /// Bytes do not bound time: a megabyte of two-byte records takes many
    /// times as long to read as one of real ones. A pass past its time
    /// stops reading, and says so the same way.
    @Test func aPassStopsWhenItsTimeIsUp() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"))
            try rollout(dir, Self.other, [CodexLines.meta(id: Self.other, session: Self.other), CodexLines.ended], age: 60)
        }) { home in
            let clock = Clock()
            let late = Budget(seconds: 5, uptime: { clock.now })
            #expect(late.hasTime)
            clock.now = 5.1
            #expect(!late.take(1))
            let rows = pass(home, late)
            #expect(rows.count == 2)
            #expect(rows.values.allSatisfy { $0.status == .working(activity: CodexMonitor.unreadActivity) })
            #expect(late.spent == 0)
            let inTime = Budget(seconds: 5, uptime: { 4.9 })
            #expect(pass(home, inTime)[Self.sessionID]?.status == .waitingApproval(command: "ls"))
        }
    }

    /// The time is for reading, and starts with it. It started with the pass,
    /// so on a Mac where the look for open files takes longer than that
    /// (lsof waits fifteen seconds on a share that cannot be reached) no pass
    /// ever read a rollout: a session waiting for an answer said "Still
    /// reading" for good, and nobody was told.
    @Test func aLookThatTakesLongLeavesThePassItsTime() throws {
        try inHome({ dir in try rollout(dir, Self.session, CodexOpenRolloutTests.parent) }) { home in
            let clock = Clock()
            let rows = pass(home, Budget(seconds: 5, uptime: { clock.now }), open: [Self.session]) { clock.now += 60 }
            #expect(rows[Self.sessionID]?.status == .waitingApproval(command: "ls"))
        }
    }

    /// Heads as an account can fill them: records of two bytes, in rollouts
    /// that all grow a little at every poll. Each head was read whatever the
    /// time, and every line of it tried as JSON, twice, so five hundred of
    /// them held up every other user of the host for forty seconds.
    @Test func headsOfTinyRecordsDoNotOutlastThePass() throws {
        let tiny = Array(repeating: "1", count: 16 << 10)
        try inHome({ dir in
            for index in 0..<100 { try rollout(dir, StableID.uuid(for: "tiny-\(index)").uuidString.lowercased(), tiny) }
        }) { home in
            let took = processorSeconds { _ = pass(home, Budget(seconds: 0.2)) }
            #expect(took < 3, "\(took) s")
        }
    }

    /// The shortest record Codex can write, with a payload of nothing.
    private static let shortest = CodexLines.line("event_msg", "{}")

    /// What a window costs to parse goes by the records in it, not its
    /// bytes, and a rollout of the shortest lines there are held every poll
    /// of its host for fifteen seconds, unchanged. So a window holds no more
    /// of them than one of Codex's own could, and what lies further back is
    /// out of its reach, as it is behind any other window.
    @Test func aWindowHoldsNoMoreRecordsThanARealOne() throws {
        let tiny = Array(repeating: "{}", count: 70_000)
        let asked = [CodexLines.meta(id: Self.session, session: Self.session)] + CodexLines.turn()
            + tiny + [CodexLines.escalation("ls", id: "call_shown")]
        try inHome({ dir in
            try rollout(dir, Self.session, asked)
            try rollout(dir, Self.other, [CodexLines.meta(id: Self.other, session: Self.other)] + CodexLines.turn() + tiny)
        }) { home in
            let rows = pass(home, Budget(uptime: Self.still))
            #expect(rows[Self.sessionID]?.status.needsAttention == true)
            #expect(rows[Self.sessionID]?.offersApprove == false)
            #expect(rows[Self.otherID] == nil, "nothing in reach says anything of it")
        }
        // The widest window full of the shortest records there can be.
        #expect(Self.shortest.utf8.count + 1 > CodexMonitor.minRecordBytes)
        let most = (ClaudeCodeMonitor.maxTailBytes - 2000) / (Self.shortest.utf8.count + 1)
        try inHome({ dir in
            try rollout(dir, Self.session, [CodexLines.meta(id: Self.session, session: Self.session)] + bulk(100_000)
                + CodexLines.turn() + Array(repeating: Self.shortest, count: most) + [CodexLines.escalation("ls", id: "call_shown")])
        }) { home in
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.status == .waitingApproval(command: "ls"))
        }
    }

    /// The same, as time: one rollout as wide as any window, of records as
    /// costly as its owner can make them. The last is one of Codex's own.
    /// Nine tenths of what those took was reading the time each was written,
    /// which only the one that gives the status is asked for.
    @Test func oneWideRolloutDoesNotOutlastThePass() throws {
        for line in ["1", "{}", #"{"a":{}}"#, Self.shortest] {
            try inHome({ dir in
                try rollout(dir, Self.session, [CodexLines.meta(id: Self.session, session: Self.session)]
                    + Array(repeating: line, count: 4 * mega / (line.utf8.count + 1)))
            }) { home in
                let took = processorSeconds { _ = pass(home, Budget(uptime: Self.still)) }
                #expect(took < 3, "\(line): \(took) s")
            }
        }
    }

    /// A rollout does not change while its prompt waits, and what it took to
    /// read the request, megabytes of its turn, was read and parsed again at
    /// every poll for as long as it did. So was one with nothing to say.
    @Test func anUnchangedRolloutIsReadOnce() throws {
        let silent = [CodexLines.meta(id: Self.other, session: Self.other)] + bulk(300_000)
        try inHome({ dir in
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"))
            try rollout(dir, Self.other, silent, age: 60)
        }) { home in
            let first = Budget(uptime: Self.still), second = Budget(uptime: Self.still)
            #expect(pass(home, first)[Self.sessionID]?.status == .waitingApproval(command: "ls"))
            #expect(first.spent > 500_000)
            let again = pass(home, second)
            #expect(second.spent == 0)
            #expect(again[Self.sessionID]?.status == .waitingApproval(command: "ls"))
            #expect(again[Self.otherID] == nil)
            // Nor does it take a pass any time, so one that has none left
            // still knows it.
            #expect(pass(home, Budget(seconds: 0, uptime: Self.still))[Self.sessionID]?.status
                == .waitingApproval(command: "ls"))
        }
    }

    /// What is kept is only what the file alone decides. A session at work
    /// goes idle without writing a word, and a request that a pass could not
    /// read back to its turn's start is there for the next one to read.
    @Test func whatIsKeptIsOnlyWhatTheFileDecides() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, askingBehindTheTail(Self.session, reviewer: "user"))
            try rollout(dir, Self.other, [CodexLines.meta(id: Self.other, session: Self.other)] + CodexLines.turn())
        }) { home in
            // Its cells read, all that is left to pay for is the wide read.
            let file = try #require(CodexMonitor.realPath(
                home.path + "/.codex/sessions/2026/08/01/" + CodexOpenRolloutTests.name(Self.session)))
            _ = CodexCellLedger.mayHaveRunningCell(URL(fileURLWithPath: file), budget: Budget(uptime: Self.still))
            let short = pass(home, bytes(1000))
            #expect(short[Self.sessionID]?.offersApprove == false)
            #expect(short[Self.otherID]?.status == .working(activity: "Working…"))
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.status == .waitingApproval(command: "ls"))

            let later = Self.now.addingTimeInterval(CodexSessionParser.staleAfter + 60)
            let rows = pass(home, Budget(uptime: Self.still), now: later)
            #expect(rows[Self.otherID]?.status == .idle)
            #expect(rows[Self.sessionID]?.status == .waitingApproval(command: "ls"), "nothing answers a prompt but a person")
        }
    }

    /// A request that has not changed is still the only one only if no other
    /// thread has started asking, and a rollout whose head there was no time
    /// to read may be another thread of any session.
    @Test func anUnreadThreadBlocksARequestThatHasNotChanged() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent)
            try rollout(dir, Self.other, [CodexLines.meta(id: Self.other, session: Self.other), CodexLines.ended], age: 60)
        }) { home in
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.offersApprove == true)
            #expect(pass(home, Budget(seconds: 0, uptime: Self.still))[Self.sessionID]?.offersApprove == true)
            let handle = try FileHandle(forWritingTo: home.appendingPathComponent(
                ".codex/sessions/2026/08/01/" + CodexOpenRolloutTests.name(Self.other)))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((CodexLines.ended + "\n").utf8))
            try handle.close()
            #expect(pass(home, Budget(seconds: 0, uptime: Self.still))[Self.sessionID]?.offersApprove == false)
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.offersApprove == true)
        }
    }

    /// A head there was no time for is not read, and says nothing of its
    /// rollout: neither that it names no session nor, later, that it did not.
    @Test func aHeadIsNotReadOnceTheTimeIsUp() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, [CodexLines.meta(id: Self.session, session: Self.session), CodexLines.ended])
        }) { home in
            let late = pass(home, Budget(seconds: 0, uptime: Self.still))
            #expect(late[Self.sessionID] != nil)
            #expect(late[Self.sessionID]?.projectPath == nil)
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.projectPath?.path == "/tmp/demo")
        }
    }

    /// A rollout's first line never changes, so once it was read a pass with
    /// no time to read it again still knows whose rollout it is. A subagent
    /// that wrote something would turn into a row of its own otherwise, and
    /// a session would lose its name.
    @Test func aHeadNotReadAgainIsStillKnown() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, [CodexLines.meta(id: Self.session, session: Self.session), CodexLines.ended])
            try rollout(dir, Self.child, CodexOpenRolloutTests.asking())
        }) { home in
            #expect(Set(pass(home, Budget(uptime: Self.still)).keys) == [Self.sessionID])
            let dir = home.appendingPathComponent(".codex/sessions/2026/08/01")
            for id in [Self.session, Self.child] {
                let file = dir.appendingPathComponent(CodexOpenRolloutTests.name(id))
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data((CodexLines.ended + "\n").utf8))
                try handle.close()
                try date(file, 0)
            }
            let late = pass(home, Budget(seconds: 0, uptime: Self.still))
            #expect(Set(late.keys) == [Self.sessionID])
            #expect(late[Self.sessionID]?.projectName == "demo")
        }
    }

    /// A rollout a host's snapshot left out decides, by the session it names,
    /// which rows may be answered. Its head is read in the pass, out of the
    /// same budget, and kept for as long as it is left out, though no row and
    /// no process holds on to it.
    @Test func aRolloutLeftOutIsNamedByThePass() throws {
        let long = CodexLines.line("session_meta", #"{"id":"\#(Self.other)","session_id":"\#(Self.other)","base_instructions":""#
            + String(repeating: "x", count: 100_000) + #""}"#)
        try inHome({ dir in
            try rollout(dir, Self.session, [CodexLines.meta(id: Self.session, session: Self.session), CodexLines.ended])
            try rollout(dir, Self.other, [long, CodexLines.ended], age: CodexMonitor.discoveryWindow + 60)
        }) { home in
            let file = home.appendingPathComponent(".codex/sessions/2026/08/01/" + CodexOpenRolloutTests.name(Self.other))
            let gone = file.appendingPathExtension("gone")
            #expect(CodexMonitor.knownSession(ofRollout: file) == nil)
            for spent in [Budget(seconds: 0, uptime: Self.still), bytes(1000)] {
                _ = pass(home, spent, leftOut: [file, gone])
                #expect(CodexMonitor.knownSession(ofRollout: file) == nil, "there was nothing to read it with")
            }
            let first = Budget(uptime: Self.still), second = Budget(uptime: Self.still)
            #expect(Set(pass(home, first, leftOut: [file, gone]).keys) == [Self.sessionID], "it makes no row")
            #expect(CodexMonitor.knownSession(ofRollout: file) == Self.other)
            #expect(CodexMonitor.knownSession(ofRollout: gone) == nil)
            #expect(first.spent > 100_000)
            _ = pass(home, second, leftOut: [file, gone])
            #expect(CodexMonitor.knownSession(ofRollout: file) == Self.other)
            #expect(second.spent == 0)
            _ = pass(home, Budget(uptime: Self.still))
            #expect(CodexMonitor.knownSession(ofRollout: file) == nil, "nobody asks for it any more")
        }
    }

    /// The time is looked at before anything is parsed too. A tail that is
    /// cached takes no read, and there can be thousands.
    @Test func nothingIsParsedOnceTheTimeIsUp() throws {
        try inHome({ dir in
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent)
            try rollout(dir, Self.other, [CodexLines.ended])
        }) { home in
            let dir = home.appendingPathComponent(".codex/sessions/2026/08/01")
            let asking = dir.appendingPathComponent(CodexOpenRolloutTests.name(Self.session))
            let quiet = dir.appendingPathComponent(CodexOpenRolloutTests.name(Self.other))
            for file in [asking, quiet] {
                #expect(!CodexCellLedger.mayHaveRunningCell(file, budget: Budget(uptime: Self.still)))
            }
            let tail = try #require(ClaudeCodeMonitor.tail(of: asking))
            func status(_ budget: Budget) -> SessionStatus? {
                CodexMonitor.parsedStatus(of: asking, tail: tail, now: Self.now, budget: budget)?.status
            }
            func otherMayBeAsking(_ budget: Budget) -> Bool {
                let thread = CodexMonitor.ThreadRollout(file: quiet, sessionId: nil, tail: { CodexLines.ended + "\n" })
                return CodexMonitor.otherThreadMayBeAsking(
                    file: asking, sessionId: Self.session, among: CodexMonitor.ThreadSet([thread], budget: budget))
            }
            #expect(status(Budget(uptime: Self.still)) == .waitingApproval(command: "ls"))
            #expect(status(Budget(seconds: 0, uptime: Self.still)) == nil)
            #expect(!otherMayBeAsking(Budget(uptime: Self.still)))
            #expect(otherMayBeAsking(Budget(seconds: 0, uptime: Self.still)))
        }
    }

    /// A press has one budget as well, for its own rollout and for whose
    /// every other one is. A head it could not pay for is anybody's.
    @Test func aPressReadsEveryHeadFromItsOwnBudget() throws {
        let others = (0..<3).map { StableID.uuid(for: "long-\($0)").uuidString.lowercased() }
        try inHome({ dir in
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent)
            for id in others {
                let meta = CodexLines.line("session_meta", #"{"id":"\#(id)","session_id":"\#(id)","base_instructions":""#
                    + String(repeating: "x", count: 200_000) + #""}"#)
                try rollout(dir, id, [meta] + CodexOpenRolloutTests.asking(id: id, session: id).dropFirst())
            }
        }) { home in
            func press(_ budget: Budget) -> ApprovalPrompt? {
                CodexAnswerCheck.livePending(
                    sessionID: Self.sessionID, home: home, processes: CodexHolders([]), now: Self.now, budget: budget)
            }
            // Enough for any one of them, and not for all.
            #expect(press(bytes(300_000)) == .unreadable(CodexMonitor.otherThreadReason))
            #expect(press(Budget(uptime: Self.still)) == ApprovalPrompt("ls"))
        }
    }

    /// What was read of a rollout goes with it. One that comes back under its
    /// name was never read.
    @Test func aReadingGoesWithItsRollout() throws {
        try inHome({ dir in try rollout(dir, Self.session, CodexOpenRolloutTests.parent) }) { home in
            let dir = home.appendingPathComponent(".codex/sessions/2026/08/01")
            #expect(pass(home, Budget(uptime: Self.still)).count == 1)
            try FileManager.default.removeItem(at: dir.appendingPathComponent(CodexOpenRolloutTests.name(Self.session)))
            #expect(pass(home, Budget(uptime: Self.still)).isEmpty)
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent + bulk(4000))
            let late = pass(home, Budget(seconds: 0, uptime: Self.still))
            #expect(late[Self.sessionID]?.status == .working(activity: CodexMonitor.unreadActivity))
            #expect(late[Self.sessionID]?.projectPath == nil)
        }
    }

    /// Weighing the old rollouts that are still open comes out of the same
    /// budget, and one there was none left for may be asking.
    @Test func oldOpenRolloutsDrawOnTheSameBudget() throws {
        let old = CodexMonitor.discoveryWindow + 60
        let ids = (0..<40).map { StableID.uuid(for: "old-\($0)").uuidString.lowercased() }
        // Idle: asked, answered, and the turn ended, further back than a tail.
        func resting(_ id: String) -> [String] {
            [CodexLines.meta(id: id, session: Self.session, subagent: true)] + CodexLines.turn() + bulk(300_000)
        }
        try inHome({ dir in
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent)
            for id in ids { try rollout(dir, id, resting(id), age: old) }
        }) { home in
            let tight = bytes(2 * mega)
            let row = pass(home, tight, open: [Self.session] + ids)[Self.sessionID]
            #expect(tight.spent <= 2 * mega)
            #expect(row?.status.needsAttention == true)
            #expect(row?.offersApprove == false)
            // Given the bytes, each is found to have nothing waiting.
            #expect(pass(home, Budget(uptime: Self.still), open: [Self.session] + ids)[Self.sessionID]?.status
                == .waitingApproval(command: "ls"))
        }
    }

    /// A remote row's directory is on its host. Looking it up here found
    /// nothing, slowly: /home on a Mac is an automount point, and asking it
    /// took 23 ms a row.
    @Test func aRowsDirectoryIsNotLookedUp() throws {
        let path = "/nowhere-\(UUID().uuidString)/demo"
        let meta = CodexLines.line(
            "session_meta", #"{"id":"\#(Self.session)","session_id":"\#(Self.session)","cwd":"\#(path)"}"#)
        try inHome({ dir in try rollout(dir, Self.session, [meta, CodexLines.ended]) }) { home in
            let row = pass(home, Budget(uptime: Self.still))[Self.sessionID]
            #expect(row?.projectPath?.path == path)
            #expect(row?.projectName == "demo")
            #expect(row?.projectPath?.hasDirectoryPath == true, "said to be one, though it is not here")
        }
    }

    /// What a head says is kept for as long as its rollout is, and gone over
    /// at every pass, so nothing no path or id could be is kept. A thread
    /// whose session's id was refused may belong to any.
    @Test func whatAHeadSaysIsBounded() throws {
        let long = String(repeating: "x", count: 100_000)
        let asking = CodexOpenRolloutTests.asking(id: Self.child, session: long)
        let wide = CodexLines.line(
            "session_meta", #"{"id":"\#(Self.other)","session_id":"\#(Self.other)","cwd":"/\#(long)"}"#)
        try inHome({ dir in
            try rollout(dir, Self.session, CodexOpenRolloutTests.parent)
            try rollout(dir, Self.other, [wide, CodexLines.ended])
        }) { home in
            let budget = { Budget(uptime: Self.still) }
            #expect(pass(home, budget())[Self.otherID]?.projectPath == nil)
            #expect(pass(home, budget())[Self.sessionID]?.offersApprove == true)
            try rollout(home.appendingPathComponent(".codex/sessions/2026/08/01"), Self.child, asking)
            #expect(pass(home, budget())[Self.sessionID]?.offersApprove == false)
        }
    }

    /// The first record of a rollout with no newline in reach is given up on
    /// in the same way, and never remembered as naming no session.
    @Test func aLongHeadDrawsOnTheBudgetToo() throws {
        let padded = CodexLines.line("session_meta", #"{"id":"\#(Self.session)","session_id":"\#(Self.session)","cwd":"/tmp/demo","base_instructions":""#
            + String(repeating: "x", count: 200_000) + #""}"#)
        try inHome({ dir in try rollout(dir, Self.session, [padded, CodexLines.ended]) }) { home in
            #expect(pass(home, bytes(0))[Self.sessionID]?.projectPath == nil)
            #expect(pass(home, Budget(uptime: Self.still))[Self.sessionID]?.projectPath?.path == "/tmp/demo")
        }
    }
}

private extension AgentSession {
    var offersApprove: Bool {
        if case .waitingApproval(let prompt) = status { return prompt.offersApprove }
        return false
    }
}
