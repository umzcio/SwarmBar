import Foundation
import Synchronization

/// The permission requests a Kimi Code or BearCode session has waiting, as
/// its hooks announced them.
///
/// Kimi draws one prompt at a time but announces every request by hook as
/// it is made, so two gated calls in one message raise two
/// PermissionRequests while the terminal still draws the first. The row
/// used to show whichever hook landed last, and Approve pressed "Approve
/// once" on the prompt actually drawn, which every Kimi prompt offers: the
/// person read one command and approved another. So the row offers Approve
/// only while exactly one request is known to be waiting. Each request and
/// its result carry the call's id (`tool_call_id`), which is how a result
/// is matched to its request; anything that cannot be matched leaves the
/// row saying it cannot tell which call is being asked about.
struct KimiRequestLedger: Equatable, Sendable {
    struct Request: Equatable, Sendable {
        /// The call's id, or nil when the hook named none.
        let key: String?
        let prompt: ApprovalPrompt
        /// What the terminal draws for it, where SwarmBar can say.
        let drawn: KimiDrawnRequest?
    }

    private(set) var open: [Request] = []
    /// Set when a request may be waiting that this ledger never heard of,
    /// or when a result could not be matched to the request it settled.
    /// Cleared once nothing known is left waiting.
    private(set) var uncertain = false
    /// Ids recently settled, so a request whose hook lands after its own
    /// result (each bridge is its own process) is not taken as waiting.
    private var settled: [String] = []
    private static let settledMemory = 32

    nonisolated static let ambiguousReason =
        "This session has more than one request waiting, and SwarmBar cannot tell which one the terminal is asking about. Answer it in the terminal."

    /// The one request Approve may answer: the only one waiting, with
    /// nothing unaccounted for.
    var answerable: Request? {
        guard !uncertain, open.count == 1 else { return nil }
        return open[0]
    }

    /// What the row shows, or nil when nothing is waiting.
    var shown: ApprovalPrompt? {
        if open.isEmpty { return nil }
        return answerable?.prompt ?? .unreadable(Self.ambiguousReason)
    }

    mutating func requested(_ request: Request) {
        if let key = request.key {
            if settled.contains(key) { return }
            if let index = open.firstIndex(where: { $0.key == key }) {
                open[index] = request
                return
            }
        } else if !open.isEmpty {
            // Its result could not be told from the others'.
            uncertain = true
        }
        open.append(request)
    }

    mutating func resolved(key: String?) {
        if let key {
            if let index = open.firstIndex(where: { $0.key == key }) {
                open.remove(at: index)
            } else if !settled.contains(key), !open.isEmpty {
                // A request settled that was never announced here, so
                // another may be waiting unannounced too.
                uncertain = true
            }
            settled.append(key)
            if settled.count > Self.settledMemory { settled.removeFirst(settled.count - Self.settledMemory) }
        } else if open.count == 1 {
            open.removeAll()
        } else if !open.isEmpty {
            // Which of several it settled is unknown. One fewer is waiting,
            // and none of them can be named as the one drawn.
            open.removeFirst()
            uncertain = true
        }
        if open.isEmpty { uncertain = false }
    }
}

/// Every session's ledger, shared between HookServer, which records
/// requests on the main actor, and the keystroke answerer, which reads the
/// answerable request off it at press time.
enum KimiRequests {
    private static let table = Mutex<[UUID: KimiRequestLedger]>([:])

    /// Records a request and returns what the row should show.
    nonisolated static func requested(_ id: UUID, _ request: KimiRequestLedger.Request) -> ApprovalPrompt? {
        table.withLock { table in
            table[id, default: KimiRequestLedger()].requested(request)
            return table[id]?.shown
        }
    }

    /// Records a result and returns what the row should show, or nil when
    /// nothing is left waiting.
    nonisolated static func resolved(_ id: UUID, key: String?) -> ApprovalPrompt? {
        table.withLock { table in
            guard var ledger = table[id] else { return nil }
            ledger.resolved(key: key)
            // Kept while empty: it remembers what settled, until the turn
            // ends or the session does.
            table[id] = ledger
            return ledger.shown
        }
    }

    nonisolated static func forget(_ id: UUID) {
        _ = table.withLock { $0.removeValue(forKey: id) }
    }

    nonisolated static func answerable(_ id: UUID) -> KimiRequestLedger.Request? {
        table.withLock { $0[id]?.answerable }
    }

