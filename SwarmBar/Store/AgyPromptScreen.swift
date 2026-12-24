import Foundation

/// Reads Antigravity's permission gate, or its question, off the bottom of
/// the terminal, and gives the keys that answer it.
///
/// Every gate carries the same few options, so a label says nothing about
/// which call the keys would answer, and a subagent's prompts are drawn in
/// the same terminal. A gate is one frame, read here from the bottom up:
///
///     Create file
///     ───────────────────────────────────── as wide as the terminal
///
///     /work/app/notes.txt  +1
///       1  +  hello
///
///     Allow creation of this file?
///     > 1. Yes, allow creation
///       2. No, deny creation
///
///       ↑/↓ Navigate · tab Amend · f full diff
///     esc to cancel                             the model
///
/// and it is answered only when the rows between the rule and the title are
/// exactly the ones agy draws for the row's request. The frame takes the
/// place of agy's prompt box, so nothing but the status line can follow it,
/// and text in the transcript, which has that box below it, is never taken
/// for one. A command that wraps, a preview cut short, and every gate that
/// names a tool without its arguments go to the terminal.
///
/// So does any gate while a subagent shows on the screen, in one of two
/// ways. Its alert stands right above the conversation's gate and takes the
/// keys the moment that is gone, "Yes, approve" first. Its question, opened
/// in its panel, is the very frame the conversation's own would be, under
/// the panel's title or line count.
///
/// Only the create gate and the question have been seen on a screen, in
/// August 2026. The rest is how agy 1.6.1 draws them by its own code, so
/// nothing here is lenient: a gate drawn any other way is refused.
///
/// The screen alone never proves a request whole. agy leaves out what it
/// cannot draw and marks none of it, so two requests can look the same. As
/// far as its code tells, what can be missing is:
///
/// - whatever a row has no room for. A new file's path is not wrapped, so
///   behind enough spaces it can go on unseen. And unless the terminal
///   offers better, agy adds up the parts of an emoji, so one of enough
///   parts fits nowhere and ends its row at any column.
/// - what a carriage return goes back over, control sequences and the text
///   in them, characters that take no room, spaces at the end of a line,
///   and how a line or a file ends.
/// - the first rows of a frame taller than the terminal. The last ones of a
///   long question or path can spell a whole frame, rule and all, and leave
///   only that on the screen.
/// - the arguments no gate names, such as the directory a command runs in.
/// - which conversation is the one open in the terminal.
///
/// So the caller settles it from agy's own files, and presses only if this
/// conversation is the open one and its database, read after the screen as
/// well as before it, has the same one step waiting for the same request.
enum AgyPromptScreen {
    /// What the conversation's waiting step asks about, from its database.
    enum Request: Equatable, Sendable {
        case command(String)                       // run_command's CommandLine
        case fileRead(path: String)                // read_file and the like
        case url(String)
        case create(path: String, content: String) // write_file, write_to_file
        case question(text: String, options: [String])
        case other(String)                         // named, but no gate draws it whole
    }

    private typealias Refusal = PromptScreen.Refusal

    /// Past this a screen is not read: the most a capture on a host may
    /// hold, and far more than any terminal shows. Up to it, every row is
    /// looked at a fixed number of times.
    nonisolated static let maxScreenBytes = 1 << 20

    nonisolated static func answer(allow: Bool, request: Request, screen: String)
        -> Result<PromptAnswer, PromptScreen.Refusal> {
        Result { () throws(Refusal) in
            let gate = try gate(on: screen)
            guard gate.start > 0 else {
                throw Refusal("the gate begins the screen, which may hide a subagent's prompt above it")
            }
            let (option, opening) = try option(answering: request, allow: allow, on: gate)
            let step = option < gate.cursor ? "UP" : "DOWN"
            let answer = PromptAnswer(
                rows: gate.rows, notAbove: subagentRightAbove, once: [opening] + subagentAnywhere,
                keys: Array(repeating: step, count: abs(option - gate.cursor)) + ["\n"])
            guard PromptScreen.stillShows(answer, on: screen) else {
                throw Refusal("a card or a subagent's panel shows, or a second row opens as the gate's own does")
            }
            return answer
        }
    }

