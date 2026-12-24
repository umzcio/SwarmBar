import Foundation

/// What an approval row knows about the request its Approve button answers.
///
/// The rule this type exists for: Approve must never allow more than the
/// row lets the person see. Every source used to cut its request down
/// before the row ever saw it (an 80 character prefix, a basename, the
/// first line, the model's own one-line summary), and Approve then allowed
/// the whole thing. Now a source either hands over the WHOLE request,
/// verbatim, or says plainly that it could not read it, and only the
/// first kind can be approved from the popover. How much of an exact
/// request the row shows at once is the view's business, decided by
/// `ApprovalPreviewText`, which always marks a cut and always offers the
/// rest.
///
/// A string literal is an exact prompt, so `.waitingApproval(command: "ls")`
/// still reads the way it always has.
struct ApprovalPrompt: Equatable, Sendable, ExpressibleByStringLiteral {
    enum Fidelity: Equatable, Sendable {
        /// `text` is the complete request Approve answers.
        case exact
        /// SwarmBar could not read the request Approve would answer.
        /// `reason` says so in plain words, and the row offers the
        /// terminal instead of Approve. `text` is context at most (the
        /// agent's own description, say), and is never shown as if it
        /// were the request.
        case unreadable(reason: String)
    }

    let text: String
    let fidelity: Fidelity
    /// Why only the agent's own terminal can answer an exact request, in the
    /// row's words. Nil for one that can be answered from here, which is any
    /// until its tool's record says otherwise (`WaitingCall`).
    ///
    /// Keys are pressed only into a prompt that provably draws the row's
    /// request, and some requests no prompt ever draws whole: a file edit in
    /// Grok, a tool's arguments in Antigravity. Every Approve and Deny of
    /// such a row was refused, and offered again.
    private(set) var terminalReason: String?

    /// Past this many scalars the request is not shown in the popover at
    /// all, and the row sends the person to the terminal. A real command
    /// is nowhere near it; the cap is what keeps a hostile one from making
    /// the row unusable instead. Counted in scalars, not Characters: one
    /// Character can carry megabytes of combining marks, and laying that
    /// out stalls the main thread.
    static let maxScalars = 32_000

    /// An exact request, unless it is too long to show, in which case it
    /// is not offered for approval here.
    init(_ text: String) {
        if text.unicodeScalars.count > Self.maxScalars {
            self.text = ""
            self.fidelity = .unreadable(
                reason: "This request is too long to show here. Review it in the terminal.")
        } else {
            self.text = text
            self.fidelity = .exact
        }
    }

    init(stringLiteral value: String) { self.init(value) }

    private init(text: String, fidelity: Fidelity) {
        self.text = text
        self.fidelity = fidelity
    }

    /// Whether two prompts show the same request. Where it can be answered is
    /// no part of that.
    static func == (one: ApprovalPrompt, other: ApprovalPrompt) -> Bool {
        one.text == other.text && one.fidelity == other.fidelity
    }

    /// The same request, to be answered in its agent's terminal alone where
    /// there is a `reason`.
    func answeredInTerminal(because reason: String?) -> ApprovalPrompt {
        var prompt = self
        prompt.terminalReason = reason
        return prompt
    }

    /// Both strings are row text, never the request, so they are bounded
    /// and made visible like any other (`DisplayText`).
    static func unreadable(_ reason: String, context: String = "") -> ApprovalPrompt {
        ApprovalPrompt(
            text: DisplayText.line(context),
            fidelity: .unreadable(reason: DisplayText.line(reason)))
    }

    var isExact: Bool { fidelity == .exact }

    /// The one rule every Approve path checks: only a request the row can
    /// show whole may be approved from it.
    var offersApprove: Bool { isExact }

    /// Whether the row has Approve and Deny for it: a request it shows whole,
    /// and that an answer from here could reach.
    var takesAnswerHere: Bool { offersApprove && terminalReason == nil }

    // MARK: - Describing a tool call

    /// Arguments that carry a file's contents. Past `longContent`
    /// characters they are given as a size rather than inline; everything
    /// else is always shown whole.
    private static let contentArguments: Set<String> = [
        "content", "new_string", "old_string", "new_source", "edits", "diff",
        "CodeContent", "ReplacementContent", "ReplacementChunks",
    ]
    static let longContent = 8_000

