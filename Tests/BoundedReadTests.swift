import Foundation
import Testing
@testable import SwarmBar

// A remote host chooses the logical size of every file in its mirror, and a
// sparse file of tens of gigabytes costs it nothing to name. Every reader
// that would load such a file whole must read within a fixed bound instead.
// The large files here are sparse: a gigabyte of hole costs no disk.

@MainActor
struct BoundedReadTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let gigabyte: UInt64 = 1024 * 1024 * 1024

    /// A file whose logical size is `hole` bytes of nothing followed by
    /// `tail`, the way a mirror holds a file shipped as a tail.
    private func writeSparse(_ url: URL, hole: UInt64, tail: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: hole)
        try handle.write(contentsOf: Data(tail.utf8))
    }

    @Test func wholeReadReturnsAFileWithinTheLimit() throws {
        let file = try makeDir().appendingPathComponent("small.json")
        try Data("[1,2,3]".utf8).write(to: file)
        #expect(BoundedRead.data(of: file, limit: 7) == Data("[1,2,3]".utf8))
        #expect(BoundedRead.data(of: file, limit: 6) == nil)
    }

    @Test func wholeReadRefusesAnOversizedSparseFileWithoutLoadingIt() throws {
        let file = try makeDir().appendingPathComponent("huge.json")
        try writeSparse(file, hole: Self.gigabyte, tail: "[]")
        #expect(BoundedRead.data(of: file) == nil)
    }

    @Test func wholeReadOfAMissingFileIsNil() throws {
        #expect(BoundedRead.data(of: try makeDir().appendingPathComponent("absent.json")) == nil)
    }

    @Test func kimiDiscoveryReadsOnlyTheTailOfAHugeIndex() throws {
        let root = try makeDir()
        let sessionDir = root.appendingPathComponent("sessions/wd/session_tail")
        let wire = sessionDir.appendingPathComponent("agents/main/wire.jsonl")
        try FileManager.default.createDirectory(
            at: wire.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":\"metadata\"}\n".utf8).write(to: wire)
        let line = "{\"sessionId\":\"session_tail\",\"sessionDir\":\"\(sessionDir.path)\",\"workDir\":\"/tmp/proj-tail\"}"
        try writeSparse(
            root.appendingPathComponent("session_index.jsonl"), hole: Self.gigabyte, tail: "\n" + line + "\n")

        let sessions = KimiMonitor.discover(root: root, now: .now)
        #expect(sessions.map(\.projectName) == ["proj-tail"])
    }

    @Test func originToolFindsAKimiIdAtTheTailOfAHugeIndex() throws {
        let home = try makeDir()
        let line = "{\"sessionId\":\"session_synthetic\",\"sessionDir\":\"/nowhere\"}"
        try writeSparse(
            home.appendingPathComponent(".kimi-code/session_index.jsonl"),
            hole: Self.gigabyte, tail: "\n" + line + "\n")
        #expect(HookServer.originTool(rawSessionID: "session_synthetic", home: home) == .kimiCode)
    }

    @Test func grokActiveSessionsOverTheLimitAreNotLoaded() throws {
        let root = try makeDir()
        let id = UUID().uuidString
        try writeSparse(
            root.appendingPathComponent("active_sessions.json"),
            hole: Self.gigabyte, tail: "[{\"id\":\"\(id)\"}]")
        #expect(GrokBuildMonitor.activeSessionIDs(root: root).isEmpty)
    }

    @Test func grokSummaryOverTheLimitIsSkipped() throws {
        let root = try makeDir()
        let iso = ISO8601DateFormatter().string(from: .now)
        func summary(_ id: String, _ cwd: String) -> String {
            "{\"info\":{\"id\":\"\(id)\",\"cwd\":\"\(cwd)\"},\"created_at\":\"\(iso)\",\"updated_at\":\"\(iso)\"}"
        }
        let small = UUID().uuidString, huge = UUID().uuidString
        let smallPath = root.appendingPathComponent("sessions/cwd/\(small)/summary.json")
        try FileManager.default.createDirectory(
            at: smallPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(summary(small, "/tmp/proj-small").utf8).write(to: smallPath)
        try writeSparse(
            root.appendingPathComponent("sessions/cwd/\(huge)/summary.json"),
            hole: Self.gigabyte, tail: summary(huge, "/tmp/proj-huge"))
        #expect(GrokBuildMonitor.discover(root: root, now: .now).map(\.projectName) == ["proj-small"])
    }

    // MARK: - The end of a file

    /// The same lines ClaudeCodeMonitor.tail gives, for every shape a log's
    /// end comes in, each stretch drawn from the budget once.
    @Test func aTailIsTheWholeLinesAFileEndsIn() throws {
        let file = try makeDir().appendingPathComponent("log.jsonl")
        let window = ClaudeCodeMonitor.tailBytes, most = ClaudeCodeMonitor.maxTailBytes
        func line(_ bytes: Int) -> String { "{" + String(repeating: "x", count: bytes - 3) + "}\n" }
        // Each with the bytes it takes to find them: all of a file no longer
        // than the first window, that window, or as many twice over as a
        // last line that is longer calls for.
        let shapes: [(text: String, cost: Int)] = [
            ("", 0),
            ("no line break", 13),
            (line(100), 100),
            (line(100) + line(60), 160),
            (line(window) + line(100), window),
            (String(repeating: line(100), count: 2000), window),
            (String(repeating: line(100), count: 2000) + "{\"half", window),
            (line(100) + line(3 * window), 3 * window + 100),
            (String(repeating: line(100), count: 9000) + line(3 * window), 4 * window),
        ]
        for (text, cost) in shapes {
            try Data(text.utf8).write(to: file)
            let budget = BoundedRead.Budget(bytes: 100_000_000)
            guard case .data(let tail) = BoundedRead.tail(of: file, budget: budget) else {
                Issue.record("\(text.utf8.count) bytes not read"); continue
            }
            #expect(String(decoding: tail, as: UTF8.self) == ClaudeCodeMonitor.tail(of: file) ?? "")
            #expect(100_000_000 - budget.remaining == cost)
            // One byte short is too few, and what was read of it by then was
            // not looked at either.
            if cost > 0, case .overBudget = BoundedRead.tail(of: file, budget: BoundedRead.Budget(bytes: cost - 1)) {} else {
                #expect(cost == 0)
            }
        }
        // No line break within reach, however far back it was looked for.
        try Data(repeating: 0x61, count: 2 * most).write(to: file)
        let budget = BoundedRead.Budget(bytes: 100_000_000)
        guard case .unreadable = BoundedRead.tail(of: file, budget: budget) else { Issue.record("read"); return }
        #expect(100_000_000 - budget.remaining == most)
    }

    @Test func aTailIsOnlyReadOfAFile() throws {
        let dir = try makeDir()
        let fifo = dir.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        // Opening one for reading waits for a writer that never comes.
        for path in [fifo, dir, dir.appendingPathComponent("absent")] {
            guard case .unreadable = BoundedRead.tail(of: path) else { Issue.record("\(path.lastPathComponent)"); continue }
        }
        let huge = dir.appendingPathComponent("huge")
        try writeSparse(huge, hole: Self.gigabyte, tail: "\n{\"type\":\"last\"}\n")
        guard case .data(let tail) = BoundedRead.tail(of: huge) else { Issue.record("a sparse file"); return }
        #expect(tail == Data("{\"type\":\"last\"}\n".utf8))
    }

    @Test func recordsComeNewestFirstAndNothingElseDoes() {
        func records(_ text: String) -> [String] {
            // As a slice too, which is how a tail comes.
            let slice = Data(("junk" + text).utf8).dropFirst(4)
            let whole = BoundedRead.Records(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
            #expect(BoundedRead.Records(slice).map { String(decoding: $0, as: UTF8.self) } == whole)
            return whole
        }
        let one = "{\"type\":\"number one\"}", two = "{\"type\":\"number two\"}"
        for text in [one + "\n" + two, one + "\n" + two + "\n", "\n\n" + one + "\n\n\n" + two + "\n\n",
                     one + "\n1\n{}\n[1,2,3,4,5,6,7,8,9]\n" + two + "\nnot a record at all\n"] {
            #expect(records(text) == [two, one])
        }
        #expect(records("").isEmpty && records("\n\n").isEmpty)
        #expect(records(one + "\r\n") == [one + "\r"])
    }

    // MARK: - JSON and names

    @Test func jsonIsParsedOnlyWhereItCostsWhatItWeighs() {
        func isRead(_ text: String) -> Bool { BoundedRead.json(Data(text.utf8)) != nil }
        func object(_ keys: Int, _ bytes: Int = 6) -> String {
            "{" + (0..<keys).map { "\"" + String(repeating: "k", count: bytes - 5) + "\(10_000 + $0)\":0" }.joined(separator: ",") + "}"
        }
        #expect(isRead(object(BoundedRead.maxKeys)) && !isRead(object(BoundedRead.maxKeys + 1)))
        #expect(!isRead("[" + object(BoundedRead.maxKeys / 2) + "," + object(BoundedRead.maxKeys / 2 + 1) + "]"))
        #expect(isRead(object(2, BoundedRead.maxKeyBytes)) && !isRead(object(2, BoundedRead.maxKeyBytes + 1)))
        let long = 1000, fit = BoundedRead.maxAllKeyBytes / long
        #expect(isRead(object(fit, long)) && !isRead(object(fit + 1, long)))
        func nested(_ levels: Int) -> String {
            String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
        }
        #expect(isRead(nested(BoundedRead.maxDepth)) && !isRead(nested(BoundedRead.maxDepth + 1)))
        #expect(isRead("[" + Array(repeating: nested(BoundedRead.maxDepth - 1), count: 50).joined(separator: ",") + "]"))

        // Text that is JSON itself counts for nothing: a file full of keys
        // and brackets is what an agent writes all day.
        let file = String(repeating: #"{\"key\":[1,{\"other\\\"\":2}],"#, count: 3000)
        // (Six backslashes in each, which reading it takes away.)
        #expect((BoundedRead.json(Data("{\"content\":\"\(file)\"}".utf8)) as? [String: String])?["content"]?.utf8.count
            == file.utf8.count - 3000 * 6)
        // A string that ends in a backslash still ends.
        #expect(!isRead("{\"a\":\"\\\\\"," + object(BoundedRead.maxKeys).dropFirst()))

        // One that never closes is not even handed over: the parser would
        // refuse it, at more than it takes to read a good one.
        for text in ["{", "{\"a\":1", "{\"a", "[[1]", "{\"a\":\"\\\"}"] {
            #expect(!BoundedRead.isSafeToParse(Data(text.utf8)), "\(text)")
        }
        #expect(!isRead("") && !isRead("nonsense"))
        // Nor is one that is not UTF-8, whose keys would not be seen.
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian] {
            let data = object(3).data(using: encoding)!
            #expect((try? JSONSerialization.jsonObject(with: data)) != nil, "what this is there to stop")
            #expect(BoundedRead.json(data) == nil)
        }
    }

    @Test func aNameIsOnlySoLong() {
        let name = String(repeating: "n", count: BoundedRead.maxNameBytes)
        #expect(BoundedRead.name(name) == name && BoundedRead.name(name + "n") == nil)
        // By bytes, which is what a run of marks has many of.
        #expect(BoundedRead.name("e" + String(repeating: "\u{301}", count: 200)) == nil)
        #expect(BoundedRead.name(nil) == nil && BoundedRead.name(7) == nil)
        let path = "/" + String(repeating: "p", count: BoundedRead.maxPathBytes - 1)
        #expect(BoundedRead.path(path) == path && BoundedRead.path(path + "p") == nil)
    }
}
