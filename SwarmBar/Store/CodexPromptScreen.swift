import Foundation

/// Reads Codex's "run the following command?" prompt off the screen, and
/// says what to press only when it asks for exactly the row's command.
///
/// The rollout says a call is waiting. It never says the prompt is on this
/// screen: the call may be approved and running already, or another thread's
/// prompt, another agent or a shell may be in front, and a bare `y` answers
/// whatever is. Codex draws a command whole and wraps it by a fixed rule, so
/// the rows it must be showing follow from the command, and are compared.
///
/// A match proves every character of the command, in order. These no screen
/// can show, and the caller settles them by reading the rollout again:
///
/// - What ended a row. A space where the text wrapped, a newline, and the cut
///   in a word longer than the row all draw alike, as do blanks at its end.
/// - The working directory and the shell, neither of which the prompt names.
/// - Whether the prompt's own command holds something Codex leaves out. It
///   does not draw a tab or an escape, so a command with one looks like the
///   same text without it, and it counts rows in 16 bits, so a command of
///   65,536 rows or more can look like its first few, with no mark of a cut.
enum CodexPromptScreen {
    /// `command` is the escalated call's own command, without the workdir
    /// line the row adds. `columns` is the pane's width.
    ///
    /// The prompt has a blank row between its parts, and the highlighted
    /// option is the only row that starts in the first column:
    ///
    ///       Would you like to run the following command?
    ///       Thread: ...              another thread's request
    ///       Environment: local
    ///       Reason: ...              the agent's words, any number of rows
    ///       Permission rule: ...     a request for more than the sandbox gives
    ///       $ the command
    ///     › 1. Yes, proceed (y)
    ///       2. No, and tell Codex what to do differently (esc)
    ///       Press enter to confirm or esc to cancel
    nonisolated static func answer(
        allow: Bool, command: String, screen: String, columns: Int
    ) -> Result<PromptAnswer, PromptScreen.Refusal> {
        func refuse(_ reason: String) -> Result<PromptAnswer, PromptScreen.Refusal> {
            .failure(PromptScreen.Refusal(reason))
        }
        guard drawsWhole(command) else {
            return refuse("the command holds a character the screen cannot show")
        }
        // Narrower than this the footer wraps, and the prompt has no last row
        // to be told by.
        guard columns >= footer.unicodeScalars.count else {
            return refuse("the pane is too narrow for the prompt")
        }
        guard let expected = rows(of: command, after: "$ ", columns: columns),
              let title = rows(of: question, columns: columns)
        else { return refuse("the command holds a character whose width is in doubt") }

        let rows = PromptScreen.rows(screen)
        guard let last = rows.last, PromptScreen.same(last, footer) else {
            return refuse("the screen does not end in a Codex approval prompt")
        }
        guard let option = rows.lastIndex(where: { starts($0, with: "› ") }),
              offers(rows[option], allow: allow)
        else { return refuse("the highlighted option is not the one that approves once") }

        // On the whole screen, not just in the prompt. One that is not cut
        // off always shows its own title, so with a second title one of them
        // is text the agent wrote. A title inside a command made the end of
        // that command pass for a smaller request, and inside a file name it
        // made a file edit pass for a command, since the prompt for an edit
        // has the same first option and the same last row.
        let titles = rows.indices.filter { PromptScreen.opens(rows[$0], with: titleOpenings) }
        guard titles.count == 1, let top = titles.first else {
            return refuse("the screen has \(titles.count) approval titles")
        }
        let blank = top + title.count
        guard blank < option, rows[top..<blank].elementsEqual(title, by: PromptScreen.same),
              rows[blank].isEmpty
        else { return refuse("the prompt on screen is not for running a command") }
        let body = rows[(blank + 1)..<option]

        // The rows that did not fit are counted right above the options. A
        // command can spell that row out, and is then refused as well.
        guard let bottom = body.last(where: { !$0.isEmpty }), !countsHiddenRows(bottom) else {
            return refuse("the prompt is cut off")
        }
        // The command's first row always starts with "$ ", so when only one
        // row does, that is it. The reason above needs no reading then: it is
        // the agent's text, and can be made to wrap into any row at all.
        let starting = body.indices.filter {
            PromptScreen.same(body[$0], "  $") || starts(body[$0], with: "  $ ")
        }
        guard starting.count == 1, let start = starting.first else {
            return refuse("\(starting.count) rows start as a command does")
        }

        // What the row says nothing of.
        let header = body[..<start]
        let first = header.first ?? ""
        guard !starts(first, with: "  Thread: ") else {
            return refuse("the prompt is another thread's")
        }
        guard !starts(first, with: "  Environment: ") || PromptScreen.same(first, "  Environment: local") else {
            return refuse("the prompt is for another environment")
        }
        guard !header.contains(where: { starts($0, with: "  Permission rule: ") }) else {
            return refuse("the prompt asks for permissions the row does not show")
        }

        guard withoutBlankEnd(body[start...]).elementsEqual(
            withoutBlankEnd(expected[...]), by: PromptScreen.same)
        else { return refuse("the prompt is for another command") }

        return .success(PromptAnswer(
            rows: Array(rows[top...]), once: titleOpenings, keys: [allow ? "y" : "ESC"]))
    }

