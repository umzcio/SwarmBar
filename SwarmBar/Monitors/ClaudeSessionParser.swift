import Foundation

struct ParsedStatus: Equatable, Sendable {
    var status: SessionStatus
    var cwd: String?
    var attentionEventID: String? = nil
    /// The call of a Codex approval, where it is known exactly.
    var codexCall: CodexSessionParser.Call? = nil
    /// The newest thing a Codex session did is a call that has no answer yet,
    /// however long ago that was: it runs, or somebody is being asked.
    var isCallOpen = false
}

/// Maps the tail of a Claude Code session JSONL to a SessionStatus.
/// Lines are type-tagged JSON: "assistant" lines carry tool_use / text in
/// message.content, "user" lines carry prompts or tool_result items, and
/// everything else (system, mode, last-prompt, file-history-*, ...) is
/// metadata with no status meaning.
enum ClaudeSessionParser {
    static let staleAfter: TimeInterval = 30 * 60
    static let toolStaleAfter: TimeInterval = 10 * 60

    static func parse(tail: String, now: Date = .now) -> ParsedStatus? {
        parse(tail: Data(tail.utf8), now: now, isOver: { false })
    }

    /// The status a tail describes, or nil when it describes none, or when
    /// `isOver` said that its pass has no time left.
    ///
    /// Read from the end back, and no further than it takes. Any account on
    /// a watched host can write a transcript. Two million lines that say
    /// nothing held up everyone's rows there, as did one long run of
    /// combining marks where a word was looked for, and one line nested deep
    /// enough ended the app. So only what can be a record is parsed, only
    /// what is safe to (BoundedRead.json), and only what is short enough to
    /// be a word is compared with one (BoundedRead.name).
    static func parse(tail: Data, now: Date = .now, isOver: () -> Bool) -> ParsedStatus? {
        var cwd: String?
        for record in BoundedRead.Records(tail) {
            guard !isOver() else { return nil }
            guard let line = autoreleasepool(invoking: { BoundedRead.json(record) }) as? [String: Any],
                  let type = BoundedRead.name(line["type"])
            else { continue }
            if cwd == nil { cwd = BoundedRead.path(line["cwd"]) }
            let age = (line["timestamp"] as? String)
                .flatMap { date($0) }
                .map { now.timeIntervalSince($0) }

            switch type {
            case "assistant":
                if let tool = contentItems(of: line)?.last(where: { BoundedRead.name($0["type"]) == "tool_use" }) {
                    if let age, age > toolStaleAfter { return ParsedStatus(status: .idle, cwd: cwd) }
                    return ParsedStatus(status: .runningTool(activity: toolActivity(tool)), cwd: cwd)
                }
                let text = assistantText(of: line)
                guard !text.isEmpty else { continue }
                if let age, age > staleAfter { return ParsedStatus(status: .idle, cwd: cwd) }
                return ParsedStatus(
                    status: .finishedTurn(fullText: text, preview: prompt(from: text)),
                    cwd: cwd,
                    attentionEventID: (line["uuid"] as? String)
                        ?? StableID.uuid(for: String(decoding: record, as: UTF8.self)).uuidString
                )
            case "user":
                if let age, age > staleAfter { return ParsedStatus(status: .idle, cwd: cwd) }
                let hasToolResult = contentItems(of: line)?
                    .contains { BoundedRead.name($0["type"]) == "tool_result" } ?? false
                return ParsedStatus(
                    status: .working(activity: hasToolResult ? "Working through tool results…" : "Thinking…"),
                    cwd: cwd
                )
            default:
                continue
            }
        }
        return nil
    }

    /// "-Users-you-GitHub-SwarmBar" is the cwd with "/" replaced by "-".
    /// Ambiguous when path components contain hyphens; the cwd field on
    /// JSONL lines is preferred and this is only a fallback.
    static func decodeProjectDir(_ name: String) -> String? {
        guard name.hasPrefix("-") else { return nil }
        return name.replacingOccurrences(of: "-", with: "/")
    }

    private static func contentItems(of line: [String: Any]) -> [[String: Any]]? {
        guard let message = line["message"] as? [String: Any] else { return nil }
        return message["content"] as? [[String: Any]]
    }

    private static func assistantText(of line: [String: Any]) -> String {
        if let items = contentItems(of: line) {
            return items
                .compactMap { BoundedRead.name($0["type"]) == "text" ? $0["text"] as? String : nil }
                .joined(separator: " ")
        }
        return ((line["message"] as? [String: Any])?["content"] as? String) ?? ""
    }

    private static func toolActivity(_ tool: [String: Any]) -> String {
        let name = BoundedRead.name(tool["name"]) ?? "tool"
        if name == "Bash",
           let command = (tool["input"] as? [String: Any])?["command"] as? String {
            return "Running \(truncate(command.replacingOccurrences(of: "\n", with: " "), to: 48))"
        }
        return "Running \(name)"
    }

    private static func prompt(from text: String) -> String {
        let firstLine = text.utf8.split(separator: UInt8(ascii: "\n")).first.map { String(Substring($0)) } ?? text
        return truncate(firstLine.trimmingCharacters(in: .whitespaces), to: 90)
    }

    private static func truncate(_ string: String, to limit: Int) -> String {
        string.count <= limit ? string : String(string.prefix(limit)) + "…"
    }

    // ISO8601DateFormatter is documented thread-safe; the unsafe marker is
    // only quieting strict concurrency's inability to see that.
    private nonisolated(unsafe) static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let isoPlain = ISO8601DateFormatter()

    static func date(_ string: String) -> Date? {
        isoFractional.date(from: string) ?? isoPlain.date(from: string)
    }
}