    /// The id a Kimi-family hook gives its call. The engine sends its
    /// payload keys in snake case (`toolCallId` arrives as `tool_call_id`);
    /// the other spellings cover a build that does not.
    nonisolated static func key(_ body: [String: Any]) -> String? {
        for name in ["tool_call_id", "toolCallId", "tool_use_id"] {
            if let value = body[name] as? String, !value.isEmpty { return value }
        }
        return nil
    }
}

/// What Kimi's approval panel draws for a request, so the screen can be
/// checked against it before a digit is pressed.
///
/// Only a shell command can be told apart on screen. The panel draws it
/// whole, one "$ " line and a "· " line for each further line of the
/// command, while a file write or edit shows a preview a few lines long,
/// which two different requests can share. Everything else is nil, and
/// Approve focuses the terminal instead of pressing.
struct KimiDrawnRequest: Equatable, Sendable {
    /// The panel's header, without its "▶ " marker.
    let header: String
    let commandLines: [String]
    /// Whether the panel draws a "cwd: " line above the command. Nil when
    /// the hook did not say what the panel was given.
    let showsCwd: Bool?

    /// Whether a panel may have room for all of it. A line too long for the
    /// terminal takes more than the one row it is counted as here.
    var fitsPanel: Bool {
        commandLines.count + (showsCwd == true ? 1 : 0) < KimiAnswerCheck.maxBodyRows
    }

    init?(hookBody body: [String: Any]) {
        guard body["tool_name"] as? String == "Bash",
              let input = body["tool_input"] as? [String: Any],
              let command = input["command"] as? String, !command.isEmpty
        else { return nil }
        var description = input["description"] as? String
        var showsCwd: Bool?
        if let display = body["display"] as? [String: Any] {
            // The panel draws the display's command, so it must be the
            // command the row shows.
            guard display["kind"] as? String == "command", display["command"] as? String == command
            else { return nil }
            description = display["description"] as? String
            showsCwd = !((display["cwd"] as? String) ?? "").isEmpty
        }
        // A description is drawn on its own line, indented exactly as the
        // rest of a command too long for its line is, so a longer command
        // whose overflow reads as this request's description would draw the
        // same screen.
        if let description, !description.isEmpty { return nil }
        // Controls draw as something else, or move the cursor.
        guard !command.unicodeScalars.contains(where: {
            ($0.value < 0x20 && $0 != "\n") || $0.value == 0x7F
        }) else { return nil }
        self.header = "Run this command?"
        self.commandLines = command.components(separatedBy: "\n")
        self.showsCwd = showsCwd
    }
}

/// Whether a Kimi-family Approve or Deny may be pressed into the screen
/// read at click time, and what the press must still find there.
///
/// The digit script confirms only an option label, and every Kimi prompt
/// carries the same four. So the screen must also show, as the panel at its
/// bottom, the very request the row showed: its header, then exactly the
/// command's lines, each whole on its own line, with nothing else in the
/// panel's body that is not drawn for every command. A command too long for
/// its line, a panel scrolled or cut short, or anything below the selector
/// that reads as an option, and nothing is pressed.
enum KimiAnswerCheck {
    /// The most body rows a docked panel shows before it scrolls. A body
    /// this tall may be cut short, so it is never trusted.
    nonisolated static let maxBodyRows = 6

