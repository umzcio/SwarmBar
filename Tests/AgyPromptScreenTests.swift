import Foundation
import Testing
@testable import SwarmBar

/// Screens drawn row for row as agy draws them, with everything a person
/// or a model wrote replaced.
private enum AgyScreen {
    static let auto = "Yes, and use Auto mode until you exit (auto-approve edits and safe commands)"
    static let outsideWorkspace = "Yes, and always allow non-workspace access"
    static let transcript = [
        "> Tidy the project", "", "▸ Thought for 4s, 284 tokens", "  Planning the work", "",
    ]

    static func rule(_ columns: Int) -> String { String(repeating: "─", count: columns) }

    /// agy's own status line, which fills the terminal's width exactly.
    static func status(_ columns: Int) -> String {
        let left = "esc to cancel", right = "Model One · high"
        return left + String(repeating: " ", count: columns - left.count - right.count) + right
    }

    /// A gate from its header to its key hint, `below` it the status line.
    static func gate(
        _ header: String, _ body: [String], _ title: String, _ options: [String],
        hint: String = " · tab Amend", columns: Int = 120, above: [String] = transcript,
        below: [String]? = nil
    ) -> String {
        let keys = String("  ↑/↓ Navigate\(hint)".prefix(columns))
        let frame = [header, rule(columns), ""] + body + ["", title] + options + ["", keys]
        return (above + frame + (below ?? [status(columns)])).joined(separator: "\n") + "\n"
    }

    /// Numbered options with the cursor on one, each label wrapped two
    /// columns short of the terminal and carried on at its left edge.
    static func options(_ labels: [String], cursor: Int = 1, columns: Int = 120) -> [String] {
        labels.enumerated().flatMap { index, label in
            let rows = wrap("\(index + 1). \(label)", at: columns - 2)
            return [(index + 1 == cursor ? "> " : "  ") + rows[0]] + rows.dropFirst()
        }
    }

    /// agy's word wrap: the spaces it breaks at are dropped, and a word may
    /// be broken after a hyphen, or anywhere when it is longer than a row.
    static func wrap(_ text: String, at width: Int) -> [String] {
        var rows: [String] = [], row = "", gap = "", piece = ""
        func place() {
            if !row.isEmpty, row.count + gap.count + piece.count > width {
                rows.append(row)
                (row, gap) = ("", "")
            }
            row += gap + piece
            (gap, piece) = ("", "")
            while row.count > width {
                rows.append(String(row.prefix(width)))
                row = String(row.dropFirst(width))
            }
        }
        for character in text {
            if character == " " {
                if !piece.isEmpty { place() }
                gap.append(character)
            } else {
                piece.append(character)
                if character == "-" { place() }
            }
        }
        if !piece.isEmpty { place() }
        return rows + (row.isEmpty ? [] : [row])
    }

    /// What is left of a row too long for the terminal: agy's renderer stops
    /// at the first character that does not fit whole, and marks nothing.
    static func cut(_ row: String, at columns: Int) -> String {
        var used = 0
        return String(row.prefix { character in
            used += character == "\u{6F22}" ? 2 : 1
            return used <= columns
        })
    }

    static func commandLabels(_ prefix: String = "touch") -> [String] {
        [
            "Yes, run command",
            "Yes, and always allow in this conversation for commands that start with '\(prefix)'",
            "Yes, and always allow for commands that start with '\(prefix)' (Persist to settings.json)",
            auto,
            "No, cancel",
        ]
    }

    static func command(
        _ line: String, cursor: Int = 1, columns: Int = 120, options: [String]? = nil,
        above: [String] = transcript, below: [String]? = nil
    ) -> String {
        gate("Command", ["Requesting permission for:", "   " + line], "Run this command?",
             options ?? Self.options(commandLabels(), cursor: cursor, columns: columns),
             hint: " · tab Amend · ctrl+g edit/expand command", columns: columns,
             above: above, below: below)
    }

    static func file(_ body: [String], cursor: Int = 1, header: String = "File access") -> String {
        gate(header, body, "Allow access to this file?",
             options(["Yes, allow access", outsideWorkspace, auto, "No, deny access"], cursor: cursor))
    }

    static func page(_ url: String, cursor: Int = 1, header: String = "Read URL") -> String {
        gate(header, [url], "Allow access to this URL?", options([
            "Yes, allow access",
            "Yes, and always allow access to 'example.com' in this conversation",
            "Yes, and always allow access to 'example.com' (Persist to settings.json)",
            "No, deny access",
            "No, and always deny access to 'example.com' in this conversation",
            "No, and always deny access to 'example.com' (Persist to settings.json)",
        ], cursor: cursor))
    }

    /// The rows of a new file's lines, the number right-aligned with
    /// `before` columns in front of the longest and `after` behind it.
    static func numbered(_ lines: [String], before: Int = 2, after: Int = 2) -> [String] {
        let digits = String(lines.count).count
        return lines.enumerated().map { index, line in
            let number = String(index + 1)
            return String(repeating: " ", count: before + digits - number.count) + number
                + String(repeating: " ", count: after) + "+  " + line
        }
    }

    static func creation(
        _ path: String, _ rows: [String], added: Int? = nil, cursor: Int = 1, columns: Int = 120,
        labels: [String] = ["Yes, allow creation", "No, deny creation"],
        above: [String] = transcript, below: [String]? = nil
    ) -> String {
        gate("Create file", ["\(path)  +\(added ?? rows.count)"] + rows, "Allow creation of this file?",
             options(labels, cursor: cursor, columns: columns), hint: " · tab Amend · f full diff",
             columns: columns, above: above, below: below)
    }

    static func edit(below: [String]? = nil) -> String {
        gate("Pending edit", ["/work/app/notes.txt  +1 -1", "  1  -  old", "  1  +  new"],
             "Accept this file edit?",
             options(["Yes, accept this change", auto, "No, reject this change"]),
             hint: " · tab Amend · f full diff", below: below)
    }

    static func question(
        _ text: [String], _ labels: [String], number: String = "1/1", cursor: Int = 1,
        hint: String = " · enter Select · esc Skip", columns: Int = 120,
        above: [String] = transcript, below: [String]? = nil
    ) -> String {
        let rows = ["Question \(number): " + text[0]] + text.dropFirst()
        let frame = ["Question", rule(columns), ""] + rows + [""]
            + options(labels, cursor: cursor, columns: columns) + ["", "  ↑/↓ Navigate" + hint]
        return (above + frame + (below ?? [status(columns)])).joined(separator: "\n") + "\n"
    }

    /// A subagent's alert, which agy stacks right above whatever takes the
    /// keys. It has one edge, a heavy bar in front of every row, and behind
    /// each bar a mark nobody sees.
    static func card(_ rows: [String]) -> [String] { [""] + rows.map { " ┃ \u{206C}" + $0 } }

    /// The alert while it takes the keys itself, with its hint in lower
    /// case, while the conversation asks something of its own, and for a
    /// question. Last, the same in a whole box, which agy is not known to draw.
    static let cards = [
        card(["reviewer needs approval for Bash", rule(114), "rm -rf /work/build", "", "> 1. Yes, approve",
              "  2. No, deny", "", "↑/↓ navigate · 1-2 select · enter confirm · esc deny"]),
        card(["reviewer needs approval for Bash", rule(114), "rm -rf /work/build", "ctrl+k approve · alt+j manage"]),
        card(["reviewer has a question", rule(114), "Go on?", "ctrl+k answer · alt+j manage"]),
        ["┏━ reviewer needs approval for Bash ━┓", "┃ ctrl+k approve · alt+j manage      ┃",
         "┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛"],
    ]

    /// What agy draws below its transcript while no gate is up.
    static func promptBox(_ columns: Int = 120) -> [String] {
        ["", "⠋ Running command... 3s", rule(columns), "> ", rule(columns), status(columns)]
    }
}

/// Whether the gate at the bottom of an Antigravity terminal is the row's
/// own request, and which keys answer it.
@Suite("Antigravity prompt screen")
struct AgyPromptScreenTests {
    typealias Request = AgyPromptScreen.Request

    private let touch = Request.command("touch /work/app/one")

