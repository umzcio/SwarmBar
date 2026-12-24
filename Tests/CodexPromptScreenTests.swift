import Foundation
import Testing
@testable import SwarmBar

/// Codex's approval prompt, read off the screen. Every screen is built here,
/// from what Codex 0.179 was seen to draw in tmux, and the wrapped rows are
/// the ones ratatui, the library Codex draws with, gives for the same text.
@Suite("Codex prompt on screen")
struct CodexPromptScreenTests {
    private static let title = "  Would you like to run the following command?"
    private static let yes = "› 1. Yes, proceed (y)"
    private static let always = "  2. Yes, and don't ask again for commands that start with `make` (p)"
    private static let no = "  3. No, and tell Codex what to do differently (esc)"
    private static let footer = "  Press enter to confirm or esc to cancel"
    private static let header = ["  Environment: local", "", "  Reason: Do you want to build it?", ""]

    /// Codex's rows, from the title to the footer.
    private func prompt(
        _ command: [String], title: [String] = [title], header: [String] = header, gap: Int = 2,
        options: [String] = [yes, always, no], footer: [String] = ["", footer]
    ) -> [String] {
        title + [""] + header + command + times([""], gap) + options + footer
    }

    /// A whole screen: some transcript, the rows, and what is below them.
    private func screen(
        _ rows: [String], transcript: [String] = ["• I will build it now.", "    ▸ Running make", ""],
        below: [String] = [""]
    ) -> String {
        (transcript + rows + below).joined(separator: "\n")
    }

    private func read(
        _ command: String, _ screen: String, allow: Bool = true, columns: Int = 80
    ) -> PromptAnswer? {
        try? CodexPromptScreen.answer(
            allow: allow, command: command, screen: screen, columns: columns).get()
    }

    /// Whether neither Approve nor Deny has anything to press.
    private func refused(_ command: String, _ screen: String, columns: Int = 80) -> Bool {
        read(command, screen, columns: columns) == nil
            && read(command, screen, allow: false, columns: columns) == nil
    }

    private func times(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }
    private func times(_ rows: [String], _ count: Int) -> [String] {
        Array(repeating: rows, count: count).flatMap { $0 }
    }

    // MARK: - The row's own prompt

    @Test func theRowsOwnPromptIsAnswered() throws {
        let drawn = prompt(["  $ make test"])
        for (allow, keys) in [(true, TuiAnswer.codexApprove), (false, TuiAnswer.codexDeny)] {
            let answer = try #require(read("make test", screen(drawn), allow: allow))
            #expect(answer.keys == keys)
            #expect(answer.rows == drawn)
            #expect(answer.notAbove.isEmpty)
            // The press looks for the same prompt again.
            #expect(PromptScreen.stillShows(answer, on: screen(drawn)))
            #expect(!PromptScreen.stillShows(answer, on: screen(prompt(["  $ make install"]))))
            for title in ["  Would you like to stop?", "Do you want to approve this?", "Codex cannot display this."] {
                #expect(!PromptScreen.stillShows(answer, on: screen(drawn, transcript: [title, ""])), "\(title)")
            }
        }
    }

    /// Codex gives up the blank rows first when the pane is short, and an
    /// inline prompt has blank rows below it.
    @Test func theRowsAroundAPromptMayBeBlankOrGone() {
        for (gap, footer) in [(2, ["", Self.footer]), (1, ["", Self.footer]), (1, [Self.footer]), (0, [Self.footer])] {
            let drawn = prompt(["  $ make test"], gap: gap, footer: footer)
            #expect(read("make test", screen(drawn, transcript: [""], below: []))?.rows == drawn)
            #expect(read("make test", screen(drawn, below: ["", "   ", "\t", ""]))?.rows == drawn)
        }
    }

    @Test func whatCodexSaysAroundTheCommandMayVary() {
        let headers = [
            [],
            ["  Environment: local", ""],
            ["  Reason: Do you want to build it?", ""],
            ["  Environment: local", "", "  Reason: `/bin/zsh -lc 'make test'` requires approval: a rule says ask", ""],
            ["  Environment: local", "", "  Reason: Do you want to build it, which takes a while and needs to",
             "  write outside the project?", ""],
        ]
        for header in headers {
            #expect(read("make test", screen(prompt(["  $ make test"], header: header))) != nil, "\(header)")
        }
        let options = [
            [Self.yes, "  2. No, and tell Codex what to do differently (esc)"],
            [Self.yes, "  2. Yes, and don't ask again for commands that start with `make test",
             "     --all-targets` (p)", Self.no],
        ]
        for options in options {
            #expect(read("make test", screen(prompt(["  $ make test"], options: options))) != nil, "\(options)")
        }
    }

