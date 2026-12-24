import Foundation

/// Text a session row, a tooltip or a notification shows that is not an
/// approval request: a project name, an account label, a title, a status
/// line, a question, a summary.
///
/// All of it comes from somewhere SwarmBar does not control (a transcript,
/// a state file, a database column, a hook payload, a remote host), and a
/// remote account can put megabytes into one value. SwiftUI lays the text
/// out on the main thread whenever the popover opens, and a notification
/// forwards it whole. Approval requests already had a cap
/// (`ApprovalPrompt.maxScalars`); these strings had none, and the parsers
/// that shortened them counted Characters, so one Character holding
/// megabytes of combining marks passed any length check.
///
/// `AgentSession` applies this where a session is built and wherever one
/// of these fields changes, so every source passes through it and a new
/// parser cannot skip it.
enum DisplayText {
    /// Longest line, in scalars, that a row or banner is given. A cut line
    /// ends in "…" within this count.
    nonisolated static let maxScalars = 300

    /// How much of the input is looked at. Making text visible can collapse
    /// a run of combining marks into a short count, so more than the output
    /// can hold is read; anything past this is cut regardless, which keeps
    /// the work bounded however large the input.
    nonisolated static let maxInputScalars = 4 * maxScalars

    /// The text as one bounded line: every line break and tab becomes a
    /// space (by scalar, so "\r\n", U+2028 and U+0085 count), controls,
    /// format characters and long runs of combining marks are made visible
    /// as `ApprovalPreviewText.visible` does for approval requests, and
    /// anything past `maxScalars` is cut and marked.
    ///
    /// Idempotent: a line it returns comes back unchanged, so a value made
    /// safe once compares equal to the same value made safe again.
    nonisolated static func line(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let readEnd = scalars.index(
            scalars.startIndex, offsetBy: maxInputScalars, limitedBy: scalars.endIndex)
            ?? scalars.endIndex
        var flat = String.UnicodeScalarView()
        for scalar in scalars[scalars.startIndex..<readEnd] {
            switch scalar.value {
            case 0x0A, 0x0D, 0x09, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
                flat.append(" ")
            default:
                flat.append(scalar)
            }
        }
        let shown = ApprovalPreviewText.visible(String(flat)).unicodeScalars
        guard readEnd < scalars.endIndex || shown.count > maxScalars else {
            return String(shown)
        }
        var cut = String.UnicodeScalarView(shown.prefix(maxScalars - 1))
        cut.append("…")
        return String(cut)
    }

    /// The same for an optional value.
    nonisolated static func line(_ text: String?) -> String? {
        text.map { line($0) }
    }

    /// Whether `line` gives the text back as it is. It only looks, and stops
    /// at the first thing `line` would change, so it can be asked of every
    /// name in a reply that holds tens of thousands.
    nonisolated static func isLine(_ text: String) -> Bool {
        var count = 0, marks = 0
        for scalar in text.unicodeScalars {
            count += 1
            guard count <= maxScalars else { return false }
            guard !(0x20...0x7E).contains(scalar.value) else {
                marks = 0
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return false
            case .nonspacingMark, .enclosingMark: marks += 1
            default: marks = 0
            }
            guard marks <= ApprovalPreviewText.maxMarkRun else { return false }
        }
        return true
    }
}