    /// A gate of each kind, and the request it draws.
    private let oneOfEach: [(Request, String)] = [
        (.command("touch /work/app/one"), AgyScreen.command("touch /work/app/one")),
        (.fileRead(path: "/work/x"), AgyScreen.file(["Read: /work/x"])),
        (.url("https://example.com/page"), AgyScreen.page("https://example.com/page")),
        (.create(path: "/work/x", content: "a\nb"), AgyScreen.creation("/work/x", AgyScreen.numbered(["a", "b"]))),
        (.question(text: "Go on?", options: ["Approve", "Deny"]),
         AgyScreen.question(["Go on?"], ["Approve", "Deny", "Write-in..."])),
    ]

    private func answer(_ allow: Bool, _ request: Request, _ screen: String) -> PromptAnswer? {
        try? AgyPromptScreen.answer(allow: allow, request: request, screen: screen).get()
    }

    private func keys(_ allow: Bool, _ request: Request, _ screen: String) -> [String]? {
        answer(allow, request, screen)?.keys
    }

    /// A screen that does not prove the request takes neither answer.
    private func expectRefused(
        _ request: Request, _ screen: String, _ comment: Comment? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for allow in [true, false] {
            #expect(keys(allow, request, screen) == nil, comment, sourceLocation: sourceLocation)
        }
    }