    /// Whether some gate may draw the whole of `request`, as far as the
    /// request itself says. How wide and how tall the terminal is decides the
    /// rest.
    nonisolated static func drawsWhole(_ request: Request) -> Bool {
        do throws(Refusal) {
            switch request {
            case .command(let text), .fileRead(path: let text), .url(let text):
                _ = try whole(text)
            case .create(let path, let content):
                _ = (try whole(path), try lines(of: content, upTo: maxRows))
            case .question(let text, let options):
                _ = try whole(text)
                return options.count <= maxOptions
                    && ["approve", "deny"].allSatisfy { word in options.count { $0.lowercased() == word } == 1 }
            case .other:
                return false
            }
            return true
        } catch {
            return false
        }
    }

    /// The most options a question may be answered among. Each step to one is
    /// a key of its own, and the helper on a host does nothing else while it
    /// presses them: a question with a thousand, which whoever owns a home
    /// there can write, held up everybody on the host. A real one has a few.
    nonisolated static let maxOptions = 16

    /// More than any terminal has, and as many as a press on a host is held to.
    private nonisolated static let maxRows = 1024

    /// Whether the screen ends in agy's own gate or question at all, whatever it asks.
    /// Not while somebody writes an amendment into it, which Enter would send, and
    /// not one taller than the terminal, so a false does not say nothing is asked.
    nonisolated static func showsGate(_ screen: String) -> Bool { (try? gate(on: screen)) != nil }

    /// What a subagent's rows open with, wherever they are: the heavy bar in
    /// front of each row of its alert, and the title of its panel. The answer
    /// to a /btw question stands behind the same bar, and there Enter
    /// dismisses it. The press allows one row to open with any of these or as
    /// the gate's own does, and the gate's own is that one.
    private nonisolated static let subagentAnywhere = ["┃", "main › "]
    /// And only right above the gate: how many lines the panel has, which is
    /// what is left of it once its title has scrolled away, and the bottom
    /// edge of an alert in a whole box, should agy draw one.
    private nonisolated static let subagentRightAbove = ["(", "┗"]

    // MARK: - What answers a request

    /// A gate that draws its whole request, and what is fixed about it.
    private struct Form: Sendable {
        let header: String
        let title: String
        /// Allows this one call. The options after it allow more: for the
        /// conversation, for good, or by switching to Auto mode.
        let approve: String
        /// Refuses this one call, and saves no rule.
        let deny: String
        /// What the frame's own row opens with, and no other row on the
        /// screen may. The request is text the agent chose, and can spell a
        /// smaller frame inside the real one. The real row above it gives
        /// that away, unless it has left the top of the screen.
        let opening: String

        static let command = Form(
            header: "Command", title: "Run this command?",
            approve: "Yes, run command", deny: "No, cancel", opening: "Requesting permission for:")
        static let creation = Form(
            header: "Create file", title: "Allow creation of this file?",
            approve: "Yes, allow creation", deny: "No, deny creation", opening: "Create file")
        static let fileRead = Form(
            header: "File access", title: "Allow access to this file?",
            approve: "Yes, allow access", deny: "No, deny access", opening: "Read: ")
        /// Not `Browser action`, which names its page and not what it does.
        static let page = Form(
            header: "Read URL", title: "Allow access to this URL?",
            approve: "Yes, allow access", deny: "No, deny access", opening: "Read URL")
    }

