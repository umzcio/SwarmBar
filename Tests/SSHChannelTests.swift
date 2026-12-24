import Foundation
import Synchronization
import Testing
@testable import SwarmBar

@Suite("SSH channel")
struct SSHChannelTests {
    @Test("a response line is split off the buffer, leaving the remainder")
    func framesOneLine() {
        var lines = LineSplitter()
        lines.append(Data("{\"a\":1}\n{\"b\":2}\n".utf8))
        #expect(lines.next() == Data("{\"a\":1}".utf8))
        #expect(lines.next() == Data("{\"b\":2}".utf8))
        #expect(lines.next() == nil)
    }

    @Test("a partial line is held until its newline arrives")
    func holdsPartialLine() {
        var lines = LineSplitter()
        lines.append(Data("{\"a\":".utf8))
        #expect(lines.next() == nil)
        lines.append(Data("1}\n{\"b\"".utf8))
        #expect(lines.next() == Data("{\"a\":1}".utf8))
        #expect(lines.next() == nil)
        lines.append(Data(":2}\n".utf8))
        #expect(lines.next() == Data("{\"b\":2}".utf8))
    }

    /// Copying the rest of the chunk for each line made a chunk of blank
    /// lines cost the square of its size, and the host chooses the lines.
    @Test("splitting costs work in proportion to the bytes, however short the lines")
    func splittingIsLinear() {
        for text in ["\n", "x\n", "\n\nabc\n"] {
            var lines = LineSplitter()
            var expected = 0, taken = 0, fed = 0
            for _ in 0..<4 {
                let chunk = Data(String(repeating: text, count: 32 * 1024 / text.utf8.count).utf8)
                fed += chunk.count
                expected += chunk.count { $0 == UInt8(ascii: "\n") }
                lines.append(chunk)
                while lines.next() != nil { taken += 1 }
            }
            #expect(taken == expected)
            #expect(lines.touchedBytes <= 3 * fed, "\(lines.touchedBytes) bytes touched for \(fed)")
        }
        // One long line arriving in pieces is not searched from its start
        // again on every piece.
        var lines = LineSplitter()
        let piece = Data(repeating: UInt8(ascii: "x"), count: 1024)
        for _ in 0..<256 {
            lines.append(piece)
            #expect(lines.next() == nil)
        }
        lines.append(Data("\n".utf8))
        #expect(lines.next()?.count == 256 * 1024)
        #expect(lines.touchedBytes <= 3 * (256 * 1024 + 1))
    }

    @Test("the stderr tail keeps the last line said, and stays small with no newline")
    func stderrTailKeepsItsLastLine() {
        let tail = StderrTail()
        #expect(tail.hint == "")
        tail.append(Data((String(repeating: "\n", count: 32 * 1024) + "first\nsecond\n \n\n").utf8))
        #expect(tail.hint == "second")
        tail.append(Data("still ".utf8))
        tail.append(Data("going".utf8))
        #expect(tail.hint == "still going")
        for _ in 0..<8 { tail.append(Data(repeating: UInt8(ascii: "x"), count: 4096)) }
        #expect(tail.hint == String(repeating: "x", count: 200))
        #expect(tail.keptBytes <= 4096)
        tail.append(Data("\nlast\n".utf8))
        #expect(tail.hint == "last")
    }

    /// Nothing cuts stderr off, so a host can send it for as long as it is
    /// connected, and turning every line into text let a few megabytes a
    /// second of short ones keep a core busy. This many took seconds.
    @Test("stderr costs next to nothing to read, whatever is on it")
    func stderrIsCheapToRead() {
        let tail = StderrTail()
        let chunk = Data(String(repeating: "x\n", count: 32 * 1024).utf8)
        let elapsed = ContinuousClock().measure {
            for _ in 0..<512 { tail.append(chunk) }
        }
        #expect(tail.hint == "x")
        #expect(elapsed < .seconds(1), "took \(elapsed)")
    }

    /// The report must not wait for the reader. A flood of short lines took
    /// it minutes to work through, and nothing was torn down until then.
    @Test("going over the stdout ceiling is reported with the backlog still unread")
    func overflowIsReportedAtOnce() {
        let allowance = StdoutAllowance(limit: 10)
        let budget = StdoutBudget(allowance)
        let (chunks, sink) = AsyncStream.makeStream(of: Data.self)
        let reports = Mutex(0)
        func receive(_ count: Int) -> Bool {
            SSHChannel.receive(Data(count: count), into: sink, budget: budget) { reports.withLock { $0 += 1 } }
        }
        #expect(receive(6))
        #expect(reports.withLock { $0 } == 0)
        // Nothing has read `chunks`, so the first six bytes are still held.
        #expect(!receive(6))
        #expect(reports.withLock { $0 } == 1)
        #expect(allowance.held == 6)
        withExtendedLifetime(chunks) {}
    }

    /// One allowance for the host, whatever the number of processes: each
    /// had its own, so every restart under a flood could add another.
    @Test("processes of one host share its stdout allowance, and give it back as they end")
    func processesShareOneAllowance() {
        let allowance = StdoutAllowance(limit: 10)
        let first = StdoutBudget(allowance)
        #expect(first.admit(8))
        let second = StdoutBudget(allowance)
        #expect(allowance.readers == 2)
        #expect(second.admit(2))
        #expect(allowance.held == 10)
        #expect(!second.admit(1))
        #expect(second.exceeded)
        #expect(!first.exceeded)
        second.end()
        #expect(allowance.held == 8)
        first.release(3)
        #expect(allowance.held == 5)
        first.end()
        first.end()
        #expect(allowance.held == 0)
        #expect(allowance.readers == 0)
        // An ended one takes nothing more, so a last read racing the end
        // leaves nothing counted.
        #expect(!first.admit(1))
        #expect(allowance.held == 0)
        let third = StdoutBudget(allowance)
        #expect(third.admit(10))
    }

