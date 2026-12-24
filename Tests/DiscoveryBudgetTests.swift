import Foundation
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
