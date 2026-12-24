import Foundation
import Testing
@testable import SwarmBar

/// Records of a rollout that cost far more to read than to hold. Whoever
/// owns a home writes its rollouts, and a pass can only stop between reads,
/// so one such record used to hold up everyone read after it, or end the
/// app. Each case here is one record beside honest ones, which must still be
/// read.
struct CodexRecordTests {
    private static let id = CodexOpenRolloutTests.session
    private static let meta = CodexLines.meta(id: id, session: id)
    /// The record a row would go by if the one after it were not there.
    private static let started = CodexLines.turn()

    /// `levels` objects, one inside the other.
    private static func nested(_ levels: Int) -> String {
        String(repeating: #"{"a":"#, count: levels) + "1" + String(repeating: "}", count: levels)
    }

    /// `count` combining marks of two classes in turn, which putting text in
    /// normal form has to sort, as Codex writes them and as escapes.
    private static func marks(_ count: Int, escaped: Bool = false) -> String {
        String(repeating: escaped ? #"\u0301\u0316"# : "\u{0301}\u{0316}", count: count / 2)
    }

    /// Members of an object whose names all hash alike to Foundation, whose
    /// hash is a polynomial in 257: one character down and the next 257 up
    /// leave it as it was.
    private static func colliding(_ count: Int) -> String {
        (0..<count).map { number in
            var name = String.UnicodeScalarView()
            for digit in [number % 200, number / 200 % 200, number / 40_000] {
                name.append(Unicode.Scalar(UInt32(0x0700 - digit))!)
                name.append(Unicode.Scalar(UInt32(0x0101 + 257 * digit))!)
            }
            return "\"\(String(name))\":0"
        }.joined(separator: ",")
    }

    private static func member(_ value: String) -> String {
        CodexLines.line("event_msg", #"{"type":"x","v":\#(value)}"#)
    }

    /// One pass over a session holding `lines`, on a task, whose stack is a
    /// good deal smaller than the main thread's, and the processor time it
    /// took there.
    private static func pass(_ lines: [String]) async throws -> (status: SessionStatus?, seconds: TimeInterval) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try CodexOpenRolloutTests.write([.init(id: id, lines: lines)], in: home)
        return await Task.detached {
            var rows: [AgentSession] = []
            let seconds = processorSeconds {
                rows = CodexMonitor.discover(
                    now: ClaudeSessionParser.date("2026-08-01T10:05:00.000Z")!,
                    context: DiscoveryContext(
                        home: home, processes: CodexHolders([]), locate: { URL(fileURLWithPath: $0) },
                        screen: { _ in nil }))
            }
            return (rows.first?.status, seconds)
        }.value
    }

    /// The parser recurses, and gives up only past 512 levels, which is more
    /// than a task's stack holds. Three kilobytes in one rollout ended the
    /// app at every poll of the host they were on.
    @Test func aDeepRecordIsNotReadIntoTheGround() async throws {
        for levels in [StrictJSONObject.maxParsedDepth, 300, 470, 511, 20_000] {
            let seen = try await Self.pass([Self.meta] + Self.started + [Self.member(Self.nested(levels))])
            #expect(seen.status == .working(activity: "Working…"), "\(levels) levels")
        }
    }

    /// Text in a normal form is what Swift compares and hashes, and sorting
    /// a run of marks takes the square of its length: a quarter of a
    /// megabyte in a record's type took ten seconds, and four would have
    /// taken the better part of an hour. JSON's names are kept by the parser
    /// in a table that names can be made to fill one slot of.
    @Test func whatARecordHoldsDoesNotDecideWhatItCosts() async throws {
        let raw = Self.marks(200_000), written = Self.marks(200_000, escaped: true)
        let hostile = [
            ("a payload's type", CodexLines.line("event_msg", #"{"type":"x\#(raw)"}"#)),
            ("the same, escaped", CodexLines.line("event_msg", #"{"type":"x\#(written)"}"#)),
            ("the record's type", CodexLines.line("x" + raw, "{}")),
            ("a call's id", CodexLines.line(
                "response_item", #"{"type":"function_call_output","call_id":"x\#(raw)","output":""}"#)),
            ("a final message", CodexLines.line(
                "event_msg", #"{"type":"task_complete","last_agent_message":"x\#(raw)"}"#)),
            ("a name", Self.member(#"{"x\#(raw)":1}"#)),
            ("no record at all", "x" + raw),
            ("names that collide", Self.member("{\(Self.colliding(20_000))}")),
        ]
        for (what, record) in hostile {
            let seen = try await Self.pass([Self.meta] + Self.started + [record])
            #expect(seen.status == .working(activity: "Working…"), "\(what)")
            #expect(seen.seconds < 1, "\(what): \(seen.seconds) s")
        }
    }

    /// A record that is not read may be a call that is waiting, like any
    /// other the parser cannot read.
    @Test func anUnreadRecordBlocksApprove() async throws {
        let shown = CodexOpenRolloutTests.parent
        #expect(try await Self.pass(shown).status == .waitingApproval(command: "ls"))
        for record in [Self.member(Self.nested(300)), Self.member("\"x\(Self.marks(500))\"")] {
            guard case .waitingApproval(let prompt) = try await Self.pass(shown + [record]).status else {
                Issue.record("the escalation is still waiting")
                continue
            }
            #expect(!prompt.offersApprove)
        }
    }

    /// The ledger reads the lines a cell can be on, and the arguments of the
    /// call that waits on one are JSON of the model's own writing.
    @Test func aCellsRecordsAreReadTheSameWay() async throws {
        let yielded = CodexLines.line(
            "response_item", #"{"type":"custom_tool_call_output","call_id":"c","output":"Script running with cell ID 7"}"#)
        let deep = Self.nested(500).replacingOccurrences(of: "\"", with: "\\\"")
        let waits = CodexLines.line(
            "response_item", #"{"type":"function_call","name":"wait","call_id":"w","arguments":"\#(deep)"}"#)
        let marked = Self.member(#"{"Script ":\#(Self.nested(500))}"#)
        for lines in [[yielded, waits], [yielded, marked], [marked, CodexLines.line(
            "turn_context", #"{"approvals_reviewer":"user","v":\#(Self.nested(500))}"#)]] {
            let seen = try await Self.pass([Self.meta] + lines + CodexOpenRolloutTests.parent.dropFirst())
            guard case .waitingApproval(let prompt) = seen.status else {
                Issue.record("the escalation is still waiting")
                continue
            }
            #expect(!prompt.offersApprove, "a cell may still be running")
        }
        let head = try await Self.pass([
            CodexLines.line("session_meta", #"{"session_id":"\#(Self.id)","v":\#(Self.nested(500))}"#), CodexLines.ended])
        #expect(head.status == .done(summary: "Tidied."))
    }

    /// Everything Codex was seen to write is read exactly as before.
    @Test func honestRecordsAreReadAsTheyAre() throws {
        let map = (0..<StrictJSONObject.maxNames).map { "\"file-\($0)\":{\"added\":\($0)}" }.joined(separator: ",")
        let records = CodexOpenRolloutTests.parent + [
            CodexLines.ended,
            Self.member(Self.nested(100)),
            Self.member("{\(map)}"),
            Self.member(#""\u001b[31m\u001b[1m\u0000\\u0301\"{[:""#),
            Self.member("\"" + String(repeating: #"\u001b"#, count: 500) + "\""),
            // Accents the way a Mac's file names have them, text written to
            // look broken, and scripts with a mark on most letters.
            Self.member("\"" + String(repeating: "e\u{301}", count: 300) + "\""),
            Self.member("\"H" + Self.marks(60) + "e" + Self.marks(60) + "\""),
            Self.member("\"\u{e01}\u{e33}\u{e49}\u{939}\u{93f}\u{928}\u{94d}\u{926}\u{940} \u{5e9}\u{5c1}\u{5b8} \u{1F469}\u{200D}\u{1F4BB} \u{66f8}\u{985e}\""),
            "  " + Self.member("[1.5e3,-2,true,false,null,\"\",{},[]]") + "\r",
        ]
        for record in records {
            let plain = try #require(try JSONSerialization.jsonObject(with: Data(record.utf8)) as? NSDictionary)
            #expect(CodexRecord.parse(Substring(record)).map { $0 as NSDictionary } == plain, "\(record.prefix(200))")
        }
        for line in ["", "1", "[1]", "[{}]", "\"{}\"", "null", "{", "{\"a\":1", "x{}"] {
            #expect(CodexRecord.parse(Substring(line)) == nil, "\(line)")
        }
    }

    /// A line ends at the newline byte. As text a newline after a carriage
    /// return is not one, and the two records were read as neither.
    @Test func aLineEndsAtTheNewlineByte() {
        #expect(CodexRecord.lines(of: "{}\r\n{\"a\":1}\n\n\u{301}x\n") == ["{}\r", "{\"a\":1}", "\u{301}x"])
    }
}