    /// The option that answers `request`, counted from zero, once `gate` is
    /// known to be that request's and to draw it whole. With it, what the
    /// frame's own row opens with.
    private nonisolated static func option(
        answering request: Request, allow: Bool, on gate: Gate
    ) throws(Refusal) -> (Int, opening: String) {
        let form: Form, drawn: [[String]]
        switch request {
        case .command(let command):
            (form, drawn) = (.command, [["Requesting permission for:", "   " + (try whole(command))]])
        case .fileRead(let path):
            let row = "Read: " + (try whole(path))
            (form, drawn) = (.fileRead, [[row], [row, outsideWorkspace]])
        case .url(let url):
            (form, drawn) = (.page, [[try whole(url)]])
        case .create(let path, let content):
            (form, drawn) = (.creation, try creation(path, content, rows: gate.body.count))
        case .question(let text, let options):
            return (try option(reading: allow ? "approve" : "deny", of: options, asked: text, on: gate), "Question ")
        case .other:
            throw Refusal("no gate draws this request whole")
        }
        guard let title = gate.title, same(title, form.title), same(gate.header, form.header) else {
            throw Refusal("the gate on screen asks something else")
        }

        // Why agy asks stands above the request and is no part of it. Where
        // it ends can be told only when the request opens with a row of
        // agy's own: a path or an address may itself begin like a reason.
        let body = gate.body
        let shown = drawn.first { rows in
            let reason = body.dropLast(rows.count)
            return body.count >= rows.count && zip(body.suffix(rows.count), rows).allSatisfy(same)
                && (reason.isEmpty || starts(rows[0], form.opening)
                    && starts(reason[0], "Reason: ") && reason.allSatisfy { !$0.isEmpty })
        }
        guard let shown else { throw Refusal("the gate on screen does not draw this request whole") }
        guard shown.allSatisfy({ clearsEdge($0, of: gate) }) else {
            throw Refusal("the request reaches the terminal's edge, where the rest of a longer one is lost")
        }

        // The plain pair at their places: whatever stands between allows
        // more than this call, and whatever follows refuses more.
        let labels = gate.options
        guard isLabel(labels[0], form.approve),
              let deny = labels.firstIndex(where: { isLabel($0, form.deny) }),
              labels[1..<deny].allSatisfy({ starts($0[0], "Yes, and ") }),
              labels[(deny + 1)...].allSatisfy({ starts($0[0], "No, and ") })
        else { throw Refusal("the gate's options are not the ones agy gives it") }
        return (allow ? 0 : deny, form.opening)
    }

    /// The same for a question: the option that reads `word`, when the one
    /// question asked is this one, in its own words and with its options.
    private nonisolated static func option(
        reading word: String, of options: [String], asked text: String, on gate: Gate
    ) throws(Refusal) -> Int {
        guard options.count <= maxOptions else { throw Refusal("the question has too many options") }
        guard gate.title == nil, gate.body.count == 1, let row = gate.body.first,
              same(row, "Question 1/1: " + (try whole(text))), clearsEdge(row, of: gate)
        else { throw Refusal("the question on screen is not this one alone, drawn whole") }
        // The key that chooses is Enter, and it chooses an option: with the
        // cursor on the write-in row the hint says so instead.
        guard opens(gate.hint, navigate + " · enter Select") else {
            throw Refusal("Enter does not choose an option here")
        }
        guard gate.options.count == options.count + 1,
              zip(gate.options, options + ["Write-in..."]).allSatisfy(spells)
        else { throw Refusal("the question's options are not this one's") }
        let found = options.indices.filter { options[$0].lowercased() == word }
        guard found.count == 1 else { throw Refusal("not one option of the question reads \(word)") }
        return found[0]
    }

    /// The rows agy draws for a new file: its path and how many lines it
    /// has, then every line behind its number. The gap around the number
    /// moved when agy redrew its previews (1.4.1), three columns before it
    /// and one after in the captured screen, two and two since.
    ///
    /// An empty file has no line to find: agy draws its path alone, as it
    /// does for a call whose content it could not read.
    private nonisolated static func creation(
        _ path: String, _ content: String, rows: Int
    ) throws(Refusal) -> [[String]] {
        let lines = try lines(of: content, upTo: rows)
        let head = "\(try whole(path))  +\(lines.count)"
        let digits = String(lines.count).count
        return [(before: 3, after: 1), (before: 2, after: 2)].flatMap { gap in
            let rows = [head] + lines.enumerated().map { index, line in
                let number = String(index + 1)
                let left = String(repeating: " ", count: gap.before + digits - number.count) + number
                    + String(repeating: " ", count: gap.after) + "+"
                return line.isEmpty ? left : left + "  " + line
            }
            return [rows, rows + [outsideWorkspace]]
        }
    }

    /// The lines of a new file as agy counts them: a newline at the end adds
    /// none. Past as many as `rows` the rest stays one, which no row can show.
    private nonisolated static func lines(of content: String, upTo rows: Int) throws(Refusal) -> [String] {
        var lines = content.unicodeScalars
            .split(separator: "\n", maxSplits: rows, omittingEmptySubsequences: false).map { String($0) }
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty, lines.allSatisfy(isWhole) else {
            throw Refusal("a screen cannot show this file's content as it is")
        }
        return lines
    }

