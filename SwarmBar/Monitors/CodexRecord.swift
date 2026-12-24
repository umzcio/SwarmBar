import Foundation

/// One line of a Codex rollout, as the record it holds.
///
/// Whoever owns a home writes its rollouts, and some JSON costs far more to
/// read than to hold (StrictJSONObject.parsed says which). A pass can stop
/// only between one read and the next, so the budget it has
/// (CodexCellLedger.Budget) says nothing of a single record. A quarter of a
/// megabyte of combining marks where one gives its type took ten seconds,
/// with every other user of the host waiting, and the time grows with the
/// square of their number. An object nested deep enough ended the app: three
/// kilobytes in one rollout, at every poll of its host.
///
/// So no line is parsed any other way than here, and one that holds such
/// JSON is not read. It is then what any line that cannot be read is to
/// CodexSessionParser and CodexCellLedger: one that may hold a call that is
/// waiting. Nothing Codex writes comes near the limits.
enum CodexRecord {
    /// The lines of `text`, empty ones left out. Split as bytes: as text the
    /// look for a newline goes a whole character at a time, and one may be
    /// as long as the text.
    nonisolated static func lines(of text: String) -> [Substring] {
        text.utf8.split(separator: UInt8(ascii: "\n")).map { Substring($0) }
    }

    /// `line` as the object it is, or nil when it is none or is not read.
    nonisolated static func parse(_ line: Substring) -> [String: Any]? {
        StrictJSONObject.parsed(line) as? [String: Any]
    }

    /// The same for a line as it stands in its file.
    nonisolated static func parse(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        String(bytes: line, encoding: .utf8).flatMap { parse($0[...]) }
    }
}
