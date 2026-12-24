import Foundation
import Testing
@testable import SwarmBar

/// The look for a rollout's newest reviewer, which runs backwards from the
/// end because the turn_context naming it can sit tens of megabytes behind
/// the call that is waiting.
struct CodexReviewerScanTests {
    private let mega = 1 << 20

    private func context(_ reviewer: String?) -> String {
        let named = reviewer.map { #","approvals_reviewer":"\#($0)""# } ?? ""
        return CodexLines.line("turn_context", #"{"cwd":"/tmp/demo","approval_policy":"on-request"\#(named)}"#)
    }

    private let call = CodexLines.escalation("ls", id: "call_shown")

    /// Runs `body` on a file holding `write`'s bytes.
    private func withFile<T>(_ write: (FileHandle) throws -> Void, _ body: (URL) throws -> T) throws -> T {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("rollout-test.jsonl")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try write(handle)
        try handle.close()
        return try body(file)
    }

    private func scan(_ file: URL, chunkBytes: Int = 1 << 20) -> (reviewer: String?, read: Int) {
        let budget = CodexCellLedger.Budget()
        let reviewer = CodexMonitor.latestReviewer(of: file, budget: budget, chunkBytes: chunkBytes)
        return (reviewer, budget.spent)
    }

    /// A sparse file costs nothing to make at any size. Each megabyte of its
    /// hole was joined to all the ones after it and split again, some two
    /// gigabytes of copying for one file, before the scan gave up.
    @Test func aSparseFileCostsAboutOneChunk() throws {
        let end = Data(("\n" + call + "\n").utf8)
        for size in [64 * mega, 3 * 1024 * mega] {
            let seen = try withFile({ handle in
                try handle.write(contentsOf: Data((context("auto_review") + "\n").utf8))
                try handle.truncate(atOffset: UInt64(size))
                try handle.seek(toOffset: UInt64(size - end.count))
                try handle.write(contentsOf: end)
            }) { scan($0) }
            #expect(seen.reviewer == "", "a reviewer from before the hole may not be the newest")
            #expect(seen.read <= mega + 64, "\(size) bytes cost \(seen.read)")
        }
    }

    /// No rollout holds a NUL, so one is a hole where a host's helper
    /// shipped nothing. What follows it is the rollout's own; what the hole
    /// hides may be a newer turn_context than any before it.
    @Test func theScanStopsAtAHole() throws {
        func seen(_ parts: [Data]) throws -> String? {
            try withFile({ handle in for part in parts { try handle.write(contentsOf: part) } }) { scan($0).reviewer }
        }
        func text(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }
        let hole = Data(count: 5000)
        #expect(try seen([text([context("auto_review")]), hole, text(["", call])]) == "")
        #expect(try seen([text([context("user")]), hole, text(["", context("auto_review"), call])]) == "auto_review")
        // A record the hole cut into is not read, whatever is left of it.
        let cut = Data(context("auto_review").utf8.dropFirst(10))
        #expect(try seen([text([context("user")]), hole, cut, text(["", call])]) == "")
    }

    /// Codex names the reviewer once a turn, and a turn can run long.
    @Test func aReviewerTensOfMegabytesBackIsFound() throws {
        let filler = Data((CodexLines.line(
            "event_msg", #"{"type":"token_count","note":""# + String(repeating: "x", count: 4000) + #""}"#) + "\n").utf8)
        var block = Data()
        while block.count < 2 * mega { block.append(filler) }
        let blocks = 15
        let seen = try withFile({ handle in
            try handle.write(contentsOf: Data((context("user") + "\n" + context("auto_review") + "\n").utf8))
            for _ in 0..<blocks { try handle.write(contentsOf: block) }
            try handle.write(contentsOf: Data((call + "\n").utf8))
        }) { scan($0) }
        #expect(seen.reviewer == "auto_review")
        #expect(seen.read <= blocks * block.count + 2 * mega, "each byte is read once")
    }

    /// One record of many megabytes (a long output on one line) has no
    /// newline in chunk after chunk, honest or not.
    @Test func aVeryLongLineIsReadOnce() throws {
        let long = 20 * mega
        let seen = try withFile({ handle in
            try handle.write(contentsOf: Data((context("auto_review") + "\n" + #"{"type":"x","note":""#).utf8))
            try handle.write(contentsOf: Data(repeating: UInt8(ascii: "x"), count: long))
            try handle.write(contentsOf: Data((#""}"# + "\n" + call + "\n").utf8))
        }) { scan($0) }
        #expect(seen.reviewer == "auto_review")
        #expect(seen.read <= long + 2 * mega)
    }

    /// The name is kept for as long as the rollout is, by the scan's cache
    /// and by the ledger, so no more of it is than a real one takes.
    @Test func anEndlessReviewerNameIsCut() throws {
        try withFile({ handle in
            try handle.write(contentsOf: Data((context(String(repeating: "x", count: mega)) + "\n" + call + "\n").utf8))
        }) { file in
            let scanned = try #require(scan(file).reviewer)
            #expect(!scanned.isEmpty && scanned.utf8.count <= 64)
            _ = CodexCellLedger.mayHaveRunningCell(file, budget: CodexCellLedger.Budget())
            #expect(scan(file) == (scanned, 0))
        }
    }

    /// Past its reach the scan gives the reviewer up as unknown.
    @Test func theScanHasAReach() throws {
        let seen = try withFile({ handle in
            try handle.write(contentsOf: Data((context("auto_review") + "\n").utf8))
            let space = Data(repeating: UInt8(ascii: " "), count: 8 * mega)
            for _ in 0..<9 { try handle.write(contentsOf: space) }
            try handle.write(contentsOf: Data(("\n" + call + "\n").utf8))
        }) { scan($0) }
        #expect(seen.reviewer == "")
        #expect(seen.read <= CodexMonitor.maxReviewerScanBytes + mega)
    }

    /// A pass whose budget is spent has not looked, which is no answer.
    @Test func aSpentBudgetIsNoAnswer() throws {
        try withFile({ handle in
            try handle.write(contentsOf: Data((context("auto_review") + "\n").utf8))
            try handle.write(contentsOf: Data(repeating: UInt8(ascii: " "), count: 3 * mega))
            try handle.write(contentsOf: Data(("\n" + call + "\n").utf8))
        }) { file in
            let budget = CodexCellLedger.Budget(bytes: 2 * mega)
            #expect(CodexMonitor.latestReviewer(of: file, budget: budget) == nil)
            #expect(budget.spent <= 2 * mega)
            #expect(CodexMonitor.latestReviewer(of: file) == "auto_review")
        }
    }

    /// Nor is a file that could not be read. "Not known" is remembered for
    /// as long as the rollout does not change, and shows a session that
    /// Codex's own reviewer answers as one waiting for the person.
    @Test func aFailedReadIsNoAnswer() throws {
        try withFile({ try $0.write(contentsOf: Data((context("auto_review") + "\n" + call + "\n").utf8)) }) { file in
            chmod(file.path, 0)
            #expect(CodexMonitor.latestReviewer(of: file) == nil)
            chmod(file.path, 0o644)
            #expect(CodexMonitor.latestReviewer(of: file) == "auto_review")
        }
    }

    private func append(_ lines: [String], to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// The ledger reads every rollout from its start and notes the reviewer
    /// on its way, so a session under auto_review, whose tail shows a new
    /// escalation at every other poll, is not scanned back through its
    /// whole turn each time it grows a little.
    @Test func aFileThatGrewIsReadOnlyWhereItGrew() throws {
        try withFile({ handle in
            try handle.write(contentsOf: Data((context("auto_review") + "\n").utf8))
            try handle.write(contentsOf: Data(repeating: UInt8(ascii: " "), count: 5 * mega))
            try handle.write(contentsOf: Data(("\n" + call + "\n").utf8))
        }) { file in
            #expect(scan(file).read > 5 * mega)
            #expect(!CodexCellLedger.mayHaveRunningCell(file, budget: CodexCellLedger.Budget()))
            #expect(scan(file) == ("auto_review", 0))
            try append([call], to: file)
            let grown = scan(file)
            #expect(grown.reviewer == "auto_review")
            #expect(grown.read <= call.utf8.count + 1)
            // What it grew by is newer than anything noted.
            try append([context(nil), context("user"), call], to: file)
            #expect(scan(file).reviewer == "user")
            #expect(!CodexCellLedger.mayHaveRunningCell(file, budget: CodexCellLedger.Budget()))
            #expect(scan(file) == ("user", 0))
        }
    }

    /// A host's mirror trims a long rollout's middle away in place. The
    /// ledger had read it by then, and what it noted still stands.
    @Test func theNotedReviewerOutlivesATrim() throws {
        try withFile({ handle in
            let first = CodexLines.meta(id: "x", session: "x")
            try handle.write(contentsOf: Data(([first, context("auto_review")].joined(separator: "\n") + "\n").utf8))
            try handle.write(contentsOf: Data(repeating: UInt8(ascii: " "), count: 20_000))
            try handle.write(contentsOf: Data(("\n" + call + "\n").utf8))
        }) { file in
            _ = CodexCellLedger.mayHaveRunningCell(file, budget: CodexCellLedger.Budget())
            let whole = try Data(contentsOf: file)
            let line = try #require(whole.firstIndex(of: UInt8(ascii: "\n"))) + 1
            let handle = try FileHandle(forWritingTo: file)
            try handle.seek(toOffset: UInt64(line))
            try handle.write(contentsOf: Data(count: whole.count - line - 2000))
            try handle.close()
            try append([call], to: file)
            #expect(scan(file).reviewer == "auto_review")
            // Written anew under its name, nothing noted holds.
            try Data(([context("user"), call].joined(separator: "\n") + "\n").utf8).write(to: file)
            #expect(scan(file).reviewer == "user")
        }
    }

    /// The scan against a plain reading of the whole file, over files whose
    /// records fall anywhere across its chunks.
    @Test func theScanAgreesWithReadingTheWholeFile() throws {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return (state ^ (state >> 33)) &* 0xff51_afd7_ed55_8ccd
            }
        }
        var random = Generator(state: 22)
        let marked = #"{"type":"response_item","payload":{"output":"turn_context","quoted":"\"turn_context\""}}"#
        /// The newest turn_context naming its reviewer after the last NUL,
        /// taking only lines that start after a newline there.
        func plainly(_ bytes: Data) -> String {
            var rest = bytes[...]
            if let hole = bytes.lastIndex(of: 0) {
                guard let newline = bytes[hole...].firstIndex(of: UInt8(ascii: "\n")) else { return "" }
                rest = bytes[(newline + 1)...]
            }
            return rest.split(separator: UInt8(ascii: "\n")).reversed().lazy.compactMap {
                CodexSessionParser.reviewer(inTurnContext: Substring(String(decoding: $0, as: UTF8.self)))
            }.first ?? ""
        }
        for round in 0..<400 {
            var bytes = Data()
            for _ in 0..<Int.random(in: 0...8, using: &random) {
                switch Int.random(in: 0...9, using: &random) {
                case 0, 1: bytes.append(Data((context("user") + "\n").utf8))
                case 2: bytes.append(Data((context("auto_review") + "\n").utf8))
                case 3: bytes.append(Data((context(nil) + "\n").utf8))
                case 4: bytes.append(Data((marked + "\n").utf8))
                case 5: bytes.append(Data(count: Int.random(in: 1...300, using: &random)))
                case 6: bytes.append(Data("\n".utf8))
                case 7: bytes.append(Data(context("someone").utf8.prefix(Int.random(in: 1...150, using: &random))))
                default:
                    bytes.append(Data((String(repeating: "x", count: Int.random(in: 0...400, using: &random)) + "\n").utf8))
                }
            }
            if Bool.random(using: &random) { bytes.append(Data(call.utf8)) }
            let expected = plainly(bytes)
            for chunkBytes in [1, 7, 64, 333, 1 << 20] {
                let seen = try withFile({ try $0.write(contentsOf: bytes) }) { scan($0, chunkBytes: chunkBytes) }
                #expect(seen.reviewer == expected, "round \(round), chunks of \(chunkBytes)")
            }
        }
    }
}