    /// agy's own reason for asking about a file, which it draws below it. A
    /// path can end in a line that reads the same, one more thing the caller
    /// settles.
    private nonisolated static let outsideWorkspace = "Reason: outside workspace"

    // MARK: - Reading the frame

    /// A gate's frame, or a question's.
    private struct Gate {
        /// The row of the screen its header is on, counted from zero.
        let start: Int
        /// Its rows, from the header to the last on the screen.
        let rows: [String]
        let header: String
        /// Nil for a question, which has none.
        let title: String?
        /// The rows between the rule and the title, or the question's own.
        let body: [String]
        /// The rows each option's label is drawn on.
        let options: [[String]]
        /// The option the cursor is on, counted from zero.
        let cursor: Int
        /// The first row of the key hint.
        let hint: String
        /// The terminal's width, as the widest row shows it: the rule's, and
        /// agy's status line fills it too.
        let columns: Int
    }

    /// Every title and header agy gives a gate, so that one can be told to
    /// be up. Only those in a `Form` are ever answered.
    private nonisolated static let titles = [
        "Run this command?", "Allow creation of this file?", "Accept this file edit?",
        "Allow access to this file?", "Allow access to this URL?", "Allow calling this tool?",
        "Grant requested permission?", "Allow administrator elevation?", "Do you want to proceed?",
    ]
    private nonisolated static let headers = [
        "Command", "Create file", "Pending edit", "File access", "Read URL", "Browser action",
        "Browser download", "MCP", "Tool", "UAC Escalation",
    ]
    /// Titled apart from the rest: a warning and a blank row stand between
    /// it and its options, whose first also reads "Yes, run command".
    private nonisolated static let sandboxTitle = "\u{1F513} Allow sandbox bypass for command execution?"

    /// The hint's first item, whose capital N is the conversation's own: a
    /// subagent's card and panel say "navigate".
    private nonisolated static let navigate = "  ↑/↓ Navigate"
    /// Drawn under the options, a blank row between, while the cursor is on
    /// the one for Auto mode.
    private nonisolated static let autoModeTip = "  To make Auto the default, use /config → Agent Mode"

    /// The frame the screen ends in.
    private nonisolated static func gate(on screen: String) throws(Refusal) -> Gate {
        guard screen.utf8.count <= maxScreenBytes else { throw Refusal("the screen is too large to read") }
        let rows = PromptScreen.rows(screen)
        let hint = try hint(in: rows)
        var end = hint - 1
        if end >= 2, same(rows[end - 1], autoModeTip), rows[end - 2].isEmpty { end -= 2 }
        var first = end
        while first > 0, !rows[first - 1].isEmpty, !isOne(rows[first - 1], of: titles) { first -= 1 }
        let (options, cursor) = try options(in: rows[first..<end])

        // Directly above the options stands a gate's title. A question has
        // a blank row there, under its text, which may hold more of them.
        var top = first - 1
        if top > 0, rows[top].isEmpty {
            repeat { top -= 1 } while top > 0 && !isQuestion(rows[top]) && !same(rows[top], sandboxTitle)
        }
        guard top >= 0 else { throw Refusal("nothing stands above the options") }

        // Over that the rule, as wide as the terminal, and the header. The
        // widest row tells how wide that is, since agy's status line fills
        // it. A request can spell a rule of its own but no wider one, and
        // under one as wide the gate's opening row is there twice.
        var columns = rows[top...].reduce(0) { max($0, $1.count) }
        let start: Int, title: String?, body: Range<Int>
        if isQuestion(rows[top]) {
            // Without them this may be a late row of a question longer than
            // the terminal, spelling another one.
            if top > 2 { columns = max(columns, rows[top - 2].count) }
            guard top > 2, rows[top - 1].isEmpty, isRule(rows[top - 2], spanning: columns),
                  same(rows[top - 3], "Question")
            else { throw Refusal("the question is not under its header and rule") }
            (start, title, body) = (top - 3, nil, top..<(first - 1))
        } else {
            // A title, unless the search for one ran off the screen.
            guard top > 1, rows[top - 1].isEmpty else {
                throw Refusal("no title of agy's stands above the options")
            }
            var rule = top - 1
            repeat {
                rule -= 1
                columns = max(columns, rows[rule].count)
            } while rule > 0 && !(isRule(rows[rule], spanning: columns) && isOne(rows[rule - 1], of: headers))
            guard rule > 0, rows[rule + 1].isEmpty else {
                throw Refusal("the gate is not under its header and rule")
            }
            (start, title, body) = (rule - 1, rows[top], min(rule + 2, top - 1)..<(top - 1))
        }
        return Gate(
            start: start, rows: Array(rows[start...]), header: rows[start], title: title, body: Array(rows[body]),
            options: options, cursor: cursor, hint: rows[hint], columns: columns)
    }