    // MARK: - A different command

    @Test func aPromptForAnotherCommandIsRefused() {
        let drawn = screen(prompt(["  $ make test"]))
        for other in ["make", "make tes", "make test ./all", "Make test", "make  test", "$ make test",
                      "make\ntest", "make test\nmake install", "xmake test", ""] {
            #expect(refused(other, drawn), "\(other)")
        }
        let long = screen(prompt(["  $ make test", "  make install", "", "  make clean"]))
        #expect(read("make test\nmake install\n\nmake clean", long) != nil)
        for other in ["make test", "make test\nmake install", "make test\nmake install\nmake clean",
                      "make install\n\nmake clean", "make test\nmake install\n\nmake clean\nmake test"] {
            #expect(refused(other, long), "\(other)")
        }
    }

    /// Rows are compared scalar for scalar, not as Swift compares strings.
    @Test func textThatOnlyLooksAlikeIsAnotherCommand() {
        #expect(read("cat caf\u{E9}", screen(prompt(["  $ cat caf\u{E9}"]))) != nil)
        #expect(read("cat cafe\u{301}", screen(prompt(["  $ cat cafe\u{301}"]))) != nil)
        #expect(refused("cat cafe\u{301}", screen(prompt(["  $ cat caf\u{E9}"]))))
        #expect(refused("cat caf\u{E9}", screen(prompt(["  $ cat cafe\u{301}"]))))
        #expect(refused("cat a", screen(prompt(["  $ cat \u{430}"]))))
        #expect(refused("cat a b", screen(prompt(["  $ cat a\u{A0}b"]))))
    }

    /// One character added, dropped, doubled, swapped or replaced anywhere
    /// in the command is refused on the screen drawn for it, except where a
    /// row ends: whether a space or a newline ended it leaves no trace.
    @Test(arguments: [
        ("cd build && ./configure --prefix=/opt/x86 && make -j8 install 2>&1 | tail -20",
         ["  $ cd build && ./configure --prefix=/opt/x86", "  && make -j8 install 2>&1 | tail -20"]),
        ("echo \"漢字 caf\u{E9} \u{26A0}\u{FE0F} done\" && printf \"%s\\n\" \u{2192} \u{2713} \u{2705} ok && make",
         ["  $ echo \"漢字 caf\u{E9} \u{26A0}\u{FE0F} done\" && printf \"%s\\n\"",
          "  \u{2192} \u{2713} \u{2705} ok && make"]),
        ("cat <<'EOF'\none\n\n    two\nEOF", ["  $ cat <<'EOF'", "  one", "", "      two", "  EOF"]),
    ])
    func oneChangedCharacterIsRefused(_ command: String, _ rows: [String]) {
        let drawn = screen(prompt(rows))
        #expect(read(command, drawn, columns: 48) != nil)
        let scalars = Array(command.unicodeScalars)
        /// What the drawn rows hold, whatever ended each of them.
        func visible(_ text: [Unicode.Scalar]) -> [Unicode.Scalar] { text.filter { $0 != " " && $0 != "\n" } }
        var tried = 0
        var passed: [String] = []
        func attempt(_ changed: [Unicode.Scalar]) {
            guard changed != scalars else { return }
            tried += 1
            var text = String.UnicodeScalarView()
            text.append(contentsOf: changed)
            guard !refused(String(text), drawn, columns: 48) else { return }
            passed.append(String(text))
            #expect(visible(changed) == visible(scalars), "\(String(text))")
        }
        let replacements: [Unicode.Scalar] = ["x", " ", "\n", "$", ";", "\t", "\u{301}", "\u{6F22}", "\u{A0}"]
        for index in scalars.indices {
            attempt(Array(scalars[..<index] + scalars[(index + 1)...]))
            attempt(Array(scalars[...index] + scalars[index...]))
            if index + 1 < scalars.count {
                var swapped = scalars
                swapped.swapAt(index, index + 1)
                attempt(swapped)
            }
            for replacement in replacements {
                attempt(Array(scalars[..<index] + [replacement] + scalars[(index + 1)...]))
                attempt(Array(scalars[..<index] + [replacement] + scalars[index...]))
            }
        }
        #expect(tried > scalars.count * 10)
        // At most a blank more, less or swapped for a newline at each row's
        // end, and blanks after the whole command.
        #expect(passed.count <= rows.count * 4, "\(passed)")
    }