    /// The panel as drawn, from its header to its key hint, which the
    /// press must find unchanged at the bottom of the screen in the same
    /// read that presses the digit. Nil when the screen does not prove the
    /// row's request is the one being asked.
    nonisolated static func promptBlock(
        shown: ApprovalPrompt, screen: String, request: KimiRequestLedger.Request?
    ) -> String? {
        guard shown.offersApprove, let request, request.prompt == shown,
              let drawn = request.drawn
        else { return nil }
        let lines = normalizedLines(screen)
        let options = TuiPromptLayout.options(in: screen)
        guard options.count >= 2, let first = firstOptionLine(options, in: lines) else { return nil }

        // The key hint follows the options, and says the body is not
        // scrolled: Kimi adds "shift+↑/↓ scroll" when it is.
        var hint = first + options.count
        while hint < lines.count, lines[hint].isEmpty { hint += 1 }
        let digits = (1...min(options.count, 9)).map(String.init).joined(separator: "/")
        guard hint < lines.count,
              lines[hint].trimmingCharacters(in: .whitespaces)
                == "↑/↓ select · \(digits) choose · ↵ confirm"
        else { return nil }
        // Nothing below may read as an option: the press confirms the
        // bottom-most one, which must be this panel's.
        guard !lines[(hint + 1)...].contains(where: isOptionShaped) else { return nil }

        // Above the options: a blank line, the body, a blank line, the
        // header.
        var row = first - 1
        guard row >= 0, lines[row].isEmpty else { return nil }
        row -= 1
        var body: [String] = []
        while row >= 0, !lines[row].isEmpty {
            body.insert(lines[row], at: 0)
            row -= 1
        }
        guard row >= 1, lines[row].isEmpty else { return nil }
        row -= 1
        let header = lines[row]
        let column = header.prefix { $0 == " " }.count
        let marked = String(header.dropFirst(column))
        guard marked == "▶ \(drawn.header)" || marked.hasPrefix("▶ \(drawn.header)  "),
              !body.isEmpty, body.count < maxBodyRows,
              bodyMatches(body, drawn: drawn, column: column)
        else { return nil }
        return lines[row...hint].joined(separator: "\n")
    }

    /// The body is the command and only what Kimi draws for every command:
    /// a "cwd: " line and a "Dangerous: " warning above it. Each line of
    /// the command is whole on one line, at the header's column, which is
    /// where "· " starts a further line of the command and where the rest
    /// of a line too long to fit does not (it is indented two more).
    private nonisolated static func bodyMatches(
        _ body: [String], drawn: KimiDrawnRequest, column: Int
    ) -> Bool {
        let indent = String(repeating: " ", count: column)
        var index = 0
        let hasCwd = body[index].hasPrefix(indent + "cwd: ")
        if let shows = drawn.showsCwd, shows != hasCwd { return false }
        if hasCwd { index += 1 }
        if index < body.count, body[index].hasPrefix(indent + "Dangerous: ") { index += 1 }
        for (offset, line) in drawn.commandLines.enumerated() {
            let expected = rightTrimmed(indent + (offset == 0 ? "$ " : "· ") + line)
            guard index < body.count, body[index] == expected else { return false }
            index += 1
        }
        return index == body.count
    }

    /// The bottom-most line at which the selector's options run 1 to n,
    /// each as Kimi draws it ("▶ 1. Approve once", "  2. Reject").
    private nonisolated static func firstOptionLine(
        _ options: [TuiPromptLayout.Option], in lines: [String]
    ) -> Int? {
        guard lines.count >= options.count else { return nil }
        for start in stride(from: lines.count - options.count, through: 0, by: -1) {
            let matches = options.enumerated().allSatisfy { offset, option in
                optionText(lines[start + offset]) == "\(option.number). \(option.label)"
            }
            if matches { return start }
        }
        return nil
    }

    private nonisolated static func optionText(_ line: String) -> String {
        var text = Substring(line).drop { $0 == " " }
        if let first = text.unicodeScalars.first, TuiPromptLayout.cursorMarkers.contains(first) {
            text = text.dropFirst().drop { $0 == " " }
        }
        return String(text)
    }

    /// "N." with a digit 1 to 9 at the start, once edges and markers are
    /// trimmed, as the press script's option reader sees a line.
    private nonisolated static func isOptionShaped(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: CharacterSet(charactersIn: "▶►>❯›➜│┃▏ \t"))
        let scalars = Array(text.unicodeScalars.prefix(2))
        guard scalars.count == 2, ("1"..."9").contains(scalars[0]) else { return false }
        return scalars[1] == "."
    }

    /// The screen as the press script reads it: lines right-trimmed of
    /// spaces and tabs, which a terminal pads with.
    /// Any of CR, LF or CRLF ends a line, as for AppleScript's paragraphs.
    nonisolated static func normalizedLines(_ screen: String) -> [String] {
        screen.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { rightTrimmed(String($0)) }
    }

    /// By bytes, from the end. Taking one Character at a time off a line
    /// costs what is left of it each time, and a host's pane can hold a line
    /// of tens of thousands of spaces, which held the app up for minutes.
    private nonisolated static func rightTrimmed(_ text: String) -> String {
        let bytes = text.utf8
        guard let last = bytes.lastIndex(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") })
        else { return "" }
        return String(decoding: bytes[...last], as: UTF8.self)
    }
}