    /// The hint's first row, with nothing below it but agy's own: what is
    /// left of a hint too long for the terminal, the warning an edit shows
    /// once Esc is pressed, and one status line. Two rows of anything, or
    /// one of anything else, may be a shell that agy left behind, where
    /// Enter runs a command.
    private nonisolated static func hint(in rows: [String]) throws(Refusal) -> Int {
        var last = rows.count - 1
        if last >= 0, isStatusLine(rows[last]) { last -= 1 }
        if last >= 0, starts(rows[last], "Esc disabled during file edits") { last -= 1 }
        var hint = last
        while hint > 0, last - hint < 2, isRestOfHint(rows[hint]) { hint -= 1 }
        guard hint > 0, opens(rows[hint], navigate), rows[hint - 1].isEmpty else {
            throw Refusal("the screen does not end in agy's own key hint")
        }
        return hint
    }

    /// The options, numbered from 1 without a gap, one of them marked.
    ///
    /// agy carries a long label on at the left edge and quotes the start of
    /// the command in two of them, so part of this list is the agent's to
    /// write. A row in it shaped like an option is therefore the next one
    /// or a forgery: taken for part of a label, or for an option agy never
    /// drew, it would shift every key by one.
    private nonisolated static func options(
        in rows: ArraySlice<String>
    ) throws(Refusal) -> (labels: [[String]], cursor: Int) {
        var labels: [[String]] = [], cursor: Int?
        for row in rows {
            let number = "\(labels.count + 1). ", marked = starts(row, "> " + number)
            if marked || starts(row, "  " + number) {
                let label = String(row.unicodeScalars.dropFirst(2 + number.utf8.count))
                guard !starts(label, " "), !(marked && cursor != nil) else {
                    throw Refusal("the options are not drawn as agy draws them")
                }
                if marked { cursor = labels.count }
                labels.append([label])
            } else if !labels.isEmpty, continuesLabel(row) {
                labels[labels.count - 1].append(row)
            } else {
                throw Refusal("the options are not drawn as agy draws them")
            }
        }
        guard labels.count > 1, let cursor else { throw Refusal("no options with one of them marked") }
        return (labels, cursor)
    }

    // MARK: - Rows

    /// Whether the terminal's edge cannot have cut into the text `row` ends
    /// with. agy does not wrap a path, wraps an address by its characters
    /// and not by their width, and marks no row it cuts. A character of two
    /// columns that no longer fits leaves the last column blank, so ending
    /// one short of the edge says nothing yet.
    private nonisolated static func clearsEdge(_ row: String, of gate: Gate) -> Bool {
        widest(row) < gate.columns - 1
    }

    /// Whether a row carries on the label above it: at the left edge, and
    /// neither marked nor numbered.
    private nonisolated static func continuesLabel(_ row: String) -> Bool {
        let scalars = row.unicodeScalars
        guard let first = scalars.first, first != " ", first != ">" else { return false }
        let rest = scalars.drop(while: isDigit)
        guard isDigit(first), rest.first == "." else { return true }
        return rest.count > 1 && rest.dropFirst().first != " "
    }

    /// Whether the rows of a label spell `text`. The wrap drops the spaces
    /// it breaks at, and breaks after a hyphen or inside a long word.
    private nonisolated static func spells(_ label: [String], _ text: String) -> Bool {
        var rest = text.unicodeScalars[...]
        for (index, row) in label.enumerated() {
            if index > 0 { rest = rest.drop { $0 == " " } }
            guard rest.starts(with: row.unicodeScalars) else { return false }
            rest = rest.dropFirst(row.unicodeScalars.count)
        }
        return rest.isEmpty
    }