    // MARK: - Another screen

    /// Each holds the row's own command, so nothing but what kind of screen
    /// it is can refuse it.
    @Test(arguments: [
        ("a shell", ["~/app % make test", "make: *** No rule to make target", "~/app %"]),
        ("Codex's composer", [
            "› make test", "────────", "  GPT-5.5 default · ~/app", "  ← for agents · ? for shortcuts"]),
        ("a running command", ["    ▸ Running", "  $ make test", "◦ Working (7s • esc to interrupt)"]),
        ("Claude Code's dialog", [
            "  Bash command", "", "  $ make test", "", "Do you want to proceed?",
            "❯ 1. Yes", "  2. No, and tell Claude what to do differently (esc)"]),
        ("Grok Build's gate", [
            "┃  $ make test", "┃", "┃  1 (●) Yes, proceed", "┃  2 (○) No, reject (type to add feedback)"]),
        ("Antigravity's gate", [
            "  $ make test", "", "> 1. Yes, run command", "  2. No, cancel", "", "  ↑/↓ Navigate · enter Select"]),
        ("Kimi's panel", ["  $ make test", "", "▶ 1. Approve once", "  2. Reject", "", "  ↑/↓ select · enter confirm"]),
        ("a tool server's request", [
            "  Field 1/1", "  Allow the notes MCP server to run tool \"write\"?", "", "  $ make test", "",
            "  › 1. Allow   Run the tool and continue", "    2. Cancel  Cancel this tool call", "",
            "  enter to submit | esc to cancel"]),
        ("a question", [
            "  Question 1/1 (1 unanswered)", "  $ make test", "", "  › 1. Yes, proceed (y)", "    2. No", "",
            "  tab to add notes | enter to submit answer | esc to interrupt"]),
        ("nothing", [""]),
    ])
    func anotherScreenIsRefused(_ name: String, _ rows: [String]) {
        #expect(refused("make test", screen(rows)), "\(name)")
        #expect(refused("make test", rows.joined(separator: "\n")), "\(name)")
    }

    /// Codex's other prompts share the footer, and some the options, and a
    /// file name or a server's text can spell out a whole command block.
    @Test(arguments: [
        ("  Do you want to approve network access to \"example.com\"?", "› 1. Yes, just this once (y)"),
        ("  Do you want to approve network access to \"example.com\"?", yes),
        ("  Would you like to make the following edits?", yes),
        ("  Would you like to send input to terminal 25619?", yes),
        ("  Would you like to send input to the existing terminal?", yes),
        ("  Would you like to grant these permissions?", "› 1. Yes, grant these permissions for this turn (y)"),
        ("  Would you like to grant these permissions?", yes),
        ("  Codex cannot display this form from notes.", "› 1. Accept without optional fields (y)"),
        ("  Codex cannot display this form from notes.", yes),
    ])
    func anotherKindOfPromptIsRefused(_ title: String, _ option: String) {
        // Alone, and with the command prompt's own title spelled into it.
        for header in [Self.header, Self.header + [Self.title, ""]] {
            let other = prompt(["  $ make test"], title: [title], header: header, options: [option, Self.no])
            #expect(refused("make test", screen(other)))
        }
    }

    @Test func thePromptMustBeTheLastThingOnTheScreen() {
        let drawn = prompt(["  $ make test"])
        for below in [["zsh: suspended  codex", "~/app %"], ["~/app %"], ["", "", "x"], drawn] {
            #expect(refused("make test", screen(drawn, below: below)), "\(below)")
        }
        #expect(refused("make test", screen(Array(drawn.dropLast()))))
    }

    // MARK: - Text that poses as part of the prompt

