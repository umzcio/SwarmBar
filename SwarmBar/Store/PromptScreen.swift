import Foundation

/// An approval prompt as one screen drew it, and the keys that answer it.
///
/// Only a tool's own reader makes one (CodexPromptScreen, GrokPromptScreen,
/// AgyPromptScreen), and only when the prompt at the bottom of the screen
/// provably draws the very request the row showed. Every gate of a tool
/// carries the same options in the same places, so confirming an option's
/// label said nothing about which request the keys would answer: a
/// subagent's gate, another session's in the same terminal, or the next one
/// in line took the Approve meant for the one on the row.
///
/// The press finds this same prompt again in the read that presses, here in
/// the script that types and on a host in the helper, and types nothing
/// when anything about it has changed.
struct PromptAnswer: Equatable, Sendable {
    /// Every row of the prompt, from its first to the last row on the screen
    /// that is not blank, as `PromptScreen.rows` gives them.
    let rows: [String]
    /// What the row directly above `rows` must not open with, leading spaces
    /// aside: the edge of a box whose first row this is meant to be.
    var notAbove: [String] = []
    /// Openings, leading spaces aside, of which exactly one row on the whole
    /// screen may have one: the titles of a tool's prompts, since a second
    /// is text the agent wrote.
    var once: [String] = []
    /// What to press, in order: "UP", "DOWN", "ESC", "\n" for Enter, and
    /// anything else as itself, as the helper and the local script name them.
    let keys: [String]
}

enum PromptScreen {
    /// Why a screen does not prove the row's request. For the log: the person
    /// is sent to the terminal, which shows the prompt itself.
    struct Refusal: Error, Equatable, CustomStringConvertible {
        let reason: String
        init(_ reason: String) { self.reason = reason }
        var description: String { reason }
    }

    /// The screen's rows, right-trimmed of the spaces and tabs a terminal pads
    /// with, without the blank ones at the end. CR, LF and CRLF each end a
    /// row, as for the helper and for AppleScript's paragraphs. Trimmed by
    /// scalar: a space under a combining mark is one Character that is not a
    /// space, and what it draws is not blank.
    nonisolated static func rows(_ screen: String) -> [String] {
        var rows: [String] = []
        var row = String.UnicodeScalarView()
        var afterReturn = false
        func end() {
            while let last = row.last, last == " " || last == "\t" { row.removeLast() }
            rows.append(String(row))
            row = String.UnicodeScalarView()
        }
        for scalar in screen.unicodeScalars {
            if scalar == "\n", afterReturn {
                afterReturn = false
                continue
            }
            afterReturn = scalar == "\r"
            if scalar == "\r" || scalar == "\n" { end() } else { row.append(scalar) }
        }
        end()
        while rows.last?.isEmpty == true { rows.removeLast() }
        return rows
    }

    /// Whether `row` opens with one of `openings`, leading spaces aside.
    nonisolated static func opens(_ row: String, with openings: [String]) -> Bool {
        let scalars = row.unicodeScalars.drop { $0 == " " }
        return openings.contains { scalars.starts(with: $0.unicodeScalars) }
    }

    /// Whether two rows are the same scalar for scalar. String equality is
    /// canonical equivalence, which the other two copies of this check, in
    /// python and AppleScript, do not share.
    nonisolated static func same(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.elementsEqual(b.unicodeScalars)
    }

    /// Whether `screen` still ends in the prompt `answer` was read from: its
    /// rows are the last ones, the row above them is not one `notAbove`
    /// names, and exactly one row of the whole screen opens as `once` says.
    ///
    /// The press makes this check in the read that presses. This is its
    /// definition, which the script's handler and the helper's are tested
    /// against.
    nonisolated static func stillShows(_ answer: PromptAnswer, on screen: String) -> Bool {
        let rows = rows(screen)
        guard !answer.rows.isEmpty, rows.count >= answer.rows.count else { return false }
        let start = rows.count - answer.rows.count
        guard zip(rows[start...], answer.rows).allSatisfy(same) else { return false }
        if start > 0, opens(rows[start - 1], with: answer.notAbove) { return false }
        return answer.once.isEmpty || rows.filter { opens($0, with: answer.once) }.count == 1
    }
}
