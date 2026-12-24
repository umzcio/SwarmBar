import Foundation

/// Maps the tail of a Kimi Code wire.jsonl to a SessionStatus. Events are
/// either bare (turn.prompt, llm.request, usage.record, turn.cancel,
/// permission.record_approval_result) or context.append_loop_event
/// envelopes whose event.type is step.begin / step.end / content.part
/// (think or text) / tool.call / tool.result.
///
/// Kimi buffers a step's events and flushes them together when the step
/// resolves, so mid-step state (including pending approval prompts) never
/// reaches disk in realtime; the trailing events describe the last settled
/// state, which is still a big step up from recency guessing.
enum KimiWireParser {
    nonisolated static func parse(tail: String) -> SessionStatus? {
        parse(tail: Data(tail.utf8), budget: SQLiteSnapshot.Budget())
    }

    /// The status a tail describes, or nil when it describes none, or when
    /// `budget` ran out before it was found.
    ///
    /// Read from the end back, and no further than it takes: a tail was once
    /// decoded whole before its last line was looked at, and five hundred
    /// of them filled with the shortest of lines took eighteen seconds.
    nonisolated static func parse(tail: Data, budget: SQLiteSnapshot.Budget) -> SessionStatus? {
        // Set by a line that says the turn is over, from which on only its
        // last text is looked for. No later line can hold one: it would
        // have told the status itself.
        var isFinished = false
        for record in BoundedRead.Records(tail) {
            guard !budget.isSpent else { return nil }
            guard let line = BoundedRead.json(record) as? [String: Any] else { continue }
            if isFinished {
                guard let text = text(from: line) else { continue }
                return .finishedTurn(fullText: text, preview: firstLine(text))
            }
            switch BoundedRead.name(line["type"]) {
            case "turn.cancel":
                return .idle
            case "turn.prompt", "llm.request":
                return .working(activity: "Thinking…")
            case "usage.record":
                isFinished = true
            case "context.append_loop_event":
                guard let event = line["event"] as? [String: Any],
                      let kind = BoundedRead.name(event["type"])
                else { continue }
                switch kind {
                case "step.begin":
                    return .working(activity: "Working…")
                case "step.end":
                    isFinished = true
                case "content.part":
                    let part = event["part"] as? [String: Any]
                    if let text = part?["text"] as? String {
                        return .finishedTurn(fullText: text, preview: firstLine(text))
                    }
                    return .working(activity: "Thinking…")
                case "tool.call":
                    let display = event["display"] as? [String: Any]
                    let command = (display?["command"] as? String)
                        ?? (event["name"] as? String)
                        ?? "tool"
                    return .runningTool(activity: "Running \(firstLine(command))")
                case "tool.result":
                    return .working(activity: "Working through tool results…")
                default:
                    continue
                }
            default:
                // metadata, config.update, tools snapshots, approval
                // records: history, not state.
                continue
            }
        }
        return isFinished ? .finishedTurn(fullText: "", preview: "") : nil
    }

    private nonisolated static func text(from line: [String: Any]) -> String? {
        guard BoundedRead.name(line["type"]) == "context.append_loop_event",
              let event = line["event"] as? [String: Any],
              BoundedRead.name(event["type"]) == "content.part",
              let part = event["part"] as? [String: Any]
        else { return nil }
        return part["text"] as? String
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