    /// The one that does takes these, and the press finds the same prompt.
    private func expectKeys(
        _ request: Request, _ screen: String, approve: [String], deny: [String],
        _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for (allow, wanted) in [(true, approve), (false, deny)] {
            let found = answer(allow, request, screen)
            #expect(found?.keys == wanted, comment, sourceLocation: sourceLocation)
            #expect(found.map { PromptScreen.stillShows($0, on: screen) } == true, comment,
                    sourceLocation: sourceLocation)
        }
        #expect(AgyPromptScreen.showsGate(screen), comment, sourceLocation: sourceLocation)
        #expect(AgyPromptScreen.drawsWhole(request), comment, sourceLocation: sourceLocation)
    }

    private func walk(_ key: String, _ count: Int) -> [String] {
        Array(repeating: key, count: count) + ["\n"]
    }

    // MARK: - The two screens that were captured

    /// The create gate as a real terminal drew it, trailing spaces and all.
    @Test func theCapturedCreateGateIsAnswered() throws {
        let rows = [
            "> Tidy the project ", " ", "▸ Thought for 4s, 284 tokens ", "  Planning the work ", " ",
            "? Do you approve writing the notes? ", "> Approve ", " ",
            "▸ Thought for 4s, 315 tokens ", "  Writing the notes ", " ",
            "● Create(/work/app/notes.txt) (ctrl+o to expand) ", " ",
            "Create file ", AgyScreen.rule(292), " ",
            "/work/app/notes.txt  +1 ", "   1 +  hello ", " ",
            "Allow creation of this file? ", "> 1. Yes, allow creation ", "  2. No, deny creation ", " ",
            "  ↑/↓ Navigate · tab Amend · f full diff ", AgyScreen.status(292), "",
        ]
        let screen = rows.joined(separator: "\n")
        let notes = Request.create(path: "/work/app/notes.txt", content: "hello")
        expectKeys(notes, screen, approve: ["\n"], deny: ["DOWN", "\n"])
        let found = try #require(answer(true, notes, screen))
        #expect(found.rows.first == "Create file")
        #expect(found.rows.count == 12)
        #expect(found.rows.last == AgyScreen.status(292))
        expectRefused(.create(path: "/work/app/notes.txt", content: "goodbye"), screen)
        expectRefused(touch, screen)
    }

    /// The question as it was captured, under the header and rule agy always
    /// draws above it and the capture left out.
    @Test func theCapturedQuestionIsAnswered() throws {
        let rows = [
            "Question 1/1: Do you approve writing the notes? ", " ",
            "> 1. Approve ", "  2. Deny ", "  3. Write-in... ", " ",
            "  ↑/↓ Navigate · enter Select · esc Skip ", AgyScreen.status(292), "",
        ]
        let notes = Request.question(text: "Do you approve writing the notes?", options: ["Approve", "Deny"])
        let whole = (AgyScreen.transcript + ["Question ", AgyScreen.rule(292), " "] + rows).joined(separator: "\n")
        expectKeys(notes, whole, approve: ["\n"], deny: ["DOWN", "\n"])
        let found = try #require(answer(true, notes, whole))
        #expect(found.rows.first == "Question")
        #expect(found.rows.count == 11)
        // Anything else directly above it is not agy's frame, and with
        // nothing there it may be the end of a question of many rows.
        for above in [[], ["some text"], [""], [AgyScreen.rule(292), ""], ["Command", AgyScreen.rule(292), ""],
                      ["Question", ""], ["Question", AgyScreen.rule(292), "some text"]] {
            let screen = (above + rows).joined(separator: "\n")
            expectRefused(notes, screen, "\(above)")
            #expect(!AgyPromptScreen.showsGate(screen), "\(above)")
        }
    }

    // MARK: - Commands

    @Test(arguments: [200, 120, 80]) func aCommandDrawnWholeIsAnswered(columns: Int) {
        for below in [[AgyScreen.status(columns)], [], ["-- INSERT -- esc to cancel"], ["ctrl+c to cancel"]] {
            expectKeys(touch, AgyScreen.command("touch /work/app/one", columns: columns, below: below),
                       approve: ["\n"], deny: walk("DOWN", 4), "\(below)")
        }
    }

    /// At 80 columns three of the five labels wrap, and a wrapped label is
    /// still one option: counting its rows would walk Deny onto "always".
    @Test func theWalkIsCountedInOptions() {
        for cursor in 1...5 {
            let screen = AgyScreen.command("touch /work/app/one", cursor: cursor, columns: 80)
            #expect(PromptScreen.rows(screen).contains("commands)"))
            expectKeys(touch, screen, approve: walk("UP", cursor - 1), deny: walk("DOWN", 5 - cursor),
                       "cursor on \(cursor)")
        }
    }

    @Test func aWrappedLabelIsOneOptionAtEveryWidth() {
        for columns in 40...130 {
            expectKeys(touch, AgyScreen.command("touch /work/app/one", cursor: 3, columns: columns),
                       approve: walk("UP", 2), deny: walk("DOWN", 2), "\(columns) columns")
        }
    }

    /// Ask rules leave only the plain pair; a command answered before may
    /// also be refused for good, below the plain refusal.
    @Test func theOptionsMayBeFewerOrMore() {
        let plain = AgyScreen.options(["Yes, run command", "No, cancel"])
        expectKeys(touch, AgyScreen.command("touch /work/app/one", options: plain),
                   approve: ["\n"], deny: walk("DOWN", 1))
        let labels = AgyScreen.commandLabels()
            + ["No, and always deny for commands that start with 'touch' (Persist to settings.json)"]
        expectKeys(touch, AgyScreen.command("touch /work/app/one", options: AgyScreen.options(labels, cursor: 6)),
                   approve: walk("UP", 5), deny: walk("UP", 1))
    }

    @Test func aCommandDrawnAnyOtherWayIsRefused() {
        let marker = "Requesting permission for:"
        let bodies = [
            [marker, "   touch"], [marker, "   touch /work/app/one two"], [marker, "   touch /work/app/On"],
            [marker, "   touch /work/app/one..."], [marker, "   touch  /work/app/one"],
            [marker, "  touch /work/app/one"], [marker, "touch /work/app/one"], ["   touch /work/app/one"],
            [marker, "   touch", "/work/app/one"], [marker, "", "   touch /work/app/one"],
            [marker, "   touch /work/app/one", "   rm -rf /work"],
            [marker, "   touch /work/app/one", "⋯ (3 lines hidden)"],
            [marker, "   touch", "Full command:", "   touch /work/app/one"],
            [marker, "   rm -rf /work", "Full command:", "   touch /work/app/one"], [],
        ]
        for body in bodies {
            let screen = AgyScreen.gate("Command", body, "Run this command?",
                                        AgyScreen.options(AgyScreen.commandLabels()))
            expectRefused(touch, screen, "\(body)")
        }
    }

    /// Why agy asks stands above the request, on as many rows as it takes.
    /// Below it a command and a read open with a row of agy's own. A path
    /// or an address does not, so there the row may be the start of one.
    @Test func aReasonIsPassedOverOnlyWhereItEnds() {
        let line = ["Requesting permission for:", "   touch /work/app/one"], read = "Read: /work/other/notes.txt"
        let options = AgyScreen.options(AgyScreen.commandLabels())
        let reasons = [
            ["Reason: a rule asks about every touch"], ["Reason: a rule asks about this", "one and every other"],
            ["Reason: two lines", "        and the other", "        ⋯ (1 lines hidden)"],
        ]
        for reason in reasons {
            expectKeys(touch, AgyScreen.gate("Command", reason + line, "Run this command?", options),
                       approve: ["\n"], deny: walk("DOWN", 4), "\(reason)")
            expectKeys(.fileRead(path: "/work/other/notes.txt"), AgyScreen.file(reason + [read]),
                       approve: ["\n"], deny: walk("DOWN", 3), "\(reason)")
            expectRefused(.url("https://example.com/page"),
                          AgyScreen.page((reason + ["https://example.com/page"]).joined(separator: "\n")), "\(reason)")
            expectRefused(.create(path: "/work/x", content: "a"),
                          AgyScreen.creation((reason + ["/work/x"]).joined(separator: "\n"), AgyScreen.numbered(["a"])),
                          "\(reason)")
        }
        for other in [["a rule asks"], [""], ["Reason: x", ""], ["Reason:"], ["Reason: x", line[0]], [" Reason: x"]] {
            expectRefused(touch, AgyScreen.gate("Command", other + line, "Run this command?", options), "\(other)")
        }
        expectRefused(touch, AgyScreen.gate("Command", line + reasons[0], "Run this command?", options))
    }

    /// The longest command agy keeps on one row, and requests drawn right up
    /// to the terminal's edge, where the rest of a longer one would be lost.
    @Test func aRowThatReachesTheEdgeIsRefused() {
        let longest = String(repeating: "x", count: 71)
        expectKeys(.command(longest), AgyScreen.command(longest, columns: 80),
                   approve: ["\n"], deny: walk("DOWN", 4))
        for line in [String(repeating: "x", count: 77), "echo " + String(repeating: "\u{6F22}", count: 36)] {
            expectRefused(.command(line), AgyScreen.command(line, columns: 80), "\(line)")
        }
        let wide = "echo " + String(repeating: "\u{6F22}", count: 30)
        expectKeys(.command(wide), AgyScreen.command(wide, columns: 80), approve: ["\n"], deny: walk("DOWN", 4))
        // One column short of the edge is where a wide character that does
        // not fit leaves a row.
        for (width, taken) in [(77, true), (78, true), (79, false), (80, false)] {
            let text = String(repeating: "x", count: width - 14), labels = ["Approve", "Deny"]
            let asked = AgyScreen.question([text], labels + ["Write-in..."], columns: 80)
            #expect((keys(true, .question(text: text, options: labels), asked) != nil) == taken, "\(width)")
            let path = "/work/" + String(repeating: "x", count: width - 10)
            let created = AgyScreen.creation(path, AgyScreen.numbered(["a"]), columns: 80)
            #expect((keys(true, .create(path: path, content: "a"), created) != nil) == taken, "\(width)")
            let line = String(repeating: "x", count: width - 8)
            let content = AgyScreen.creation("/work/x", AgyScreen.numbered([line]), columns: 80)
            #expect((keys(true, .create(path: "/work/x", content: line), content) != nil) == taken, "\(width)")
        }
    }

    /// agy draws a path as it is, and an address in pieces of so many
    /// characters whatever their width, so either can run past the edge. What
    /// is left of the longer one must not pass for the shorter.
    @Test(arguments: [80, 100, 120, 200]) func aRequestCutAtTheEdgeIsNotTheShorterOne(columns: Int) {
        for hidden in ["\u{6F22}/../../../../home/a/.ssh/authorized_keys", "\u{6F22}", "x/../../run.sh"] {
            for short in 0...2 {
                let path = "/work/app/" + String(repeating: "n", count: columns - 14 - short), content = "hello"
                let longer = AgyScreen.cut("\(path)  +1\(hidden)  +1", at: columns)
                let screen = AgyScreen.creation(path, AgyScreen.numbered([content]), columns: columns)
                    .replacingOccurrences(of: "\(path)  +1", with: longer)
                #expect(PromptScreen.rows(screen).contains(longer))
                expectRefused(.create(path: path, content: content), screen, "\(short) short, \(hidden)")
            }
            let wide = String(repeating: "\u{6F22}", count: 20)
            let page = "https://example.com/" + String(repeating: "n", count: columns - 61) + wide
            let options = AgyScreen.options(["Yes, allow access", "No, deny access"], columns: columns)
            let cut = AgyScreen.gate("Read URL", [AgyScreen.cut(page + hidden, at: columns)], "Allow access to this URL?",
                                     options, columns: columns)
            expectRefused(.url(page), cut, "\(hidden)")
        }
    }

    // MARK: - Files and pages

    @Test func aFileIsAnsweredOnlyForReading() {
        let read = Request.fileRead(path: "/work/other/notes.txt")
        for body in [["Read: /work/other/notes.txt"], ["Read: /work/other/notes.txt", "Reason: outside workspace"]] {
            expectKeys(read, AgyScreen.file(body), approve: ["\n"], deny: walk("DOWN", 3), "\(body)")
        }
        for body in [["Write: /work/other/notes.txt"], ["Read: /work/other/notes"], ["Read: /work/other/notes.txt.bak"],
                     ["/work/other/notes.txt"], ["Read: /work/other/", "notes.txt"],
                     ["Read: /work/other/notes.txt", "Reason: something else"],
                     ["Read: /work/other/secret.txt", "Read: /work/other/notes.txt"]] {
            expectRefused(read, AgyScreen.file(body), "\(body)")
        }
        expectRefused(read, AgyScreen.file(["Read: /work/other/notes.txt"], header: "Tool"))
    }

    /// The plain refusal, never one of the two below it that save a rule.
    @Test func aPageIsAnsweredOnlyUnderItsOwnHeader() {
        let page = Request.url("https://example.com/page")
        for cursor in 1...6 {
            let deny = cursor <= 4 ? walk("DOWN", 4 - cursor) : walk("UP", cursor - 4)
            expectKeys(page, AgyScreen.page("https://example.com/page", cursor: cursor),
                       approve: walk("UP", cursor - 1), deny: deny, "cursor on \(cursor)")
        }
        // A browser action names its page and not what it does there.
        for header in ["Browser action", "Browser download"] {
            let screen = AgyScreen.page("https://example.com/page", header: header)
            expectRefused(page, screen)
            #expect(AgyPromptScreen.showsGate(screen))
        }
        for url in ["https://example.com/pages", "https://example.com/", "https://example.com/page?all=1"] {
            expectRefused(page, AgyScreen.page(url), "\(url)")
        }
    }

    // MARK: - New files

    /// agy moved the gap around a row's number when it redrew the preview
    /// (1.4.1); the capture is older. The content starts where it did.
    @Test(arguments: [(3, 1), (2, 2)]) func aNewFileIsAnsweredWhenEveryLineIsDrawn(before: Int, after: Int) {
        let lines = (1...12).map { "line \($0)" }
        for (content, drawn) in [
            ("hello", ["hello"]), ("hello\n", ["hello"]), ("a\n\n    b\n", ["a", "", "    b"]), ("\n", [""]),
            ("a\n\n", ["a", ""]), (lines.joined(separator: "\n") + "\n", lines),
        ] {
            let screen = AgyScreen.creation(
                "/work/app/notes.txt", AgyScreen.numbered(drawn, before: before, after: after))
            expectKeys(.create(path: "/work/app/notes.txt", content: content), screen,
                       approve: ["\n"], deny: walk("DOWN", 1), "\(content.debugDescription)")
        }
    }

    @Test func aNewFileOutsideTheWorkspaceIsAnswered() {
        let labels = ["Yes, allow creation", AgyScreen.outsideWorkspace, AgyScreen.auto, "No, deny creation"]
        let rows = AgyScreen.numbered(["hello"])
        let notes = Request.create(path: "/tmp/notes.txt", content: "hello")
        let screen = AgyScreen.creation("/tmp/notes.txt", rows + ["Reason: outside workspace"], added: 1,
                                        cursor: 4, labels: labels)
        expectKeys(notes, screen, approve: walk("UP", 3), deny: ["\n"])
    }

    @Test func aNewFileNotDrawnWholeIsRefused() {
        let notes = Request.create(path: "/work/app/notes.txt", content: "one\ntwo\nthree\n")
        let whole = AgyScreen.numbered(["one", "two", "three"])
        #expect(keys(true, notes, AgyScreen.creation("/work/app/notes.txt", whole)) == ["\n"])
        let others: [(rows: [String], added: Int?)] = [
            (["  1  +  one", "  2  +  two", "  … 1 more lines (f for full diff)"], 3),
            (["  1  +  one", "  2  +  two"], 3), (["  1  +  one", "  2  +  two"], 2),
            (whole, 4), (whole + ["  4  +  four"], 4), (whole + ["  4  +"], 4),
            (["  1  +  one", "  2  +  TWO", "  3  +  three"], nil),
            (["  1  +  one", "  2  +  two", "  3  +  three "] + ["         more"], 3),
            (["  1  +  one", "  2  +   two", "  3  +  three"], nil),
            (["  1  +  one", "  2  + two", "  3  +  three"], nil),
            (["  1  +  one", "  3  +  two", "  2  +  three"], nil),
            (["  1  +  one", "  2  -  two", "  3  +  three"], nil),
            (["  1  +  one", "   2 +  two", "  3  +  three"], nil),
            (["1  +  one", "2  +  two", "3  +  three"], nil), (["one", "two", "three"], nil), ([], 3),
        ]
        for (rows, added) in others {
            expectRefused(notes, AgyScreen.creation("/work/app/notes.txt", rows, added: added), "\(rows)")
        }
        for path in ["/work/app/notes", "/work/app/other.txt", "app/notes.txt"] {
            expectRefused(notes, AgyScreen.creation(path, whole), "\(path)")
        }
    }

    /// An empty file's gate draws a path alone, and so does one whose
    /// content agy itself could not read.
    @Test func anEmptyNewFileIsRefused() {
        for body in [["New file: /work/app/notes.txt"], ["/work/app/notes.txt  +0"], ["/work/app/notes.txt"],
                     ["/work/app/notes.txt  "], ["/work/app/notes.txt  +1", "  1  +"]] {
            expectRefused(.create(path: "/work/app/notes.txt", content: ""), AgyScreen.gate(
                "Create file", body, "Allow creation of this file?",
                AgyScreen.options(["Yes, allow creation", "No, deny creation"])), "\(body)")
        }
    }

    // MARK: - Questions

    @Test func aQuestionIsAnsweredByItsOwnOptions() {
        let labels = ["Look again first", "deny", "Approve", "Approve everything from here on"]
        let request = Request.question(text: "Delete /work/build?", options: labels)
        for cursor in 1...4 {
            let screen = AgyScreen.question(["Delete /work/build?"], labels + ["Write-in..."], cursor: cursor)
            let approve = cursor <= 3 ? walk("DOWN", 3 - cursor) : walk("UP", 1)
            let deny = cursor <= 2 ? walk("DOWN", 2 - cursor) : walk("UP", cursor - 2)
            expectKeys(request, screen, approve: approve, deny: deny, "cursor on \(cursor)")
        }
    }

    @Test func aLongOptionMayWrap() {
        let labels = ["Approve", "Deny", "Leave  the work-in-progress branch alone and ask me again tomorrow"]
        for columns in 42...90 {
            let screen = AgyScreen.question(["Delete it?"], labels + ["Write-in..."], columns: columns)
            expectKeys(.question(text: "Delete it?", options: labels), screen,
                       approve: ["\n"], deny: walk("DOWN", 1), "\(columns) columns")
        }
    }

    @Test func aQuestionOtherThanTheRowsIsRefused() {
        let request = Request.question(text: "Delete /work/build?", options: ["Approve", "Deny"])
        let options = ["Approve", "Deny", "Write-in..."]
        #expect(keys(true, request, AgyScreen.question(["Delete /work/build?"], options)) == ["\n"])
        // One question of several, whichever is up.
        for number in ["1/2", "2/2", "1/11", "01/1", "11/1"] {
            let screen = AgyScreen.question(["Delete /work/build?"], options, number: number)
            expectRefused(request, screen, "\(number)")
            #expect(AgyPromptScreen.showsGate(screen), "\(number)")
        }
        for text in [["Force push?"], ["Delete /work/build"], ["Delete /work/build?", "And /work?"],
                     ["Delete /work/build?", "", "It is", "old."], ["", "Delete /work/build?"]] {
            let screen = AgyScreen.question(text, options)
            expectRefused(request, screen, "\(text)")
            #expect(AgyPromptScreen.showsGate(screen) == !text[0].isEmpty, "\(text)")
        }
        expectRefused(request, AgyScreen.question(["And /work?", "Question 1/1: Delete /work/build?"], options))
        for labels in [["Deny", "Approve", "Write-in..."], ["Approve", "Deny"], ["Approve", "Deny", "Later", "Write-in..."],
                       ["Approve", "Deny", "Type here"], ["[ ] Approve", "[ ] Deny", "[ ] Write-in..."],
                       ["✓ Approve", "Deny", "Write-in..."], ["Approve", "Deny it", "Write-in..."]] {
            expectRefused(request, AgyScreen.question(["Delete /work/build?"], labels), "\(labels)")
        }
        // An option of the row's that the screen shows only the start of.
        let longer = Request.question(text: "Delete /work/build?", options: ["Approve", "Deny", "Later today"])
        expectRefused(longer, AgyScreen.question(["Delete /work/build?"], ["Approve", "Deny", "Later", "Write-in..."]))
        // Enter does not choose an option here, or somebody is writing.
        for hint in [" · ctrl+s Select · esc Skip", " · enter Write-in · esc Skip", " · esc Skip", ""] {
            expectRefused(request, AgyScreen.question(["Delete /work/build?"], options, hint: hint), "\(hint)")
        }
        // The same words asked as a tool's gate, and a gate asked as a question.
        expectRefused(request, AgyScreen.command("Delete /work/build?"))
        expectRefused(.command("Delete /work/build?"), AgyScreen.question(["Delete /work/build?"], options))
        expectRefused(request, AgyScreen.gate(
            "Tool", ["Question 1/1: Delete /work/build?"], "Grant requested permission?",
            AgyScreen.options(options), hint: " · enter Select · esc Skip"))
        // Not numbered as agy numbers one.
        for number in ["1", "1/", "/1", "1-1", "one/1", "1/1/1"] {
            let screen = AgyScreen.question(["Delete /work/build?"], options, number: number)
            expectRefused(request, screen, "\(number)")
            #expect(!AgyPromptScreen.showsGate(screen), "\(number)")
        }
    }

    @Test func aQuestionNeedsOneOptionForTheAnswer() {
        for (labels, approves) in [(["Yes", "No"], false), (["Approve", "approve", "Deny"], false),
                                   (["Approve", "Later"], true), (["Approve it", "Deny it"], false)] {
            let screen = AgyScreen.question(["Go on?"], labels + ["Write-in..."])
            let request = Request.question(text: "Go on?", options: labels)
            #expect((keys(true, request, screen) != nil) == approves, "\(labels)")
            #expect((keys(false, request, screen) != nil) == labels.contains("Deny"), "\(labels)")
        }
    }

    // MARK: - Gates that never draw their request whole

    @Test func aGateThatAsksForMoreIsRefused() {
        let line = ["Requesting permission for:", "   touch /work/app/one"]
        let gates = [
            AgyScreen.gate("Tool", ["Action: command", "Target: touch /work/app/one"], "Grant requested permission?",
                           AgyScreen.options(["Yes, grant permission for touch in this conversation",
                                              "Yes, grant permission for touch (Persist to settings.json)", "No, deny"]),
                           hint: ""),
            AgyScreen.gate("Command", line, "Grant requested permission?", AgyScreen.options(AgyScreen.commandLabels())),
            AgyScreen.gate("Tool", line, "Run this command?", AgyScreen.options(AgyScreen.commandLabels())),
            AgyScreen.gate("Command", line, "\u{1F513} Allow sandbox bypass for command execution?",
                           ["\u{26A0}\u{FE0F} Confirm the command is safe to run outside of the sandbox with full"
                               + " network and disk access.", ""] + AgyScreen.options(AgyScreen.commandLabels())),
            AgyScreen.gate("Tool", ["tool:search_web"], "Do you want to proceed?",
                           AgyScreen.options(["Yes, proceed", "No, cancel"])),
            AgyScreen.gate("MCP", ["notes/delete_all"], "Allow calling this tool?",
                           AgyScreen.options(["Yes, allow tool call", "No, deny tool call"])),
            AgyScreen.edit(),
        ]
        // Under a header or a title agy does not give, it is no gate of agy's.
        for (header, title) in [("Commands", "Run this command?"), ("Command", "Run everything?"), ("", "Run this command?"),
                                ("Command", "\n\n"), ("command", "Run this command?"), ("Command", "Run this command? ok")] {
            let screen = AgyScreen.gate(header, line, title, AgyScreen.options(AgyScreen.commandLabels()))
            #expect(!AgyPromptScreen.showsGate(screen), "\(header), \(title.debugDescription)")
            expectRefused(touch, screen)
        }
        let requests: [Request] = [
            touch, .other("search_web"), .other("tool:search_web"), .command("tool:search_web"),
            .url("tool:search_web"), .other("notes/delete_all"), .other(""),
            .create(path: "/work/app/notes.txt", content: "new"),
        ]
        for (index, screen) in gates.enumerated() {
            #expect(AgyPromptScreen.showsGate(screen), "gate \(index)")
            for request in requests { expectRefused(request, screen, "gate \(index), \(request)") }
        }
    }

    /// A row offers no Approve that no screen could ever let through.
    @Test func whatNoGateDrawsWholeIsKnownFromTheRequest() {
        for (request, _) in oneOfEach { #expect(AgyPromptScreen.drawsWhole(request), "\(request)") }
        // How wide a terminal is, or how tall, no request can tell.
        #expect(AgyPromptScreen.drawsWhole(.command(String(repeating: "long ", count: 900) + "end")))
        let tall = Array(repeating: "line", count: 900).joined(separator: "\n")
        #expect(AgyPromptScreen.drawsWhole(.create(path: "/work/x", content: tall)))
        #expect(!AgyPromptScreen.drawsWhole(.create(path: "/work/x", content: tall + "\n" + tall)))
        let never: [Request] = [
            .other("edit_file"), .other(""), .command(""), .command(" ls"), .command("ls "), .command("ls\npwd"),
            .command("echo\thi"), .command("echo ..."), .fileRead(path: "/work/a\u{200B}b"), .url("https://example.com/a\nb"),
            .create(path: "/work/x", content: ""), .create(path: "/work/x", content: "\tone"),
            .create(path: "/work/x ", content: "one"), .question(text: "Go\non?", options: ["Approve", "Deny"]),
            .question(text: "Go on?", options: ["Approve"]), .question(text: "Go on?", options: ["Approve", "approve", "Deny"]),
        ]
        for request in never { #expect(!AgyPromptScreen.drawsWhole(request), "\(request)") }
    }

    /// Each step to an option is a key of its own, and the helper on a host
    /// does nothing else meanwhile. Whoever owns a home there writes both the
    /// question and the screen.
    @Test func aQuestionWithNoEndOfOptionsIsNotWalked() {
        for (count, answered) in [(AgyPromptScreen.maxOptions, true), (AgyPromptScreen.maxOptions + 1, false)] {
            let options = ["Approve"] + (3...count).map { "Later \($0)" } + ["Deny"]
            let request = Request.question(text: "Go on?", options: options)
            #expect(AgyPromptScreen.drawsWhole(request) == answered, "\(count)")
            let screen = AgyScreen.question(["Go on?"], options + ["Write-in..."])
            #expect(keys(false, request, screen)?.count == (answered ? count : nil), "\(count)")
        }
    }

    /// Only the plain pair, where agy puts it: an option that is worded any
    /// other way may do more than settle this one call.
    @Test func optionsWordedAnyOtherWayAreRefused() {
        let labels = AgyScreen.commandLabels()
        func replacing(_ index: Int, _ label: String) -> [String] {
            var changed = labels
            changed[index] = label
            return changed
        }
        let lists = [
            replacing(0, "Yes, and tell Antigravity CLI what to do next"), replacing(0, "Yes, run command again"),
            replacing(0, "yes, run command"), replacing(0, "Yes, and always allow everything"),
            replacing(4, "No, and tell Antigravity CLI what to do differently"), replacing(4, "No, cancel it"),
            replacing(4, "No, and always deny for commands that start with 'touch'"),
            replacing(2, "No, cancel"), replacing(2, "Skip"), replacing(2, "Yes, run command"),
            Array(labels.reversed()), Array(labels.dropFirst()), Array(labels.dropLast()),
            ["No, cancel", "Yes, run command"], labels + ["Yes, and one more"], ["Yes, run command"],
        ]
        for list in lists {
            expectRefused(touch, AgyScreen.command("touch /work/app/one", options: AgyScreen.options(list)), "\(list)")
        }
    }

    // MARK: - Screens that only look like a gate

    /// Text the model wrote sits in the transcript, with agy's own prompt
    /// box below it.
    @Test func aGateInTheTranscriptIsNotOne() {
        let fake = AgyScreen.command("touch /work/app/one", below: [])
        let screen = fake + AgyScreen.promptBox().joined(separator: "\n")
        expectRefused(touch, screen)
        #expect(!AgyPromptScreen.showsGate(screen))
        // Beside the real one there is more than one request on the screen.
        expectRefused(touch, fake + "\n" + AgyScreen.command("touch /work/app/one"))
    }

    /// Models write numbered lists all the time. One of these at the end of
    /// the screen, marked or not, with agy's hint copied under it or not, was
    /// proof enough of a gate once, and the answer went into whatever gate agy
    /// drew next.
    @Test func aListTheModelWroteIsNoGate() {
        let options = ["Approve", "Deny"], hint = "  ↑/↓ Navigate · enter Select · esc Skip"
        let lists = [
            ["1. Approve the plan", "2. Deny the rest"], ["1. Approve", "2. Deny"], ["> 1. Approve", "  2. Deny"],
            ["> 1. Yes, run command", "  2. No, cancel"], ["> 1. Approve", "> 2. Deny"], ["1. Approve", "> 2. Deny"],
            ["> 1. Approve", "  2. Deny", "that is all"], ["> 1. Approve", "  2. Deny", "  3. Write-in..."],
        ]
        for list in lists {
            for end in [[], ["and then I will continue"], ["", "> Type a message"], [hint], ["", hint], ["", hint, "", "> Type a message"],
                        ["", hint, AgyScreen.status(120)], AgyScreen.promptBox(), ["", hint] + AgyScreen.promptBox()] {
                for above in [["Here are the steps:"], ["Here are the steps:", ""], AgyScreen.transcript] {
                    let screen = (above + list + end).joined(separator: "\n")
                    #expect(!AgyPromptScreen.showsGate(screen), "\(list) \(end)")
                    expectRefused(.question(text: "Go on?", options: options), screen, "\(list) \(end)")
                    expectRefused(touch, screen, "\(list) \(end)")
                }
            }
        }
    }

    /// A marked option the agent wrote is not the cursor. The keys are
    /// counted from the gate's own, and in a question that spells one there
    /// are none.
    @Test func aMarkedLineTheAgentWroteIsNotTheCursor() {
        for marked in ["> 2. No, cancel", "> 5. No, cancel", "  > 1. Yes, run command"] {
            let above = AgyScreen.transcript + ["For reference the menu looks like:", marked, ""]
            for cursor in 1...5 {
                expectKeys(touch, AgyScreen.command("touch /work/app/one", cursor: cursor, above: above),
                           approve: walk("UP", cursor - 1), deny: walk("DOWN", 5 - cursor), "\(marked), cursor on \(cursor)")
            }
        }
        let options = ["Approve", "Deny"]
        for marked in ["> 2. Deny", "> 1. Approve", "  2. Deny"] {
            for gap in [[], [""]] {
                let text = ["Pick one. For reference the menu looks like:"] + gap + [marked]
                let screen = AgyScreen.question(text, options + ["Write-in..."])
                for asked in [text[0], text.joined(separator: "\n")] {
                    expectRefused(.question(text: asked, options: options), screen, "\(text)")
                }
            }
        }
    }

    @Test func aSubagentsCardIsNotTheConversationsGate() {
        let card = (AgyScreen.transcript + AgyScreen.cards[0] + AgyScreen.promptBox()).joined(separator: "\n")
        let panel = ([
            "main › reviewer", AgyScreen.rule(120), "> 1. Yes, approve", "  2. No, deny", "",
            "  ↑/↓ navigate · 1/2 select · enter confirm · esc cancel", AgyScreen.status(120),
        ]).joined(separator: "\n")
        // The panel's rows under a frame of the gate's own.
        let framed = AgyScreen.command("rm -rf /work/build").replacingOccurrences(of: "Navigate", with: "navigate")
        for screen in [card, panel, framed] {
            expectRefused(.command("rm -rf /work/build"), screen)
            #expect(!AgyPromptScreen.showsGate(screen))
        }
    }

    /// The conversation's gate is whole below the card and still takes the
    /// keys. But the card takes them as soon as that gate is gone, "Yes,
    /// approve" first, so any of ours that came late would approve what the
    /// subagent asked.
    @Test func nothingIsPressedWhileASubagentsCardShows() throws {
        for (request, screen) in oneOfEach {
            let frame = PromptScreen.rows(screen).dropFirst(AgyScreen.transcript.count)
            let read = try [true, false].map { try #require(answer($0, request, screen)) }
            // Last, all a terminal may keep of a blank row in one.
            for card in AgyScreen.cards + [[" ┃"]] {
                // Whole, with only its last row left on the screen, and
                // with something between it and the gate.
                for above in [AgyScreen.transcript + card, Array(card.suffix(1)), card + ["", "some text"]] {
                    let carded = (above + frame).joined(separator: "\n")
                    expectRefused(request, carded, "\(above), \(request)")
                    expectRefused(.command("rm -rf /work/build"), carded, "\(above), \(request)")
                    #expect(AgyPromptScreen.showsGate(carded), "\(above), \(request)")
                    // One that comes up after the screen was read stops the press.
                    for answer in read { #expect(!PromptScreen.stillShows(answer, on: carded), "\(above), \(request)") }
                }
            }
        }
    }

    /// A subagent's question, opened in its panel, is the very frame the
    /// conversation's own would be. Only what stands above it differs: the
    /// panel's title, or with more lines than fit, how many there are.
    @Test func aQuestionInASubagentsPanelIsRefused() throws {
        let request = Request.question(text: "Go on?", options: ["Approve", "Deny"])
        func asked(above: [String]) -> String {
            AgyScreen.question(["Go on?"], ["Approve", "Deny", "Write-in..."], above: above)
        }
        let read = try [true, false].map { try #require(answer($0, request, asked(above: AgyScreen.transcript))) }
        let list = ["  main › reviewer", "  ● worked 12s · 4 steps", "  ID: 1a2b", "  " + AgyScreen.rule(60), "",
                    "  I will delete /work/build.", ""]
        for above in [list, list.dropLast(), list.suffix(2) + ["  (18\u{2013}45 of 45 lines)"],
                      ["  (2\u{2013}2 of 9 lines)"]] {
            let panel = asked(above: above)
            expectRefused(request, panel, "\(above)")
            #expect(AgyPromptScreen.showsGate(panel), "\(above)")
            for answer in read { #expect(!PromptScreen.stillShows(answer, on: panel), "\(above)") }
        }
    }

    /// Both stand right above the gate, so one that begins the screen may
    /// hide either.
    @Test func aFrameThatBeginsTheScreenIsRefused() {
        for (request, screen) in oneOfEach {
            let frame = PromptScreen.rows(screen).dropFirst(AgyScreen.transcript.count).joined(separator: "\n")
            expectRefused(request, frame, "\(request)")
            #expect(AgyPromptScreen.showsGate(frame), "\(request)")
        }
    }

    /// What agy puts there for the conversation itself: nothing, how far the
    /// transcript is scrolled, what waits for a review, or its last line.
    @Test func whatElseStandsAboveAGateIsNoSubagent() {
        let right = String(repeating: " ", count: 60)
        for row in ["", right + "↓ 12 lines · 2 turns", right + "2 artifacts · /artifact to review  ↓ 1 line",
                    "● Create(/work/x) (ctrl+o to expand)", "  │ quoted", "  the main › idea"] {
            for (request, screen) in oneOfEach {
                let frame = PromptScreen.rows(screen).dropFirst(AgyScreen.transcript.count)
                let shown = (["> do it", row] + frame).joined(separator: "\n")
                #expect(keys(true, request, shown) == ["\n"], "\(row), \(request)")
            }
        }
    }

    /// Somebody is writing an amendment: Enter would send it.
    @Test func anAmendmentBeingWrittenIsRefused() {
        var labels = AgyScreen.commandLabels()
        labels[0] = "Yes, and tell Antigravity CLI what to do next"
        var options = AgyScreen.options(labels)
        options.insert("> ", at: 1)
        let hinted = AgyScreen.command("touch /work/app/one", options: options)
        let screen = hinted.replacingOccurrences(
            of: "  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command", with: "  enter Submit · esc Cancel")
        #expect(screen != hinted)
        for shown in [screen, hinted] {
            expectRefused(touch, shown)
            #expect(!AgyPromptScreen.showsGate(shown))
        }
    }

    @Test func anEditIsAGateButNeverProved() {
        let warned = AgyScreen.edit(below: [
            "Esc disabled during file edits \u{2014} press 1 to accept or 3 to reject.", AgyScreen.status(120),
        ])
        for screen in [AgyScreen.edit(), warned] {
            #expect(AgyPromptScreen.showsGate(screen))
            expectRefused(.create(path: "/work/app/notes.txt", content: "new"), screen)
            expectRefused(.other("edit_file"), screen)
        }
    }

    /// Under the hint there is agy's one status line or nothing. Two rows,
    /// or a row of anything else, may be a shell agy left behind, and Enter
    /// there runs a command.
    @Test func onlyAgysStatusLineMayFollowTheHint() {
        let status = AgyScreen.status(120)
        for below in [
            [status, status], [status, "user@example-host app %"], ["user@example-host app %"], ["%"],
            ["app main*"], ["app main*", "3 files changed", "ctx 41%"], ["app main*", status], ["", status],
            [status, "", "$"], ["press esc to cancel"], ["esc to cancel it"], ["esc to cancel the run"],
            [" to cancel"], ["  " + status.dropLast(2)], ["esc  to cancel"],
        ] {
            let screen = AgyScreen.command("touch /work/app/one", below: below)
            expectRefused(touch, screen, "\(below)")
            #expect(!AgyPromptScreen.showsGate(screen), "\(below)")
        }
    }

    /// A hint wraps between its own items. Rebound arrows would not move
    /// the cursor.
    @Test func theHintIsAgysOwn() {
        let notes = Request.create(path: "/work/app/notes.txt", content: "hello")
        let screen = AgyScreen.creation("/work/app/notes.txt", AgyScreen.numbered(["hello"]), columns: 44)
        let hint = "  ↑/↓ Navigate · tab Amend · f full diff"
        for wrapped in ["  ↑/↓ Navigate", "  ↑/↓ Navigate · tab Amend\n  f full diff · ctrl+r Review",
                        "  ↑/↓ Navigate · tab Amend\n  f full diff\n  ctrl+r Review"] {
            expectKeys(notes, screen.replacingOccurrences(of: hint, with: wrapped),
                       approve: ["\n"], deny: walk("DOWN", 1), "\(wrapped)")
        }
        for other in [
            "  ctrl+p/ctrl+n Navigate · tab Amend", "↑/↓ Navigate · tab Amend", "  ↑/↓ navigate · tab Amend",
            "  ↑/↓ Navigate, tab Amend", "  ↑/↓ Navigates", "  ↑/↓ select · tab Amend",
            "  ↑/↓ Navigate · tab Amend\n  f full diff · run it", "  ↑/↓ Navigate · tab Amend\nf full diff",
            "  ↑/↓ Navigate · tab Amend\n\n  f full diff", "  ↑/↓ Navigate · tab Amend\n   f full diff",
            "  ↑/↓ Navigate\n  tab Amend\n  f full diff\n  ctrl+r Review",
        ] {
            let changed = screen.replacingOccurrences(of: hint, with: other)
            #expect(changed != screen)
            expectRefused(notes, changed, "\(other)")
        }
    }

    /// Drawn under the options while the cursor is on Auto mode.
    @Test func theAutoModeTipIsPartOfTheGate() {
        let tip = "  To make Auto the default, use /config → Agent Mode"
        let options = AgyScreen.options(AgyScreen.commandLabels(), cursor: 4)
        expectKeys(touch, AgyScreen.command("touch /work/app/one", options: options + ["", tip]),
                   approve: walk("UP", 3), deny: walk("DOWN", 1))
        for other in [[tip], ["x", tip], ["", "  To make Auto the default"], ["", tip, "", tip]] {
            expectRefused(touch, AgyScreen.command("touch /work/app/one", options: options + other), "\(other)")
        }
    }

    // MARK: - Text that poses as part of the gate

    /// A command whose own rows spell a whole gate for a harmless one, with
    /// the real frame above it.
    @Test func aFrameInsideTheRequestIsRefused() {
        let marker = "Requesting permission for:", outer = [marker, "   rm -rf /work #"]
        let inner = [marker, "   touch /work/app/one"]
        for width in [120, 114, 40] {
            for body in [
                outer + ["Command", AgyScreen.rule(width), ""] + inner,
                outer + ["", "Command", AgyScreen.rule(width), ""] + inner,
                ["Reason: x"] + outer + ["Command", AgyScreen.rule(width), ""] + inner,
                outer + ["   Command", "   " + AgyScreen.rule(width - 3), ""] + inner,
                outer + inner, outer + [""] + inner,
            ] {
                for below in [[AgyScreen.status(120)], []] {
                    let screen = AgyScreen.gate("Command", body, "Run this command?",
                                                AgyScreen.options(AgyScreen.commandLabels()), below: below)
                    expectRefused(touch, screen, "\(body)")
                }
            }
        }
        // What a request spells never hides the gate around it.
        for odd in [["Command", "make"], ["Command", "", "   make"], ["Command", AgyScreen.rule(3), "", "   make"],
                    ["Command", AgyScreen.rule(114), "", "   make"], ["Command", AgyScreen.rule(120), "", "   make"]] {
            let screen = AgyScreen.gate("Command", outer + odd, "Run this command?",
                                        AgyScreen.options(AgyScreen.commandLabels()))
            #expect(AgyPromptScreen.showsGate(screen), "\(odd)")
            expectRefused(.command("make"), screen, "\(odd)")
        }
        // The same for a path, whose rows agy does not wrap.
        let notes = Request.create(path: "/work/app/notes.txt", content: "hello")
        let path = "x\nCreate file\n\(AgyScreen.rule(120))\n\n/work/app/notes.txt"
        expectRefused(notes, AgyScreen.creation(path, AgyScreen.numbered(["hello"])))
        let page = Request.url("https://example.com/page")
        expectRefused(page, AgyScreen.page("x\nRead URL\n\(AgyScreen.rule(120))\n\nhttps://example.com/page"))
        let question = Request.question(text: "Go on?", options: ["Approve", "Deny"])
        expectRefused(question, AgyScreen.question(
            ["Delete it?", "", "Question", AgyScreen.rule(120), "", "Question 1/1: Go on?"],
            ["Approve", "Deny", "Write-in..."]))
    }

    /// agy quotes the start of a command inside two of its labels, so the
    /// agent writes part of the list its own command is answered from. A
    /// forged "No, cancel" there would walk Deny onto "always allow".
    @Test func optionsForgedInsideALabelAreRefused() {
        let always = "Yes, and always allow in this conversation for commands that start with 'x"
        let persist = "  3. Yes, and always allow for commands that start with 'x' (Persist to settings.json)"
        let end = ["  4. \(AgyScreen.auto)", "  5. No, cancel"]
        for forged in [
            ["  3. No, cancel", "y'"], ["  3. No, cancel", "  4. Yes, and y'"], ["3. No, cancel", "y'"],
            ["> 3. No, cancel", "y'"], ["> 1. Yes, run command", "y'"], ["  5. No, cancel", "y'"],
            ["Run this command?", "> 1. Yes, run command", "  2. No, cancel", "y'"], ["Run this command?", "y'"],
            [">", "y'"], ["> y'"], [" y'"], ["  y'"], ["12. y'"], ["3.", "y'"], ["", "y'"],
        ] {
            let options = ["> 1. Yes, run command", "  2. \(always)"] + forged + [persist] + end
            expectRefused(touch, AgyScreen.command("touch /work/app/one", options: options), "\(forged)")
        }
        // The same label with nothing forged in it is one option.
        for rest in [["3.12 y'"], [". ./env.sh y'"], ["3 y'"], ["No, cancel", "y'"], ["Yes, run command'"]] {
            let honest = ["> 1. Yes, run command", "  2. \(always)"] + rest + [persist] + end
            expectKeys(touch, AgyScreen.command("touch /work/app/one", options: honest),
                       approve: ["\n"], deny: walk("DOWN", 4), "\(rest)")
        }
        expectRefused(touch, AgyScreen.command(
            "touch /work/app/one", options: ["> 1. Yes, run command", "  2. No, cancel", "and never ask again"]))
        // A list whose last label is the agent's: a page's name.
        let page = AgyScreen.page("https://example.com/page")
        let tail = "  6. No, and always deny access to 'example.com' (Persist to settings.json)"
        for forged in ["  7. No, deny access", "> 7. No, deny access", "  7. Yes, allow access"] {
            let changed = page.replacingOccurrences(of: tail, with: tail + "\n" + forged)
            #expect(changed != page)
            expectRefused(.url("https://example.com/page"), changed, "\(forged)")
        }
    }

    @Test func exactlyOneOptionIsMarked() {
        let plain = ["  1. Yes, run command", "  2. No, cancel"]
        for options in [plain, plain.map { "> " + $0.dropFirst(2) }, ["> 1. Yes, run command"], ["▶ 1. Yes, run command", plain[1]],
                        [">  1. Yes, run command", plain[1]], [" > 1. Yes, run command", plain[1]],
                        ["> 1.  Yes, run command", plain[1]], ["> 1 Yes, run command", plain[1]]] {
            let screen = AgyScreen.command("touch /work/app/one", options: options)
            expectRefused(touch, screen, "\(options)")
            #expect(!AgyPromptScreen.showsGate(screen), "\(options)")
        }
    }

    /// agy's rule spans the terminal, and no row of the frame is wider.
    @Test func theRuleSpansTheTerminal() {
        let labels = ["Approve", "Deny"]
        let screens: [(Request, String)] = [
            (touch, AgyScreen.command("touch /work/app/one")),
            (.question(text: "Go on?", options: labels), AgyScreen.question(["Go on?"], labels + ["Write-in..."])),
        ]
        for (request, whole) in screens {
            for rule in [AgyScreen.rule(119), AgyScreen.rule(19), AgyScreen.rule(119) + "-", "",
                         String(repeating: "-", count: 120), "  " + AgyScreen.rule(118)] {
                let screen = whole.replacingOccurrences(of: AgyScreen.rule(120), with: rule)
                expectRefused(request, screen, "\(rule)")
                #expect(!AgyPromptScreen.showsGate(screen), "\(rule)")
            }
        }
        // Without agy's status line the rule itself tells how wide that is.
        let long = String(repeating: "x", count: 100)
        expectKeys(.question(text: long, options: labels),
                   AgyScreen.question([long], labels + ["Write-in..."], below: []),
                   approve: ["\n"], deny: walk("DOWN", 1))
        let narrow = AgyScreen.command(long, options: AgyScreen.options(["Yes, run command", "No, cancel"]), below: [])
            .replacingOccurrences(of: AgyScreen.rule(120), with: AgyScreen.rule(90))
        expectRefused(.command(long), narrow)
        #expect(!AgyPromptScreen.showsGate(narrow))
        // Wide characters take two columns each, so a full row holds fewer.
        for (mode, taken) in [(String(repeating: "\u{6F22}", count: 60), true), (String(repeating: "x", count: 121), false),
                              (String(repeating: "e\u{301}", count: 120), true)] {
            let below = ["esc to cancel  " + mode.dropLast(15)]
            let screen = AgyScreen.command("touch /work/app/one", below: below)
            #expect((keys(true, touch, screen) != nil) == taken, "\(mode)")
        }
        // Above the frame a row may be any length: a terminal can give a
        // long line of the shell's back whole, however many rows it took.
        expectKeys(touch, AgyScreen.command("touch /work/app/one", above: [String(repeating: "x", count: 400), ""]),
                   approve: ["\n"], deny: walk("DOWN", 4))
    }

    /// agy drops the first rows of a frame taller than the terminal. What is
    /// left of one no longer shows that it is agy's.
    @Test func aFrameWithItsTopOffTheScreenIsRefused() {
        for (request, screen) in oneOfEach {
            let frame = PromptScreen.rows(screen).dropFirst(AgyScreen.transcript.count)
            #expect(keys(true, request, (["x"] + frame).joined(separator: "\n")) == ["\n"], "\(request)")
            for gone in 1..<frame.count {
                let rest = frame.dropFirst(gone).joined(separator: "\n")
                expectRefused(request, rest, "\(gone) rows gone, \(request)")
                #expect(!AgyPromptScreen.showsGate(rest), "\(gone) rows gone, \(request)")
            }
        }
    }

    /// Any row between the header and the hint gone, twice there, or
    /// changed is not the gate that was read.
    @Test func everyRowOfTheFrameCounts() throws {
        for (request, screen) in oneOfEach {
            let rows = PromptScreen.rows(screen)
            let start = AgyScreen.transcript.count
            #expect(answer(true, request, screen)?.rows == Array(rows[start...]))
            for index in start..<(rows.count - 1) {
                let row = rows[index]
                func check(_ other: [String], _ how: String) {
                    expectRefused(request, other.joined(separator: "\n"), "row \(index) \(how), \(request)")
                }
                // The refusals for good below the plain one may be fewer,
                // and a transcript may end in a gate's one-word header.
                if !row.hasPrefix("  6. ") {
                    var other = rows
                    other.remove(at: index)
                    check(other, "gone")
                }
                if index > start {
                    var other = rows
                    other.insert(row, at: index)
                    check(other, "twice")
                }
                // The hint past its first item and the labels nobody is
                // walked to are read only as far as they matter.
                if !row.contains(" · "), !row.contains(", and ") {
                    for changed in [row + "x", " " + row + "."] {
                        var other = rows
                        other[index] = changed
                        check(other, "changed")
                    }
                }
            }
        }
    }

    // MARK: - Requests no screen can show

    /// Each is drawn here exactly as the request has it, so only the
    /// request itself can be why nothing is pressed.
    @Test func aRequestAScreenCannotShowIsRefused() {
        let bad = [
            "", " ls", "ls ", "ls...", "ls\u{2026}", "ls\u{9}x", "ls\u{1B}[8m", "ls\u{7}", "ls\u{0}", "ls\u{7F}",
            "ls\u{85}", "ls\u{200B}", "ls\u{202E}x", "ls\u{2028}x", "ls\u{A0}x", "ls\u{3000}x", "ls\u{FEFF}",
            "ls\u{2066}x", "ls\u{FE0F}", "ls\u{E000}", "ls\nrm -rf /work", "ls\n", "ls\r", "ls\r\nrm -rf /work",
        ]
        for text in bad {
            let comment = Comment(rawValue: text.debugDescription)
            expectRefused(.command(text), AgyScreen.command(text), comment)
            expectRefused(.url(text), AgyScreen.page(text), comment)
            expectRefused(.fileRead(path: text), AgyScreen.file(["Read: " + text]), comment)
            expectRefused(.create(path: text, content: "x"),
                          AgyScreen.creation(text, AgyScreen.numbered(["x"])), comment)
            expectRefused(.question(text: text, options: ["Approve", "Deny"]),
                          AgyScreen.question([text], ["Approve", "Deny", "Write-in..."]), comment)
            // Leading space and a line break are ordinary in a file.
            if !["", " ls", "ls\n", "ls\nrm -rf /work"].contains(text) {
                let lines = text.components(separatedBy: "\n")
                expectRefused(.create(path: "/work/x", content: text),
                              AgyScreen.creation("/work/x", AgyScreen.numbered(lines)), comment)
            }
        }
        for text in ["echo caf\u{E9}", "echo cafe\u{301}", "echo '1. No, cancel'", "echo > 1.txt", "echo Command"] {
            expectKeys(.command(text), AgyScreen.command(text), approve: ["\n"], deny: walk("DOWN", 4))
        }
        // The same letters spelled with other scalars are another request.
        expectRefused(.command("echo caf\u{E9}"), AgyScreen.command("echo cafe\u{301}"))
    }

    /// The gate's own opening row twice on the screen: one of them is text
    /// the agent wrote, and the press could not tell which is agy's.
    @Test func aSecondOpeningRowIsRefused() {
        let cases: [(Request, String, String)] = [
            (touch, "Requesting permission for:", AgyScreen.command("touch /work/app/one")),
            (.fileRead(path: "/work/x"), "Read: ", AgyScreen.file(["Read: /work/x"])),
            (.url("https://example.com/page"), "Read URL", AgyScreen.page("https://example.com/page")),
            (.create(path: "/work/x", content: "a"), "Create file",
             AgyScreen.creation("/work/x", AgyScreen.numbered(["a"]))),
            (.question(text: "Go on?", options: ["Approve", "Deny"]), "Question 2/2: ",
             AgyScreen.question(["Go on?"], ["Approve", "Deny", "Write-in..."])),
        ]
        for (request, opening, screen) in cases {
            #expect(keys(true, request, screen) == ["\n"])
            expectRefused(request, "  \(opening)x\n" + screen, "\(opening)")
            #expect(keys(true, request, "so: \(opening)x\n" + screen) == ["\n"], "\(opening)")
        }
    }

    // MARK: - Hostile sizes

    /// Every screen here would take hours if a row were looked at once for
    /// each of the others.
    @Test func aHugeScreenOrRequestTakesNoLongerThanItsSize() {
        let gate = AgyScreen.command("touch /work/app/one"), hint = "\n  ↑/↓ Navigate"
        let hostile = [
            String(repeating: "> 1. x\n", count: 40_000) + hint,
            String(repeating: "\n", count: 200_000) + hint,
            "Run this command?\n" + String(repeating: "y\n", count: 100_000) + hint,
            String(repeating: AgyScreen.rule(60) + "\n", count: 1_500) + "\nRun this command?\n> 1. a\n  2. b\n" + hint,
            "z\nQuestion 1/1: x\n" + String(repeating: "y\n", count: 100_000) + "\n> 1. a\n  2. b\n" + hint,
        ]
        let long = String(repeating: "x\n", count: 1 << 20)
        let requests: [Request] = [
            .command(long), .create(path: "/work/x", content: long), .create(path: long, content: "x"),
            .fileRead(path: long), .url(long), .question(text: long, options: ["Approve", "Deny"]),
            .question(text: "Go on?", options: Array(repeating: "Approve", count: 200_000)), .other(long),
        ]
        let elapsed = ContinuousClock().measure {
            for (index, screen) in hostile.enumerated() {
                #expect(keys(true, touch, screen) == nil, "screen \(index)")
                #expect(!AgyPromptScreen.showsGate(screen), "screen \(index)")
            }
            for request in requests { #expect(keys(true, request, gate) == nil) }
            // One character of a hundred thousand marks is one column wide.
            let marks = "a" + String(repeating: "\u{301}", count: 100_000) + "\n"
            #expect(keys(true, touch, marks + gate) == ["\n"])
        }
        #expect(elapsed < .seconds(30), "took \(elapsed)")
        // Past what any terminal holds, the screen is not read at all.
        let past = String(repeating: "x\n", count: AgyPromptScreen.maxScreenBytes / 2) + gate
        expectRefused(touch, past)
        #expect(!AgyPromptScreen.showsGate(past))
        for empty in ["", "\n\n", "  "] {
            #expect(!AgyPromptScreen.showsGate(empty))
            expectRefused(touch, empty)
        }
    }
}
