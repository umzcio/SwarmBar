import Foundation

/// Reads Grok Build's permission gate off the screen: whether the gate at the
/// bottom draws the very call the row showed, and the keys that answer it.
///
/// Every gate carries the same options in the same places, so confirming those
/// would press Approve into whichever gate is in front: a subagent's, which is
/// drawn in its parent's terminal, or the next one in line. What tells one gate
/// from another stands above the options, as Grok 1.0.116 draws it:
///
///       ┃
///       ┃  ›  Create a scratch file
///       ┃  │ echo hi > out.txt
///       ┃  → narrow scope
///       ┃
///       ┃  2 (●) Yes, proceed
///       ┃  3 (○) No, reject (type to add feedback)
///       ┃  4 (○) Never allow: echo
///       ┃    (○) Yes, and don't ask again for anything (always-approve mode)
///       ┃
///
///       2/4:select  │  Tab:next option  │  →:scope  │  Ctrl+c:cancel
///
/// - The key hint, last on the screen, is the only thing that says who has
///   the keys. The box looks the same while a reason is being typed or the
///   scrollback has them.
/// - The title opens the box, except on a subagent's gate, where the row above
///   it names the subagent. A pane too short for the box drops the title
///   first, then that row, then rows of the command with nothing to say so.
///   So a gate without its title may be anyone's, and may ask for more than
///   it draws.
/// - Every row of the command has a gutter: "│" where a line of it starts,
///   "┆" where one goes on. The rows are read back into a command, which must
///   be the call's own, scalar for scalar. What has a gutter is the
///   command's text whatever it looks like: a last row of "1 (○) No, deny"
///   once passed for the first option, and Deny walked up to approve.
///
/// Everything else is refused on purpose: a cut command, every other tool's
/// gate, since none draws the whole of its request, and the layouts before
/// this one, which drew the command with no gutter to read it back by.
///
/// No screen shows the rest, and the caller settles it from Grok's own records
/// and its process when it presses:
///
/// - Which session asks, in which folder, how long it would wait for the
///   command, and whether it still runs, since a suspended Grok leaves its
///   gate up.
/// - Whether the gate is for another command that looks the same. Blank lines
///   at the end are not drawn, a hyphen that does not break is drawn as one
///   that does, a "·" of the command's own at a row's edge reads as a blank,
///   and a terminal drops a character it does not know.
enum GrokPromptScreen {
    /// `tool` and `arguments` are the gated call's own, as updates.jsonl
    /// records it.
    nonisolated static func answer(
        allow: Bool, tool: String, arguments: [String: Any], screen: String
    ) -> Result<PromptAnswer, PromptScreen.Refusal> {
        do throws(PromptScreen.Refusal) {
            let call = try shellCall(tool: tool, arguments: arguments)
            let gate = try gate(on: screen)
            guard gate.command.elementsEqual(call.command.unicodeScalars) else {
                throw PromptScreen.Refusal("the gate draws another command")
            }
            guard isTitle(gate.title, of: call.description) else {
                throw PromptScreen.Refusal("the gate's title is not the call's description")
            }
            return .success(PromptAnswer(
                rows: gate.rows, notAbove: [edge],
                keys: steps(from: gate.marked, to: allow ? gate.approve : gate.reject) + ["\n"]))
        } catch {
            return .failure(error)
        }
    }

    /// Whether some gate may draw the whole of this call, as far as the call
    /// itself says. The screen may still not: a command that takes more rows
    /// than Grok gives one is cut, and how many it takes is up to the pane.
    nonisolated static func drawsWhole(tool: String, arguments: [String: Any]) -> Bool {
        guard let call = try? shellCall(tool: tool, arguments: arguments) else { return false }
        return call.command.unicodeScalars.count { $0 == "\n" } < maxRows
    }

    /// The most rows Grok gives a command, in a pane of any size. Of one that
    /// needs more it draws four and a mark, until somebody at the terminal has
    /// it open out the rest, and that person can answer it there.
    private nonisolated static let maxRows = 5