    /// A tool call as the row shows it: the tool's name, then its acting
    /// arguments in the tool's own order, then every other argument in key
    /// order.
    ///
    /// `acting` is the calling agent's table (`ActingArguments`), keyed by
    /// tool name. The first acting argument stands beside the tool's name
    /// when it is a one-line string, since that is the place that reads as
    /// what the call acts on; a multi-line or non-string one goes first as
    /// its own `key: value` block instead. A tool the table does not know
    /// promotes nothing: its name stands alone and every argument is listed
    /// alike. A cross-tool list of argument names once chose the headline,
    /// and a decoy the tool ignores (a `command` or `path` on Antigravity's
    /// run_command) took it from the command that runs, while the real
    /// command sank into the sorted lines, past the collapsed preview.
    ///
    /// `ignoringCase` is for an agent whose decoder matches names whatever
    /// their case. A `commandline` with no `CommandLine` beside it is then
    /// the command, so it keeps that argument's place rather than sinking
    /// below the others as something the tool ignores. It goes there as a
    /// `key: value` line under the name the call gave it, never beside the
    /// tool's name: the row then says what is so whether or not the agent
    /// does read it that way. Refusing it instead would cost Approve for
    /// every call to a tool that changed the case of a name in this table.
    static func describe(
        tool: String, arguments: [String: Any], acting: [String: [String]], ignoringCase: Bool = false
    ) -> String {
        var rest = arguments
        var head = tool
        var lines: [String] = []
        for (position, name) in (acting[tool] ?? []).enumerated() {
            var key = name
            if ignoringCase, rest[name] == nil {
                let folded = StrictJSONObject.caseFolded(name)
                key = rest.keys.first { StrictJSONObject.caseFolded($0) == folded } ?? name
            }
            guard let value = rest.removeValue(forKey: key) else { continue }
            if position == 0, key == name, let string = value as? String, !hasLineFeed(string) {
                head += " " + string
            } else {
                lines.append(describeArgument(key, value))
            }
        }
        let others = describeArguments(rest)
        if !others.isEmpty { lines.append(others) }
        return lines.isEmpty ? head : head + "\n" + lines.joined(separator: "\n")
    }

    /// One `key: value` line per argument, in key order, strings verbatim
    /// and anything else as JSON. A multi-line value starts on its own
    /// line so its first line cannot pass for the key's whole value.
    static func describeArguments(_ arguments: [String: Any]) -> String {
        arguments.keys.sorted().map { describeArgument($0, arguments[$0]) }
            .joined(separator: "\n")
    }

    private static func describeArgument(_ key: String, _ value: Any?) -> String {
        let text: String
        if let string = value as? String {
            text = string
        } else if let value, JSONSerialization.isValidJSONObject([value]),
                  let data = try? JSONSerialization.data(
                    withJSONObject: [value], options: [.sortedKeys, .withoutEscapingSlashes]),
                  let array = String(data: data, encoding: .utf8) {
            text = String(array.dropFirst().dropLast())
        } else {
            text = String(describing: value ?? "null")
        }
        if contentArguments.contains(key), text.count > longContent {
            return "\(key): \(text.count) characters, not shown here"
        }
        return hasLineFeed(text) ? "\(key):\n\(text)" : "\(key): \(text)"
    }

    /// Whether the text breaks a line where the preview will. By scalar:
    /// "\r\n" is one Character, so `contains("\n")` says no to it, and a
    /// value holding one then read as a one-line value with its second
    /// line passing for the next argument.
    private static func hasLineFeed(_ text: String) -> Bool {
        text.unicodeScalars.contains("\n")
    }
}