    /// Whether some prompt may draw the whole of a command, as far as its
    /// characters say. `text` may hold more than the command, as a row does.
    nonisolated static func drawsWhole(_ text: String) -> Bool { text.unicodeScalars.allSatisfy(isDrawn) }

    // MARK: - The prompt's own rows

    private static let question = "Would you like to run the following command?"
    private static let footer = "  Press enter to confirm or esc to cancel"
    /// How the title of every Codex approval prompt opens: running a command,
    /// editing files, typing into a terminal, granting permissions; reaching
    /// the network; and a tool server's form it cannot draw.
    private static let titleOpenings = ["Would you like to ", "Do you want to approve ", "Codex cannot display "]

    /// Whether the highlighted option is the first one, "Yes, proceed", with
    /// `y` as its key when `y` is what will be pressed: it can be rebound.
    /// ESC is not on this row, and the footer has already named it.
    private nonisolated static func offers(_ row: String, allow: Bool) -> Bool {
        let approve = "› 1. Yes, proceed"
        return PromptScreen.same(row, approve + " (y)")
            || !allow && (PromptScreen.same(row, approve)
                || starts(row, with: approve + " (") && row.unicodeScalars.last == ")")
    }

    /// Whether a row is "  [… 67 lines]", with or without the key that shows
    /// them all.
    private nonisolated static func countsHiddenRows(_ row: String) -> Bool {
        guard starts(row, with: "  [… ") else { return false }
        let count = row.unicodeScalars.dropFirst(5)
        let rest = count.drop { ("0"..."9").contains($0) }
        return rest.count < count.count && rest.starts(with: " lines]".unicodeScalars)
    }

    private nonisolated static func starts(_ row: String, with text: String) -> Bool {
        row.unicodeScalars.starts(with: text.unicodeScalars)
    }

    private nonisolated static func withoutBlankEnd(_ rows: ArraySlice<String>) -> ArraySlice<String> {
        rows[..<((rows.lastIndex { !$0.isEmpty }).map { $0 + 1 } ?? rows.startIndex)]
    }

    // MARK: - Wrapping

    /// One grapheme cluster, and the columns it takes.
    private struct Cell {
        let text: Character
        let width: Int
        let isBlank: Bool
    }