    /// Counted in rows: Grok's numbers skip, and its last option has none.
    private nonisolated static func steps(from marked: Int, to wanted: Int) -> [String] {
        Array(repeating: wanted < marked ? "UP" : "DOWN", count: abs(wanted - marked))
    }

    // MARK: - The call

    /// The command and description of a shell call that a gate can be held to.
    private nonisolated static func shellCall(
        tool: String, arguments: [String: Any]
    ) throws(PromptScreen.Refusal) -> (command: String, description: String) {
        guard tool == GrokUpdatesParser.shellTool else {
            throw PromptScreen.Refusal("only a shell command's gate draws its whole request")
        }
        for (name, value) in arguments where !isExpected(name, value) {
            throw PromptScreen.Refusal("the call carries an argument the gate does not draw")
        }
        guard let command = arguments["command"] as? String,
              let description = arguments["description"] as? String,
              command.unicodeScalars.contains(where: { $0 != " " && $0 != "\n" })
        else { throw PromptScreen.Refusal("the call has no command, or no description") }
        let scalars = Array(command.unicodeScalars)
        if let feed = scalars.lastIndex(of: "\n"), scalars[feed...].allSatisfy({ $0 == "\n" || $0 == " " }) {
            throw PromptScreen.Refusal("the command ends in blank lines, which Grok does not draw")
        }
        guard isDrawnAsItself(scalars) else {
            throw PromptScreen.Refusal("the command holds text that Grok draws like other text")
        }
        return (command, description)
    }

    /// Grok ignores an argument it does not know, but the row has shown it.
    /// Of those it knows, the last three only say when it stops waiting for
    /// the command and leaves it running, and `variant` is what it adds when
    /// it records the call as it will run it.
    private nonisolated static func isExpected(_ name: String, _ value: Any) -> Bool {
        switch name {
        case "command", "description": value is String
        case "variant": value as? String == "Bash"
        case "block_until_ms", "timeout", "is_background":
            value is NSNumber || value is String || value is NSNull
        default: false
        }
    }

    /// Whether the command is drawn as it is written: it holds nothing Grok
    /// escapes, none of the escapes typed out, no dot, which is how a blank at
    /// a row's edge is drawn, and no hyphen that Grok draws as a plain one.
    private nonisolated static func isDrawnAsItself(_ command: [Unicode.Scalar]) -> Bool {
        command.indices.allSatisfy { index in
            switch command[index] {
            case "\n": true
            case "·", "\u{2011}": false
            case "\\":
                !["t", "r", "u{"].contains { command[(index + 1)...].opens(with: $0) }
            default: !isEscaped(command[index])
            }
        }
    }