    /// Decoding keeps a few words for every value a line holds, so what a
    /// line costs to read follows its values and not its length: 8 MB of
    /// short numbers took 192 MB.
    @Test("a line is refused for its values, and never for what its strings say")
    func denseLinesAreRefused() {
        func dense(_ text: String) -> Bool { SSHChannel.holdsTooManyValues(Data(text.utf8), limit: 100) }
        let numbers = { (count: Int) in "[" + Array(repeating: "1", count: count).joined(separator: ",") + "]" }
        #expect(!dense(numbers(100)))
        #expect(dense(numbers(400)))
        #expect(dense(String(repeating: "[", count: 400)))
        #expect(dense("[" + String(repeating: "{\"a\":0},", count: 100) + "0]"))
        // File names and arguments are any user's to choose on the host, and
        // must not get everyone's snapshot refused.
        #expect(!dense("{\"args\":\"" + String(repeating: ",:[{", count: 400) + "\"}"))
        #expect(!dense("{\"args\":\"" + String(repeating: "\\\",:[{\\\\", count: 400) + "\"}"))
        #expect(dense("{\"args\":\"\\\\\",\"x\":" + numbers(400) + "}"))
        // Everything the helper may send in one snapshot, at the dozen or
        // so values its longest kind of record has.
        #expect(SSHChannel.maxLineValues > 131_072 * 16 + 1_000_000)
        #expect(SSHChannel.maxLineValues > RemoteSnapshot.Limits.standard.records * 16)
    }

    /// The helper forwards what both of the Mac's readers take, by limits of
    /// its own (MAC_JSON_DEPTH and MAC_INT_LIMIT in swarmbar-helper.py), so
    /// a hook it accepts is never held for a line nobody here can read.
    @Test("the deepest and longest a helper forwards can be read here")
    func theHelpersJSONLimitsAreReadable() throws {
        let depth = 256, digits = 100
        for body in [
            String(repeating: "[", count: depth) + String(repeating: "]", count: depth),
            String(repeating: #"{"x":"#, count: depth) + "1" + String(repeating: "}", count: depth),
            String(repeating: "9", count: digits), "-" + String(repeating: "9", count: digits),
            "1.7976931348623157e+308", "5e-324",
        ] {
            let line = Data(#"{"event": "hook", "body": {"x": \#(body)}, "held": true}"#.utf8)
            #expect(throws: Never.self) { try JSONSerialization.jsonObject(with: line) }
            #expect(throws: Never.self) { try JSONDecoder().decode([String: AnyReadable].self, from: line) }
        }
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let source = try String(contentsOf: script, encoding: .utf8)
        #expect(source.contains("\nMAC_JSON_DEPTH = \(depth)\n"))
        #expect(source.contains("\nMAC_INT_LIMIT = 10 ** \(digits)\n"))
    }

    /// Reads nothing of its value, as the channel reads an event's body.
    private struct AnyReadable: Decodable {
        init(from decoder: Decoder) throws {}
    }

    @Test("backoff grows and is capped")
    func backoffIsCapped() {
        #expect(SSHChannel.backoffSeconds(afterFailures: 0) == 1)
        #expect(SSHChannel.backoffSeconds(afterFailures: 3) == 8)
        // The boundary where the formula transitions from an uncapped 64
        // to the capped 60, so a future change to either the cap or the
        // shift is caught.
        #expect(SSHChannel.backoffSeconds(afterFailures: 6) == 60)
        #expect(SSHChannel.backoffSeconds(afterFailures: 99) == 60)
        // Negative input must not fall through Swift's smart-shift
        // semantics (1 << -1 == 0) and silently violate "at least 1 second".
        #expect(SSHChannel.backoffSeconds(afterFailures: -5) == 1)
    }

    @Test("the stderr hint is the first non-empty line, truncated")
    func firstLineOfStderr() {
        #expect(SSHChannel.firstLine(of: Data()) == "")
        #expect(SSHChannel.firstLine(of: Data("\n\n".utf8)) == "")
        // ssh leads with a blank line often enough that taking line zero
        // blindly would produce an empty, useless hint.
        #expect(SSHChannel.firstLine(of: Data("\nPermission denied (publickey).\nlost connection\n".utf8))
                == "Permission denied (publickey).")
        // A dump is not a diagnostic: the row has room for a sentence.
        let long = String(repeating: "x", count: 500)
        #expect(SSHChannel.firstLine(of: Data(long.utf8)).count == 200)
        #expect(SSHChannel.firstLine(of: Data(long.utf8), limit: 20).count == 20)
    }

    @Test("reading a pipe returns what is there and never waits for more")
    func readAvailableDoesNotBlock() {
        let pipe = Pipe()
        // Nothing written and the write end still open: availableData would
        // park here forever. This must come straight back empty.
        #expect(SSHChannel.readAvailable(pipe.fileHandleForReading).isEmpty)

        try? pipe.fileHandleForWriting.write(contentsOf: Data("sudo: a password is required\n".utf8))
        let hint = SSHChannel.firstLine(of: SSHChannel.readAvailable(pipe.fileHandleForReading))
        #expect(hint == "sudo: a password is required")

        // And still non-blocking once drained.
        #expect(SSHChannel.readAvailable(pipe.fileHandleForReading).isEmpty)
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
    }
}