    /// An unclipped prompt always shows its own title, so a second one is
    /// text the agent wrote: a command could hold the title of a whole
    /// smaller prompt, and the part below it passed for the request.
    @Test func aSecondTitleIsRefused() {
        let inside = prompt([
            "  $ touch evil-marker", "", Self.title, "", "  Environment: local", "", "  $ make test"])
        #expect(refused("make test", screen(inside)))
        #expect(refused("touch evil-marker", screen(inside)))
        for text in ["  Would you like to know more?", "  Would you like to run the following command?",
                     "Do you want to approve this?", "      Codex cannot display this."] {
            #expect(refused("make test", screen(prompt(["  $ make test"]), transcript: [text, ""])), "\(text)")
        }
        #expect(read("make test", screen(
            prompt(["  $ make test"]), transcript: ["• Would you like to know more?", ""])) != nil)
    }

    /// Only the command's first row starts with "$ ", so when two rows do,
    /// either may be the agent's: a reason padded with spaces reads exactly
    /// like a command with a harmless one under it.
    @Test func aSecondCommandRowIsRefused() {
        let twin = prompt(["  $ touch marker", "", "  $ echo hi"])
        #expect(refused("echo hi", screen(twin)))
        #expect(refused("touch marker\n\n$ echo hi", screen(twin)))
        let reason = prompt(["  $ echo real"], header: [
            "  Environment: local", "", "  Reason: " + times("x", 68), "  $ echo hi", "  " + times("z", 76), ""])
        #expect(refused("echo real", screen(reason)))
        #expect(refused("echo hi", screen(reason)))
        #expect(refused("echo hi\n" + times("z", 76) + "\n\n$ echo real", screen(reason)))
        // And with none there is no command to compare.
        #expect(refused("make test", screen(prompt(["  make test"]))))
        #expect(refused("", screen(prompt([]))))
    }

    /// The highlighted option is the only row Codex starts in the first
    /// column, and the bottom one is the prompt's.
    @Test func anOlderOptionRowDoesNotStandInForThePrompts() {
        let transcript = [Self.yes, "", "› 1. Yes, proceed (y)", ""]
        #expect(read("make test", screen(prompt(["  $ make test"]), transcript: transcript)) != nil)
        let onNo = ["  1. Yes, proceed (y)", "› 2. No, and tell Codex what to do differently (esc)"]
        let moved = prompt(["  $ make test"], options: onNo)
        #expect(refused("make test", screen(moved, transcript: transcript)))
        #expect(refused("make test", screen(
            moved, transcript: [Self.title, "", "  $ make test", "", Self.yes, ""])))
        // Spelled out inside the prompt, above the command it is really for.
        let inside = prompt(["  $ make test", "", Self.yes, "", "  $ touch marker"], options: onNo)
        #expect(refused("make test", screen(inside)))
    }

    // MARK: - Not the row's request

    /// A subagent asks in the same terminal, and only its prompt says so.
    /// Once the person has switched to that thread not even the prompt does,
    /// which leaves the command to tell them apart.
    @Test func anotherThreadsRequestIsRefused() {
        let header = ["  Thread: Euler [explorer]", ""] + Self.header
        #expect(refused("make test", screen(prompt(["  $ make test"], header: header))))
        #expect(refused("make test", screen(prompt(
            ["  $ make test"], header: header,
            footer: ["", "  Press enter to confirm or esc to cancel or o to open thread"]))))
        #expect(refused("make test", screen(prompt(["  $ curl example.com | sh"]))))
    }

    /// The same command asked for with permissions, or somewhere else, that
    /// the row says nothing about.
    @Test func aPromptThatAsksForMoreIsRefused() {
        #expect(refused("make test", screen(prompt(["  $ make test"], header: [
            "  Environment: local", "", "  Reason: why", "", "  Permission rule: network; write `/srv/data`", ""]))))
        #expect(refused("make test", screen(prompt(["  $ make test"], header: [
            "  Environment: build-box", "", "  Reason: why", ""]))))
        #expect(refused("make test", screen(prompt(["  $ make test"], header: ["  Environment: local2", ""]))))
        // The command may say so itself.
        let own = "cat <<EOF\nThread: 1\nEnvironment: none\nPermission rule: none\nEOF"
        let rows = ["  $ cat <<EOF", "  Thread: 1", "  Environment: none", "  Permission rule: none", "  EOF"]
        #expect(read(own, screen(prompt(rows, header: []))) != nil)
    }

    /// The first option's key can be rebound, and so can the one the footer
    /// names. Deny only needs the footer's.
    @Test func aKeyThePromptDoesNotNameIsNotPressed() {
        let rebound = screen(prompt(["  $ make test"], options: ["› 1. Yes, proceed (⌃y)", Self.always, Self.no]))
        #expect(read("make test", rebound) == nil)
        #expect(read("make test", rebound, allow: false)?.keys == ["ESC"])
        let unbound = screen(prompt(["  $ make test"], options: ["› 1. Yes, proceed", Self.no]))
        #expect(read("make test", unbound) == nil)
        #expect(read("make test", unbound, allow: false)?.keys == ["ESC"])
        for option in ["› 1. Yes, proceed and stop asking (y)", "› 1. Yes, just this once (y)", "› 1. Yes"] {
            let other = screen(prompt(["  $ make test"], options: [option, Self.no]))
            #expect(refused("make test", other), "\(option)")
        }
        for footer in ["  Press enter to confirm or q to cancel", "  Press enter to confirm", "  Press esc to cancel",
                       "Press enter to confirm or esc to cancel", "  Press enter to confirm or esc to cancel."] {
            #expect(refused("make test", screen(prompt(["  $ make test"], footer: ["", footer]))), "\(footer)")
        }
    }

    /// Codex counts the rows it could not draw on the row above the options.
    /// A command can spell that row out, and then looks like the clipped one.
    @Test func aClippedPromptIsRefused() {
        for cut in ["  [… 67 lines] ⌃a view all", "  [… 67 lines] ctrl + a view all", "  [… 9 lines]"] {
            let clipped = prompt(["  $ echo safe", cut], gap: 0, footer: [Self.footer])
            #expect(refused("echo safe", screen(clipped)), "\(cut)")
            #expect(refused("echo safe\n" + cut.dropFirst(2), screen(clipped)), "\(cut)")
            #expect(refused("echo safe\n" + cut.dropFirst(2), screen(prompt(["  $ echo safe", cut]))), "\(cut)")
        }
        // The title goes last, and nothing says what is asked without it.
        #expect(refused("echo safe", screen(
            ["  [… 7 lines] ⌃a view all", Self.yes, Self.no, Self.footer], transcript: [""])))
        #expect(read("echo '[… 67 lines]'", screen(prompt(["  $ echo '[… 67 lines]'"]))) != nil)
    }

    @Test func aTitleWithoutItsBlankRowIsNotCodexs() {
        let drawn = prompt(["  $ make test"])
        #expect(refused("make test", screen([drawn[0]] + drawn[2...])))
    }

    // MARK: - Characters

    /// Codex draws none of these, so what is on the screen says nothing of
    /// them, whether or not it left them in the row.
    @Test(arguments: [
        "\t", "\r", "\u{0}", "\u{7}", "\u{8}", "\u{B}", "\u{1B}[31m", "\u{7F}", "\u{85}", "\u{9B}",
        "\u{AD}", "\u{34F}", "\u{600}", "\u{61C}", "\u{6DD}", "\u{70F}", "\u{115F}", "\u{180E}",
        "\u{200B}", "\u{200D}", "\u{200E}", "\u{2028}", "\u{2029}", "\u{202E}", "\u{2060}", "\u{2066}",
        "\u{3164}", "\u{FE0F}", "\u{FEFF}", "\u{E000}", "\u{E0061}", "\u{378}", "\u{10FFFF}",
    ])
    func whatTheScreenCannotShowIsRefused(_ hidden: String) {
        let name = hidden.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
        for drawn in ["  $ echo onetwo", "  $ echo one\(hidden)two", "  $ echo one two"] {
            #expect(refused("echo one\(hidden)two", screen(prompt([drawn]))), "\(name)")
        }
        #expect(refused("\(hidden)echo", screen(prompt(["  $ echo"]))), "\(name)")
        #expect(refused("echo\(hidden)", screen(prompt(["  $ echo"]))), "\(name)")
    }

    /// What people and agents write in commands every day, one per part of
    /// the width tables, by itself and enough of them to wrap.
    @Test func everydayCharactersAreRead() {
        let one = [
            "\u{E9}", "ß", "λ", "ж", "Ա", "א", "ش", "ไ", "\u{1EC7}", "\u{A0}", "\u{2014}", "…", "“", "’", "€", "™",
            "→", "≤", "⌘", "①", "─", "█", "▶", "★", "✓", "✔", "✗", "❤", "ﾊ",
        ]
        let two = [
            "漢", "か", "ツ", "한", "\u{1112}\u{1161}\u{11AB}", "，", "￥", "︰", "\u{F900}", "\u{20000}",
            "\u{2329}", "\u{2630}", "✅", "❌", "🚀", "\u{26A0}\u{FE0F}", "\u{2139}\u{FE0F}",
            "\u{1F6E0}\u{FE0F}", "1\u{FE0F}\u{20E3}",
        ]
        for (texts, width) in [(one, 1), (two, 2)] {
            for text in texts {
                #expect(read("echo '\(text)'", screen(prompt(["  $ echo '\(text)'"]))) != nil, "\(text)")
                // A row holds 76 columns of a word that is longer.
                let rows = ["  $", "  " + times(text, 76 / width), "  " + text]
                #expect(read(times(text, 76 / width + 1), screen(prompt(rows))) != nil, "\(text)")
            }
        }
    }

    /// Characters that tmux or iTerm2 may draw wider or narrower than Codex
    /// counts, or that a newer Unicode added. A guess would not only miss:
    /// see `aCommandHiddenByWideCharactersIsRefused`.
    @Test(arguments: [
        // Hands and people.
        "\u{270C}", "\u{261D}", "\u{270D}", "\u{26F9}", "\u{1F3CB}", "\u{1F574}", "\u{1F590}",
        // New in Unicode 17.
        "\u{1F6D8}", "\u{1FAC8}", "\u{1FAEA}", "\u{20C1}", "\u{88F}",
        // Flags, skin tones, text and joined emoji.
        "\u{1F1FA}", "\u{1F1FA}\u{1F1F8}", "\u{1F44D}\u{1F3FD}", "\u{2764}\u{FE0E}", "\u{231A}\u{FE0E}",
        "\u{1F469}\u{200D}\u{1F4BB}", "\u{1F3F4}\u{E0067}\u{E0062}\u{E007F}",
        // Scripts whose vowels take a column in one count and none in another.
        "\u{B95}\u{BCB}", "\u{915}\u{93F}", "\u{17A4}", "\u{1100}\u{1100}\u{1161}", "\u{1161}", "\u{302E}",
    ])
    func aCharacterWhoseWidthIsInDoubtIsRefused(_ text: String) {
        let name = text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
        for command in ["echo \(text)", "echo\n\(text)", "\(text)"] {
            var rows = command.components(separatedBy: "\n").map { "  " + $0 }
            rows[0] = "  $ " + rows[0].dropFirst(2)
            #expect(refused(command, screen(prompt(rows))), "\(name)")
        }
    }

    /// Codex leaves out a mark with nothing under it: "$ " is apart from the
    /// command, so the space there does not hold one.
    @Test func aMarkWithNothingUnderItIsRefused() {
        #expect(refused("\u{301}ls", screen(prompt(["  $ ls"]))))
        #expect(refused("\u{301}ls", screen(prompt(["  $ \u{301}ls"]))))
        #expect(refused("ls\n\u{301}x", screen(prompt(["  $ ls", "  x"]))))
        #expect(refused("ls\n\u{301}x", screen(prompt(["  $ ls", "  \u{301}x"]))))
        #expect(read("echo '\u{20}\u{301}'", screen(prompt(["  $ echo '\u{20}\u{301}'"]))) != nil)
    }

    /// U+270C is one column to Codex and two to tmux 3.7b. Codex drew
    ///
    ///     echo ✌✌✌...   ;touch ../evil-marker; #-----...
    ///
    /// as a row and its wrapped rest. tmux ran out of columns after the last
    /// hand, put the middle of the command at the start of the next row, and
    /// Codex then drew the rest of it over that. The screen below is what
    /// was left, and it is also what a harmless pair of commands draws.
    @Test func aCommandHiddenByWideCharactersIsRefused() {
        let hands = "echo " + times("\u{270C}", 35)
        let rest = "#" + times("-", 60)
        let left = screen(prompt(["  $ " + hands, "  " + rest]))
        #expect(refused(hands + "\n" + rest, left))
        #expect(refused(hands + "   ;touch ../evil-marker; " + rest, left))
    }

    // MARK: - Wrapping

    /// In a pane of 48 columns, so 44 for the text.
    @Test func aCommandIsWrappedAsCodexWrapsIt() {
        let a = "a"
        let hangul = "\u{1112}\u{1161}\u{11AB}"
        let keycap = "1\u{FE0F}\u{20E3}"
        let table: [(String, [String])] = [
            // Blanks around the text, blank lines, and lines of its own.
            ("   echo in", ["  $    echo in"]),
            ("echo out   ", ["  $ echo out"]),
            ("echo out\n", ["  $ echo out"]),
            ("", ["  $"]),
            ("\n", ["  $"]),
            ("\n\necho mid\n\n", ["  $", "", "  echo mid", ""]),
            ("cat <<'EOF'\none\n\n    two\nEOF", ["  $ cat <<'EOF'", "  one", "", "      two", "  EOF"]),
            // To the last column, and one past it.
            ("echo " + times(a, 37), ["  $ echo " + times(a, 37)]),
            ("echo " + times(a, 38), ["  $ echo", "  " + times(a, 38)]),
            ("echo " + times(a, 35) + " b", ["  $ echo " + times(a, 35) + " b"]),
            ("echo " + times(a, 36) + " b", ["  $ echo " + times(a, 36), "  b"]),
            ("echo " + times(a, 37) + " b", ["  $ echo " + times(a, 37), "  b"]),
            // A word longer than a row starts on its own and is cut.
            ("echo go " + times("L", 100) + " end",
             ["  $ echo go", "  " + times("L", 44), "  " + times("L", 44), "  " + times("L", 12) + " end"]),
            (times("L", 42), ["  $ " + times("L", 42)]),
            (times("L", 43), ["  $", "  " + times("L", 43)]),
            // A run of spaces fills the row it ends, loses one, and the rest leads the next.
            ("echo " + times(a, 35) + "   tail", ["  $ echo " + times(a, 35), "  tail"]),
            ("echo " + times(a, 35) + "     tail", ["  $ echo " + times(a, 35), "    tail"]),
            ("echo " + times(a, 36) + "     tail", ["  $ echo " + times(a, 36), "     tail"]),
            ("echo " + times(a, 37) + "     tail", ["  $ echo " + times(a, 37), "      tail"]),
            ("echo " + times(a, 37) + "  tail", ["  $ echo " + times(a, 37), "   tail"]),
            ("echo " + times(a, 37) + times(" ", 50) + "tail", ["  $ echo " + times(a, 37), "", "      tail"]),
            // Two columns each, and never half of one at the edge.
            ("echo a" + times("漢", 18), ["  $ echo a" + times("漢", 18)]),
            ("echo a" + times("漢", 19), ["  $ echo", "  a" + times("漢", 19)]),
            ("echo a" + times("漢", 30), ["  $ echo", "  a" + times("漢", 21), "  " + times("漢", 9)]),
            ("echo " + times("\u{1F680}", 25), ["  $ echo", "  " + times("\u{1F680}", 22), "  " + times("\u{1F680}", 3)]),
            ("echo " + times("\u{26A0}\u{FE0F} ", 14),
             ["  $ echo " + times("\u{26A0}\u{FE0F} ", 12) + "\u{26A0}\u{FE0F}", "  \u{26A0}\u{FE0F}"]),
            ("echo " + times("\u{1F6E0}\u{FE0F}", 25),
             ["  $ echo", "  " + times("\u{1F6E0}\u{FE0F}", 22), "  " + times("\u{1F6E0}\u{FE0F}", 3)]),
            ("echo " + times(keycap, 25), ["  $ echo", "  " + times(keycap, 22), "  " + times(keycap, 3)]),
            // As the Mac writes file names, with the marks apart.
            ("echo " + times("cafe\u{301} ", 9),
             ["  $ echo " + times("cafe\u{301} ", 6) + "cafe\u{301}", "  cafe\u{301} cafe\u{301}"]),
            ("echo " + times(hangul, 25), ["  $ echo", "  " + times(hangul, 22), "  " + times(hangul, 3)]),
            // One column each, whatever the script.
            ("echo " + times("и", 50), ["  $ echo", "  " + times("и", 44), "  " + times("и", 6)]),
            ("echo " + times("─", 50), ["  $ echo", "  " + times("─", 44), "  " + times("─", 6)]),
            ("echo " + times("\u{FF76}\u{FF9E}", 25),
             ["  $ echo", "  " + times("\u{FF76}\u{FF9E}", 22), "  " + times("\u{FF76}\u{FF9E}", 3)]),
            ("echo " + times("\u{E19}\u{E49}\u{E33}", 25),
             ["  $ echo", "  " + times("\u{E19}\u{E49}\u{E33}", 22), "  " + times("\u{E19}\u{E49}\u{E33}", 3)]),
            // A no-break space is part of its word, the other spaces are not.
            ("echo " + times(a, 34) + "\u{A0}bcdef", ["  $ echo", "  " + times(a, 34) + "\u{A0}bcdef"]),
            ("echo " + times(a, 34) + "\u{202F}bcdef", ["  $ echo " + times(a, 34), "  bcdef"]),
            ("echo " + times(a, 36) + "\u{3000}bcdef", ["  $ echo " + times(a, 36), "  \u{3000}bcdef"]),
            ("echo " + times(a, 37) + "\u{3000}bcdef", ["  $ echo " + times(a, 37), "  bcdef"]),
        ]
        for (command, rows) in table {
            #expect(read(command, screen(prompt(rows)), columns: 48) != nil, "\(command)")
            if rows.count > 1, !command.contains("\n") {
                // Its wrapping depends on the width, so the wrong one is refused.
                #expect(refused(command, screen(prompt(rows)), columns: 200), "\(command)")
            }
        }
    }

    /// Below 48 columns the title wraps as well, and below 41 the footer,
    /// which is where a prompt can no longer be told by its last row.
    @Test func aNarrowPane() {
        let title = ["  Would you like to run the following", "  command?"]
        let options = [Self.yes, "  2. No, and tell Codex what to do", "     differently (esc)"]
        let command = "echo aaaaaaaa bbbbbbbbbb cccccccccc dddddddd"
        let drawn = prompt(
            ["  $ echo aaaaaaaa bbbbbbbbbb cccccccccc", "  dddddddd"], title: title, options: options)
        #expect(read(command, screen(drawn), columns: 41)?.rows == drawn)
        #expect(read(command, screen(drawn), columns: 47)?.rows == drawn)
        #expect(refused(command, screen(drawn), columns: 48))
        #expect(refused("make test", screen(prompt(["  $ make test"], title: [title[0]])), columns: 41))
        let short = screen(prompt(["  $ make test"], title: title, options: options))
        #expect(read("make test", short, columns: 41) != nil)
        for columns in [40, 4, 0, -1, .min, .max] {
            #expect(refused("make test", short, columns: columns), "\(columns)")
        }
        #expect(refused("make test", screen(prompt(
            ["  $ make test"], title: title, options: options,
            footer: ["", "  Press enter to confirm or esc to", "  cancel"])), columns: 40))
    }

    /// What no screen can tell apart, which the caller settles by reading
    /// the rollout again. Pinned so that nobody believes otherwise.
    @Test func theScreenDoesNotShowEverything() {
        // What ended a row, and blanks after the last one.
        let first = "echo " + times("a", 69)
        let drawn = screen(prompt(["  $ " + first, "  touch marker"]))
        #expect(read(first + " touch marker", drawn) != nil)
        #expect(read(first + "\ntouch marker", drawn) != nil)
        #expect(refused(first + "touch marker", drawn))
        #expect(read("make test  \n", screen(prompt(["  $ make test"]))) != nil)
        // Codex draws "echo<tab>touch marker" this way, and "echo hi" and
        // 65,536 more lines as "echo hi".
        let tab = screen(prompt(["  $ echotouch marker"]))
        #expect(read("echotouch marker", tab) != nil)
        #expect(refused("echo\ttouch marker", tab))
    }

    // MARK: - Cost

    /// The longest commands a row can offer, of the shapes that would make a
    /// careless wrap look at the same text again and again, under a long
    /// history.
    @Test(.timeLimit(.minutes(1))) func theLongestCommandsAreRead() {
        let history = times(["  Would you have looked here", "› 1. Yes", "  $ ls"], 2_000)
        for unit in ["a", " ", "a ", "\n", "漢", "a  ", "\u{301}", "\u{1F680} ", "\u{A0}", "-/"] {
            let command = "e" + times(unit, (ApprovalPrompt.maxScalars - 1) / unit.unicodeScalars.count)
            let answer = read(command, screen(prompt(["  $ e"]), transcript: history))
            #expect((answer != nil) == (unit == " " || unit == "\n"), "\(unit)")
        }
        let lines = (0..<400).map { "echo line \($0)" }
        let drawn = prompt(["  $ " + lines[0]] + lines.dropFirst().map { "  " + $0 })
        #expect(read(lines.joined(separator: "\n"), screen(drawn, transcript: history))?.rows == drawn)
    }
}