    /// Whether Grok draws a scalar as an escape: controls, invisible
    /// characters and every blank but the space. One that this system does
    /// not know yet is taken for invisible.
    private nonisolated static func isEscaped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .unassigned, .lineSeparator, .paragraphSeparator: true
        case .spaceSeparator: scalar != " "
        default: scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}"
        }
    }

    /// Whether `title` is what Grok draws for this description, which is the
    /// model's own words on one row. It proves nothing about the command. It
    /// tells apart two calls that share one.
    private nonisolated static func isTitle(_ title: Text, of description: String) -> Bool {
        let words = description.unicodeScalars.drop { $0.properties.isWhitespace }
        guard let end = words.lastIndex(where: { !$0.properties.isWhitespace }) else {
            // With none, Grok names the programs it found in the command.
            return title.opens(with: "Allow ") && (title.last == "?" || title.last == "…")
        }
        var drawn = String.UnicodeScalarView()
        for scalar in words[...end] {
            switch scalar {
            case "\n": drawn += "\\n".unicodeScalars
            case "\t": drawn += "\\t".unicodeScalars
            case "\r": drawn += "\\r".unicodeScalars
            case "\u{2011}": drawn.append("-")
            case _ where isEscaped(scalar):
                drawn += "\\u{\(String(scalar.value, radix: 16))}".unicodeScalars
            default: drawn.append(scalar)
            }
        }
        if title.elementsEqual(drawn) { return true }
        let kept = title.dropLast()
        return title.last == "…" && !kept.isEmpty && kept.count < drawn.count && drawn.starts(with: kept)
    }

    // MARK: - The gate

    private typealias Text = ArraySlice<Unicode.Scalar>

    private struct Gate {
        /// From the box's first row to the last on the screen.
        var rows: [String]
        var title: Text
        /// What the gutter rows spell.
        var command: [Unicode.Scalar]
        /// Where the options that matter stand among the options.
        var marked: Int
        var approve: Int
        var reject: Int
    }

    private struct Option {
        var number: Int?
        var marked: Bool
        var label: Text
    }

    private nonisolated static let edge = "┃"
    private nonisolated static let approveOnce = "Yes, proceed"
    private nonisolated static let reject = "No, reject (type to add feedback)"
    /// Always the last option, and the only one without a number.
    private nonisolated static let alwaysApprove =
        "Yes, and don't ask again for anything (always-approve mode)"
    /// Each saves a rule, and names it: never an answer to the one call.
    private nonisolated static let savedAnswers = ["Never allow: ", "Always allow: "]

    /// The gate `screen` ends in.
    private nonisolated static func gate(on screen: String) throws(PromptScreen.Refusal) -> Gate {
        let rows = lastRows(of: screen)
        guard let last = rows.last, let hint = keyHint(last) else {
            throw PromptScreen.Refusal("the last row is not the key hint of a gate's options")
        }
        // Between the box and the hint stands a blank row, or the person's
        // own status line, or in a short pane nothing.
        var end = rows.count - 1
        if end > 0, !PromptScreen.opens(rows[end - 1], with: [edge]) { end -= 1 }
        var start = end
        var box: [Text] = []
        while start > 0, let said = boxText(rows[start - 1], indent: hint.indent) {
            box.append(said)
            start -= 1
        }
        guard !box.isEmpty else { throw PromptScreen.Refusal("no box stands above the key hint") }
        // Above it stands a blank row, or in a short pane, which is drawn one
        // column in, the turn's status row. Anything else is where the first
        // rows of the box were: a suspended Grok leaves its gate on the
        // screen, whole but for the shell's prompt there, and the shell has
        // the keys. Up and Enter would run its last command again.
        guard start > 0, !PromptScreen.opens(rows[start - 1], with: [edge]),
              hint.indent == 1 ? rows[start - 1].hasSuffix("[stop]") : rows[start - 1].isEmpty
        else { throw PromptScreen.Refusal("what stands above the box is not what Grok draws there") }

        box.reverse()
        if box.first?.isEmpty == true { box.removeFirst() }
        if box.last?.isEmpty == true { box.removeLast() }
        var rest = box[...]
        guard var title = rest.popFirst(), title.take("›  ") else {
            throw PromptScreen.Refusal(
                rest.contains { $0.opens(with: "›  ") }
                    ? "a row above the title names another agent"
                    : "the title is not drawn, so whose gate this is cannot be told")
        }
        guard keepsToItsRow(title) else { throw runsOver }
        let command = try takeCommand(from: &rest)
        takeAsides(from: &rest)
        let options = try options(rest, first: hint.first, last: hint.last)
        return Gate(
            rows: Array(rows[start...]), title: title, command: command,
            marked: options.marked, approve: options.approve, reject: options.reject)
    }

    /// More than any screen holds. A terminal can hand over its whole
    /// history with the screen, and the gate is at the end of it.
    nonisolated static let maxScalars = 200_000

    private nonisolated static func lastRows(of screen: String) -> [String] {
        let scalars = screen.unicodeScalars
        guard let cut = scalars.index(scalars.endIndex, offsetBy: -maxScalars, limitedBy: scalars.startIndex)
        else { return PromptScreen.rows(screen) }
        // The first of these may be only the end of a row, and look blank.
        return Array(PromptScreen.rows(String(scalars[cut...])).dropFirst())
    }

    /// The key hint while the options have the keys: the numbers of the
    /// first and last of them, and how far in the screen is drawn. Nil while
    /// anything else has them.
    private nonisolated static func keyHint(_ row: String) -> (indent: Int, first: Int, last: Int)? {
        var text = Array(row.unicodeScalars)[...]
        let indent = text.prefix { $0 == " " }.count
        text.removeFirst(indent)
        guard (1...2).contains(indent),
              let first = text.takeDigit(), text.take("/"), let last = text.takeDigit(),
              text.take(":select  │  Tab:next option"), text.isEmpty || text.opens(with: "  │  ")
        else { return nil }
        return (indent, first, last)
    }

    /// What a row of the box says, or nil for a row that is not one.
    private nonisolated static func boxText(_ row: String, indent: Int) -> Text? {
        var text = Array(row.unicodeScalars)[...]
        guard text.take(String(repeating: " ", count: indent) + edge) else { return nil }
        return text.isEmpty || text.take("  ") ? text : nil
    }

    /// The command spelled by the gutter rows that open `rows`, which are
    /// taken off them. It needs no knowledge of where Grok breaks a line.
    private nonisolated static func takeCommand(
        from rows: inout ArraySlice<Text>
    ) throws(PromptScreen.Refusal) -> [Unicode.Scalar] {
        var lines: [[Unicode.Scalar]] = []
        while var row = rows.first, let gutter = row.popFirst(), gutter == "│" || gutter == "┆" {
            let goesOn = gutter == "┆"
            // The blank a line was broken at, when its row had no room for it.
            let blank = goesOn && row.take("·")
            guard row.isEmpty || blank || row.take(" "), !goesOn || !lines.isEmpty else {
                throw PromptScreen.Refusal("a row of the command cannot be read")
            }
            guard keepsToItsRow(row) else { throw runsOver }
            let text = (blank ? [" "] : []) + undotted(row, goesOn: goesOn)
            if goesOn { lines[lines.count - 1] += text } else { lines.append(text) }
            rows.removeFirst()
        }
        guard !lines.isEmpty else { throw PromptScreen.Refusal("the gate draws no command") }
        // The mark says how to see the rest, or stands alone when a row
        // further down says it.
        if rows.first?.first == "…" { throw PromptScreen.Refusal("the command is cut") }
        return Array(lines.joined(separator: ["\n"]))
    }

    private nonisolated static let runsOver = PromptScreen.Refusal(
        "a row of the gate may run over into the next")

    /// Whether a row's text stays on the row in any terminal. Where one draws
    /// characters wider than Grok counts them, the row runs over the edge
    /// into the next, and what lands there stays when only the upper row is
    /// drawn again: a title full of new emoji put words of its own at the end
    /// of the command that way. Grok leaves four columns free at the right of
    /// every row, and a character is at most two too wide, so two may pass.
    private nonisolated static func keepsToItsRow(_ text: Text) -> Bool {
        text.count(where: mayBeWider) <= 2
    }

    /// Whether a terminal may give a scalar more columns than Grok does.
    /// They go by different versions of Unicode, which adds characters and
    /// has made old symbols and signs for numbers wide, and they differ over
    /// what joins the character before it: skin tones, flags, vowel signs.
    /// Letters, digits, punctuation and accents have kept their width.
    private nonisolated static func mayBeWider(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return false }
        switch scalar.value {
        // Conjoining jamo and the halfwidth sound marks: letters that join.
        case 0x1100...0x11FF, 0xA960...0xA97F, 0xD7B0...0xD7FF, 0xFF9E...0xFF9F: return true
        default: break
        }
        switch scalar.properties.generalCategory {
        case .otherSymbol, .modifierSymbol, .otherNumber, .spacingMark, .privateUse: return true
        default: return (scalar.properties.age?.major ?? .max) > 15
        }
    }

    /// A row's text with the blanks at its edges as blanks again: those that
    /// end it, and those that open a row a line goes on in.
    private nonisolated static func undotted(_ row: Text, goesOn: Bool) -> [Unicode.Scalar] {
        let opening = goesOn ? row.prefix { $0 == "·" }.count : 0
        let text = row.dropFirst(opening)
        let ending = text.reversed().prefix { $0 == "·" }.count
        return Array(repeating: " ", count: opening) + text.dropLast(ending)
            + Array(repeating: " ", count: ending)
    }

    /// Takes off the rows Grok may put between the command and the options,
    /// each at most once and in this order. None changes what the options
    /// answer: why it asks at all, how far a saved rule would reach, and
    /// what its reviewer made of the call, in the reviewer's words but all
    /// on the one row.
    private nonisolated static func takeAsides(from rows: inout ArraySlice<Text>) {
        @discardableResult func take(_ isExpected: (Text) -> Bool) -> Bool {
            guard let row = rows.first, isExpected(row) else { return false }
            rows.removeFirst()
            return true
        }
        take {
            $0.reads("A permission rule asks before this action.")
                || $0.reads("Auto-review can't approve this action on its own.")
        }
        take { row in
            row.reads("e edit pattern") || ["→ narrow scope", "← widen scope", "←/→ widen/narrow scope"]
                .contains { row.reads($0) || row.reads($0 + " · e edit pattern") }
        }
        take(\.isEmpty)
        let reviewed = take {
            $0.reads("Auto-review couldn't review this action.")
                || $0.reads("Auto-review blocked this action.")
                || $0.opens(with: "Auto-review blocked this action: ")
        }
        if reviewed { take(\.isEmpty) }
    }

    /// Where the marked option, the once-only approve and the plain reject
    /// stand among the options, which must be a shell gate's and the ones
    /// the key hint names, all of them.
    private nonisolated static func options(
        _ rows: ArraySlice<Text>, first: Int, last: Int
    ) throws(PromptScreen.Refusal) -> (marked: Int, approve: Int, reject: Int) {
        var options: [Option] = []
        for var row in rows {
            if let option = option(row) {
                options.append(option)
            } else if row.take("      "), let broken = options.last, broken.number == nil {
                // A narrow pane breaks the last label, and puts the rest of
                // it below.
                options[options.count - 1].label += [" "] + row
            } else {
                throw PromptScreen.Refusal("the box holds a row this reader does not know")
            }
        }
        guard let blanket = options.last, blanket.number == nil, blanket.label.reads(alwaysApprove) else {
            throw PromptScreen.Refusal("the options do not end in the always-approve row")
        }
        let numbers = options.dropLast().map { $0.number ?? 0 }
        guard numbers.first == first, numbers.last == last,
              zip(numbers, numbers.dropFirst()).allSatisfy({ $0 < $1 })
        else { throw PromptScreen.Refusal("the options are not the ones the key hint names") }

        let approvals = options.indices.filter { options[$0].label.reads(approveOnce) }
        let rejects = options.indices.filter { options[$0].label.reads(reject) }
        let saved = options.filter { option in savedAnswers.contains { option.label.opens(with: $0) } }
        // A reason typed on the reject takes the place of its label, and
        // stays there when the options have the keys again.
        guard approvals.count == 1, rejects.count == 1, saved.count == options.count - 3 else {
            throw PromptScreen.Refusal("the options are not a shell command's")
        }
        let marked = options.indices.filter { options[$0].marked }
        guard marked.count == 1 else { throw PromptScreen.Refusal("not exactly one option is marked") }
        return (marked[0], approvals[0], rejects[0])
    }

    /// "2 (●) Yes, proceed", or with two blanks for the number.
    private nonisolated static func option(_ row: Text) -> Option? {
        var text = row
        let number = text.takeDigit()
        guard text.take(number == nil ? "  (" : " (") else { return nil }
        let marked = text.take("●")
        guard marked || text.take("○"), text.take(") "), let first = text.first, first != " "
        else { return nil }
        return Option(number: number, marked: marked, label: text)
    }
}

/// Read by scalar: a mark on a box character or a digit makes another
/// Character of it, and canonical equivalence takes one text for another.
private extension ArraySlice<Unicode.Scalar> {
    func reads(_ text: String) -> Bool { elementsEqual(text.unicodeScalars) }

    func opens(with text: String) -> Bool { starts(with: text.unicodeScalars) }

    /// Takes `text` off the front, when that is what stands there.
    mutating func take(_ text: String) -> Bool {
        guard opens(with: text) else { return false }
        removeFirst(text.unicodeScalars.count)
        return true
    }

    mutating func takeDigit() -> Int? {
        guard let first, let digit = Int(String(first)), (1...9).contains(digit) else { return nil }
        removeFirst()
        return digit
    }
}