/// The pure half of the approval preview: what text the row shows, whether
/// that is all of it, and what the banner says. Views are not unit tested
/// in this repo, so every decision about truncation lives here.
enum ApprovalPreviewText {
    /// Control characters and invisible formatting characters made visible.
    ///
    /// A terminal command can carry a carriage return, an escape sequence
    /// or a right-to-left override, and any of them can make the text on
    /// screen read differently from the bytes that run. Line feeds and
    /// tabs are kept as layout; everything else that does not draw is
    /// shown by name.
    ///
    /// Combining marks draw, but a long run of them stacks above and below
    /// its letter, over the lines around it, so a command can be on screen
    /// and painted over. Real text uses a few per letter at most, so a run
    /// longer than `maxMarkRun` is shown as a count instead.
    static func visible(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var marks: [Unicode.Scalar] = []
        func flushMarks() {
            if marks.count > maxMarkRun {
                out.append(contentsOf: "<\(marks.count) combining marks>".unicodeScalars)
            } else {
                out.append(contentsOf: marks)
            }
            marks.removeAll()
        }
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark:
                marks.append(scalar)
                continue
            default:
                flushMarks()
            }
            switch scalar.value {
            case 0x0A, 0x09:
                out.append(scalar)
            case 0x00...0x1F:
                // The Control Pictures block mirrors C0 one for one.
                out.append(Unicode.Scalar(0x2400 + scalar.value)!)
            case 0x7F:
                out.append(Unicode.Scalar(0x2421)!)
            default:
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator:
                    out.append(contentsOf: String(format: "<U+%04X>", scalar.value).unicodeScalars)
                default:
                    out.append(scalar)
                }
            }
        }
        flushMarks()
        return String(out)
    }

    /// The most combining marks in a row shown as drawn.
    static let maxMarkRun = 3

    struct Collapsed: Equatable {
        /// What the collapsed row shows, already made visible.
        let text: String
        /// Source lines not shown in full. Zero with `isCut` false means
        /// the collapsed text is the whole request.
        let hiddenLines: Int
        /// Whether anything at all was left out.
        let isCut: Bool
    }

    /// The first `maxLines` wrapped lines of a request, estimating a wrap
    /// every `columns` characters. The estimate only decides where the cut
    /// goes: the view lays the text out without a line limit, so a wrong
    /// estimate makes the block taller, never hides anything, and a cut is
    /// always marked and always offers the rest.
    static func collapsed(_ text: String, maxLines: Int = 4, columns: Int = 52) -> Collapsed {
        let shown = visible(text)
        let lines = shown.components(separatedBy: "\n")
        var kept: [String] = []
        var budget = max(1, maxLines)
        let width = max(1, columns)
        for (index, line) in lines.enumerated() {
            let rows = max(1, (line.count + width - 1) / width)
            if rows <= budget {
                kept.append(line)
                budget -= rows
                continue
            }
            // This line does not fit whole: show what the budget allows
            // of it, and everything from here on counts as hidden.
            if budget > 0 {
                kept.append(String(line.prefix(budget * width)))
            }
            return Collapsed(
                text: kept.joined(separator: "\n"),
                hiddenLines: lines.count - index,
                isCut: true)
        }
        return Collapsed(text: shown, hiddenLines: 0, isCut: false)
    }

    /// Whether a request reads in full on one compact line of `columns`
    /// characters. Compact rows offer Approve inline only then; anything
    /// longer opens the full preview first.
    static func fitsOneLine(_ text: String, columns: Int = 40) -> Bool {
        let shown = visible(text)
        return !shown.contains("\n") && shown.count <= columns
    }

    /// The label of the control that reveals the rest of a cut request.
    static func revealLabel(for collapsed: Collapsed) -> String {
        switch collapsed.hiddenLines {
        case 0, 1: "Show all"
        default: "Show all, \(collapsed.hiddenLines) more lines"
        }
    }

    /// The notification body. A banner cannot show a long request and has
    /// no Approve of its own, so a cut one says where the rest is rather
    /// than passing a prefix off as the whole.
    static func bannerBody(_ prompt: ApprovalPrompt) -> String {
        switch prompt.fidelity {
        case .unreadable(let reason):
            return reason
        case .exact:
            let short = collapsed(prompt.text, maxLines: 2, columns: 60)
            return short.isCut ? short.text + "… (more in SwarmBar)" : short.text
        }
    }

    /// The row's one line description of a request, for the "Running …"
    /// that follows an approval.
    static func firstWord(_ prompt: ApprovalPrompt) -> String {
        let text = visible(prompt.text).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.split(whereSeparator: { $0 == " " || $0 == "\n" }).first.map(String.init) ?? text
    }
}

/// Each agent's acting arguments, per tool: the arguments that decide what
/// a call does, first one first. `ApprovalPrompt.describe` shows the first
/// beside the tool's name and the rest ahead of every other argument, so
/// they sit inside the collapsed preview whatever else the call carries.
///
/// Only names each tool is known to take, read off real sessions. A tool
/// missing here is shown with its name alone and every argument alike,
/// which is always safe; a wrong entry is not, so add one only from the
/// tool's own records.
enum ActingArguments {
    /// agy's tools. `run_command` is its shell.
    static let antigravity: [String: [String]] = [
        "run_command": ["CommandLine", "BypassSandbox", "Cwd"],
        "write_file": ["Path", "Content", "Overwrite"],
        "edit_file": ["Path", "Target", "Replacement", "Edits"],
        "read_file": ["Path"],
        "write_to_file": ["TargetFile", "CodeContent", "Overwrite"],
        "view_file": ["AbsolutePath"],
        "list_dir": ["DirectoryPath"],
        "read_url_content": ["Url"],
        "search_web": ["query"],
    ]

    /// Claude Code's built-in tools, and the table for every hook payload
    /// in its schema (Kimi and BearCode send that too). Bash is shown
    /// before this is consulted.
    static let claudeCode: [String: [String]] = [
        "Read": ["file_path"],
        "Write": ["file_path", "content"],
        "Edit": ["file_path", "old_string", "new_string", "replace_all"],
        "MultiEdit": ["file_path", "edits"],
        "NotebookEdit": ["notebook_path", "new_source"],
        "WebFetch": ["url"],
        "WebSearch": ["query"],
        "Glob": ["pattern", "path"],
        "Grep": ["pattern", "path"],
    ]

    /// OpenCode's built-in tools. Its shell is shown before this is
    /// consulted.
    static let openCode: [String: [String]] = [
        "read": ["filePath"],
        "write": ["filePath", "content"],
        "edit": ["filePath", "oldString", "newString", "replaceAll"],
        "list": ["path"],
        "glob": ["pattern"],
        "grep": ["pattern"],
        "webfetch": ["url"],
    ]

    /// Grok Build's tools. Its shell, run_terminal_command, is shown before
    /// this is consulted.
    static let grok: [String: [String]] = [
        "write": ["file_path", "content"],
        "search_replace": ["file_path", "old_string", "new_string"],
        "read_file": ["target_file"],
        "list_dir": ["target_directory"],
        "grep": ["pattern", "path"],
        "web_fetch": ["url"],
    ]
}