    /// The rows Codex draws `text` on, without the blanks at their ends, or
    /// nil when the width of a character is in doubt. Each line wraps by
    /// itself, two columns in from either side of the pane.
    private nonisolated static func rows(
        of text: String, after prefix: String = "", columns: Int
    ) -> [String]? {
        var rows: [String] = []
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            // Apart, as Codex has them: a mark at the start of the command
            // does not sit on the space before it.
            guard let start = cells(index == 0 ? prefix : ""), let rest = cells(String(line))
            else { return nil }
            rows += wrap(start + rest, limit: columns - 4).map(drawn)
        }
        return rows
    }

    private nonisolated static func drawn(_ cells: [Cell]) -> String {
        var row = String.UnicodeScalarView("  ".unicodeScalars)
        for cell in cells { row.append(contentsOf: cell.text.unicodeScalars) }
        while row.last == " " { row.removeLast() }
        return String(row)
    }

    /// How ratatui, which Codex draws with, wraps one line when it keeps
    /// blanks (WordWrapper in its reflow.rs, with trim off), step for step.
    /// A word that does not fit goes to the next row, and one longer than a
    /// row is cut. The blanks before it fill the row it left, one more is
    /// dropped, and the rest lead the next row.
    private nonisolated static func wrap(_ line: [Cell], limit: Int) -> [[Cell]] {
        var rows: [[Cell]] = []
        var row: [Cell] = [], word: [Cell] = []
        var blanks: ArraySlice<Cell> = []
        var rowWidth = 0, wordWidth = 0, blankWidth = 0
        var afterWord = false
        for cell in line {
            if afterWord && cell.isBlank || row.isEmpty && wordWidth + blankWidth + cell.width > limit {
                row += blanks
                row += word
                rowWidth += blankWidth + wordWidth
                blanks = []
                word = []
                blankWidth = 0
                wordWidth = 0
            }
            if rowWidth + blankWidth + wordWidth >= limit {
                var room = max(limit - rowWidth, 0)
                rows.append(row)
                row = []
                rowWidth = 0
                while let blank = blanks.first, blank.width <= room {
                    room -= blank.width
                    blankWidth -= blank.width
                    blanks.removeFirst()
                }
                if cell.isBlank && blanks.isEmpty { continue }
            }
            if cell.isBlank {
                blanks.append(cell)
                blankWidth += cell.width
            } else {
                word.append(cell)
                wordWidth += cell.width
            }
            afterWord = !cell.isBlank
        }
        row += blanks
        row += word
        if !row.isEmpty || rows.isEmpty { rows.append(row) }
        return rows
    }

    // MARK: - Characters

    /// Whether a scalar of the command would be on the screen at all.
    private nonisolated static func isDrawn(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar == "\n" || (" "..."~").contains(scalar) }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
            return false
        default:
            return !scalar.properties.isDefaultIgnorableCodePoint || scalar == drawAsEmoji
        }
    }

    private nonisolated static func cells(_ line: String) -> [Cell]? {
        var cells: [Cell] = []
        for cluster in line {
            guard let width = width(of: cluster) else { return nil }
            // A no-break space is part of its word to Codex.
            let isBlank = cluster.unicodeScalars.allSatisfy(\.properties.isWhitespace) && cluster != "\u{A0}"
            cells.append(Cell(text: cluster, width: width, isBlank: isBlank))
        }
        return cells
    }

    /// The columns Codex gives a grapheme cluster, or nil unless a terminal
    /// is known to give it the same.
    ///
    /// Guessing would not only miss. Codex counts U+270C as one column and
    /// tmux 3.7b draws it as two, so a row of them runs past the edge of the
    /// pane, and what follows lands at the start of the next row, where Codex
    /// then draws the rest of the command over it. The screen was left
    /// showing a harmless command, and `y` ran the one with the hidden
    /// middle. The first such character of a row always stays on the screen,
    /// so it is in any command that matches, and refusing it there is enough.
    ///
    /// Characters Unicode calls ambiguous, such as Cyrillic letters and box
    /// lines, count as the one column every terminal gives them unless a
    /// person has set it to give them two.
    private nonisolated static func width(of cluster: Character) -> Int? {
        var scalars = cluster.unicodeScalars[...]
        guard let base = scalars.popFirst() else { return nil }
        var total: Int
        if scalars.first == drawAsEmoji {
            guard base.properties.isEmoji, isInCodexsTable(base), !isFlagLetter(base) else { return nil }
            total = 2
            scalars.removeFirst()
        } else {
            guard let own = width(of: base) else { return nil }
            total = own
        }
        for scalar in scalars {
            // Marks, and the vowel and final of a Hangul syllable, add none.
            // Thai and halfwidth katakana have a vowel and marks that add one.
            guard let added = width(of: scalar), added < 2 else { return nil }
            total += added
        }
        return total > 0 ? total : nil
    }

    /// The columns one scalar takes by itself, or nil when that is in doubt.
    /// Every number given here is the one that both unicode-width 0.2.1,
    /// which Codex counts with, and tmux 3.7b give.
    private nonisolated static func width(of scalar: Unicode.Scalar) -> Int? {
        if scalar.isASCII { return 1 }
        guard isInCodexsTable(scalar), !isFlagLetter(scalar) else { return nil }
        if hangulVowelsAndFinals.contains(scalar.value) { return 0 }
        let properties = scalar.properties
        if properties.isEmojiPresentation { return 2 }
        let isWide = wide.contains { $0.contains(scalar.value) }
        guard isWide || narrow.contains(where: { $0.contains(scalar.value) }) else { return nil }
        switch properties.generalCategory {
        case .nonspacingMark, .enclosingMark: return 0
        case .spacingMark: return nil
        default: break
        }
        if isWide { return 2 }
        // Hands and people: one column to Codex and two to tmux.
        return properties.isEmojiModifierBase ? nil : 1
    }

    /// Codex counts by the tables of Unicode 16. Whatever is newer is one
    /// column to it, though a terminal may know better.
    private nonisolated static func isInCodexsTable(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.age.map { $0 <= (16, 0) } ?? false
    }

    /// Two of these make a flag of two columns, and one alone is drawn as
    /// one column or two.
    private nonisolated static func isFlagLetter(_ scalar: Unicode.Scalar) -> Bool {
        (0x1F1E6...0x1F1FF).contains(scalar.value)
    }

    /// U+FE0F, which makes an emoji of the character before it.
    private static let drawAsEmoji: Unicode.Scalar = "\u{FE0F}"
    /// The Mac writes a Hangul syllable of a file name as its letters.
    private static let hangulVowelsAndFinals: ClosedRange<UInt32> = 0x1160...0x11FF

    /// The scalars of one column, marks aside, and below those of two, emoji
    /// aside. What is in neither is refused.
    private static let narrow: [ClosedRange<UInt32>] = [
        0xA0...0x8FF,           // Latin, Greek, Cyrillic, Armenian, Hebrew, Arabic
        0xE00...0xE7F,          // Thai
        0x1D00...0x1FFF,        // more Latin and Greek
        0x2010...0x2027, 0x202F...0x205E,   // punctuation
        0x2070...0x2BFF,        // signs, arrows, lines, shapes and symbols
        0xFF61...0xFF9F,        // halfwidth katakana
    ]
    private static let wide: [ClosedRange<UInt32>] = [
        0x1100...0x115E,        // Hangul initials
        0x2329...0x232A, 0x2630...0x2637, 0x268A...0x268F,  // the symbols among the narrow ones
        0x2E80...0x303E, 0x3041...0x3247, 0x3250...0xA4C6,  // Chinese, Japanese and Yi
        0xAC00...0xD7A3,        // Hangul syllables
        0xF900...0xFAFF, 0xFE30...0xFE6B, 0xFF01...0xFF60, 0xFFE0...0xFFE6,  // their other forms
        0x20000...0x3FFFD,      // rarer Chinese
    ]
}