    private nonisolated static func isLabel(_ label: [String], _ text: String) -> Bool {
        label.count == 1 && same(label[0], text)
    }

    /// `Question 1/1: `, whichever and however many.
    private nonisolated static func isQuestion(_ row: String) -> Bool {
        let word = "Question "
        guard starts(row, word) else { return false }
        var rest = row.unicodeScalars.dropFirst(word.unicodeScalars.count)
        for end in ["/", ": "] {
            let digits = rest.prefix(while: isDigit)
            rest = rest.dropFirst(digits.count)
            guard !digits.isEmpty, rest.starts(with: end.unicodeScalars) else { return false }
            rest = rest.dropFirst(end.unicodeScalars.count)
        }
        return true
    }

    private nonisolated static func isRule(_ row: String, spanning columns: Int) -> Bool {
        row.unicodeScalars.count >= columns && row.unicodeScalars.allSatisfy { $0 == "─" }
    }

    /// agy's own status line: the key that cancels at its left edge, after
    /// the mode where Vim keys are on, then nothing or a gap and the rest.
    /// Not one somebody configured, which can read as anything.
    private nonisolated static func isStatusLine(_ row: String) -> Bool {
        var rest = row.unicodeScalars[...]
        for mode in ["-- INSERT -- ", "-- VISUAL -- ", "-- V-LINE -- "] where starts(row, mode) {
            rest = rest.dropFirst(mode.unicodeScalars.count)
        }
        let key = rest.prefix { $0 != " " }
        rest = rest.dropFirst(key.count)
        let words = " to cancel".unicodeScalars
        guard !key.isEmpty, rest.starts(with: words) else { return false }
        rest = rest.dropFirst(words.count)
        return rest.isEmpty || rest.starts(with: "  ".unicodeScalars)
    }

    /// A further row of a create or edit gate's hint: items of its own.
    private nonisolated static func isRestOfHint(_ row: String) -> Bool {
        guard starts(row, "  "), !starts(row, "   ") else { return false }
        return row.dropFirst(2).components(separatedBy: " · ").allSatisfy { item in
            [" Amend", " full diff", " Review"].contains { item.hasSuffix($0) }
        }
    }

    // MARK: - Text

    /// `text`, when one row can show it as it is.
    private nonisolated static func whole(_ text: String) throws(Refusal) -> String {
        guard !text.isEmpty, !starts(text, " "), isWhole(text) else {
            throw Refusal("a screen cannot show this request as it is")
        }
        return text
    }

    /// Whether one row can show `line` as it is, past its first column: no
    /// tab, control or line break, nothing invisible, no space at its end,
    /// and not ending in the dots a line is cut with.
    private nonisolated static func isWhole(_ line: String) -> Bool {
        line.unicodeScalars.last != " " && !line.hasSuffix("...") && !line.hasSuffix("…")
            && line.unicodeScalars.allSatisfy(isDrawn)
    }

    private nonisolated static func isDrawn(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.value >= 0x20 && scalar.value != 0x7F }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator,
             .privateUse, .surrogate, .unassigned:
            return false
        default:
            return !scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    /// The most columns a row can take: two for each scalar past the scripts
    /// that take one. Too high a guess sends the person to the terminal.
    private nonisolated static func widest(_ row: String) -> Int {
        row.unicodeScalars.reduce(0) { $0 + ($1.value < 0x1100 ? 1 : 2) }
    }

    private nonisolated static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    private nonisolated static func same(_ a: String, _ b: String) -> Bool { PromptScreen.same(a, b) }

    private nonisolated static func isOne(_ row: String, of texts: [String]) -> Bool {
        texts.contains { same(row, $0) }
    }

    private nonisolated static func starts(_ row: String, _ opening: String) -> Bool {
        row.unicodeScalars.starts(with: opening.unicodeScalars)
    }

    /// Whether a hint opens with these items, whole.
    private nonisolated static func opens(_ hint: String, _ items: String) -> Bool {
        same(hint, items) || starts(hint, items + " · ")
    }
}
