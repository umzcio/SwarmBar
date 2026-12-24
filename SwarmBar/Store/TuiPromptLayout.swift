import Foundation

/// Reads a Kimi or BearCode permission selector off the terminal's visible
/// text so an answer targets a labeled option instead of a guessed position.
///
/// Blind navigation is not safe here: Kimi's selector wraps around, so a
/// clamp of eight DOWNs on a four-item list lands back on "Approve once"
/// (it approved a command that was denied from SwarmBar). Blind digits
/// are not safe either, since layouts differ between shell and edit
/// prompts. Reading the options makes the digit verified rather than
/// assumed: find the numbered lines, match the intent by label, send that
/// number. Where the cursor is makes no difference to that, so it is not
/// told.
///
/// The prompts of Codex, Grok Build and Antigravity have readers of their
/// own, which hold the whole prompt to its request (PromptScreen).
enum TuiPromptLayout {
    struct Option: Equatable {
        var number: Int
        var label: String
    }

    /// Characters a TUI draws to the left of the highlighted row.
    nonisolated static let cursorMarkers = CharacterSet(charactersIn: "▶►>❯›➜")

    /// The numbered options of the selector block nearest the bottom of the
    /// screen. A block is a run of ascending "N. Label" lines separated only
    /// by blank lines: agent prose often contains numbered lists, and pressing
    /// a digit chosen from one of those would answer a selector nobody read.
    ///
    /// Nothing option-shaped may follow a radio option that opens with
    /// "Never". Grok 1.0 draws the command inside its last option,
    /// "Never allow: <command>", so any option line below it is the
    /// command's own text, shaped like options to forge a selector (a new
    /// block that wins by being lower, or a fifth option that extends the
    /// real four). The screen is then not read as a selector at all.
    nonisolated static func options(in screen: String) -> [Option] {
        var blocks: [[Option]] = []
        var current: [Option] = []
        var belowRadioNever = false
        var forged = false

        func endBlock() {
            if current.count >= 2 { blocks.append(current) }
            current = []
        }

        for raw in screen.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
                // Box edges: light, Grok 1.0's heavy, and a left eighth block.
                .trimmingCharacters(in: CharacterSet(charactersIn: "▶►>❯›➜ \u{2502}\u{2503}\u{258F}"))
                .trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }          // blank lines do not break a block
            let number: Int, label: String
            var isRadio = false
            if let radio = radioOption(line) {
                (number, label) = (radio.number, radio.label)
                isRadio = true
            } else if let dot = line.firstIndex(of: "."),
                      let digit = Int(line[line.startIndex..<dot]),
                      (1...9).contains(digit) {
                number = digit
                label = line[line.index(after: dot)...].trimmingCharacters(in: .whitespaces)
            } else {
                endBlock(); continue              // prose ends the block
            }
            guard !label.isEmpty else { endBlock(); continue }
            if belowRadioNever { forged = true }
            if isRadio, firstWord(label) == "never" { belowRadioNever = true }
            if number == 1 { endBlock() }
            if number == current.count + 1 {
                current.append(Option(number: number, label: label))
            } else {
                endBlock()
            }
        }
        endBlock()
        return forged ? [] : blocks.last ?? []
    }

    /// Grok 1.0 draws "2 (●) Yes, proceed": the number, a radio button,
    /// the label, and on question prompts a description after a wide gap.
    /// The filled button, not a marker in front, is the cursor. The label
    /// stops at the gap, so it names the option and nothing more.
    nonisolated static func radioOption(_ line: String) -> (number: Int, label: String, marked: Bool)? {
        guard let first = line.first, let number = first.wholeNumberValue, (1...9).contains(number)
        else { return nil }
        let afterNumber = line.dropFirst()
        guard afterNumber.first == " " else { return nil }
        let button = afterNumber.drop { $0 == " " }
        let marked: Bool
        if button.hasPrefix("(●)") { marked = true }
        else if button.hasPrefix("(○)") { marked = false }
        else { return nil }
        let rest = button.dropFirst(3)
        guard rest.first == " " else { return nil }
        let label = rest.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: "  ").first ?? ""
        return label.isEmpty ? nil : (number, label, marked)
    }

    /// The label's first word, lowercased: "no" for "No, reject", "never"
    /// for "Never allow: <command>".
    private nonisolated static func firstWord(_ label: String) -> String? {
        label.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "," || $0 == ":" })
            .first.map(String.init)
    }

    /// The option number that approves this one call, preferring the
    /// once-only choice over any always/session-wide variant. A label
    /// that opens with "no" or "never" is never an approve, whatever the
    /// command quoted after it says.
    nonisolated static func approveOnce(in screen: String) -> Int? {
        let options = options(in: screen)
        let approvals = options.filter { option in
            let label = option.label.lowercased()
            let first = firstWord(option.label)
            return (label.contains("approve") || label.contains("yes") || label.contains("allow"))
                && first != "no" && first != "never"
                && !label.contains("don't ask")
                && !label.contains("always")
                && !label.contains("session")
        }
        return approvals.first?.number
    }

    /// The option number that rejects the call, preferring a plain reject
    /// over one that opens a feedback field. Grok's "Never allow: <command>"
    /// is not a reject: it also saves a rule against the command for good.
    nonisolated static func reject(in screen: String) -> Int? {
        let options = options(in: screen)
        let rejections = options.filter { option in
            let label = option.label.lowercased()
            let first = firstWord(option.label)
            if first == "never" { return false }
            if label.contains("reject") || label.contains("deny") { return true }
            // "No", "No, ...", "No thanks" are rejections; "Note:", "Not now",
            // and "No changes needed" are not selector rejections.
            return first == "no"
        }
        let plain = rejections.first { !$0.label.lowercased().contains("feedback") }
        return (plain ?? rejections.first)?.number
    }

    /// `approveOnce`, but carrying the label so the caller can verify it is
    /// still on screen at that number before pressing.
    nonisolated static func approveOnceOption(in screen: String) -> Option? {
        approveOnce(in: screen).flatMap { number in
            options(in: screen).first { $0.number == number }
        }
    }

    /// `reject`, but carrying the label so the caller can verify it is
    /// still on screen at that number before pressing.
    nonisolated static func rejectOption(in screen: String) -> Option? {
        reject(in: screen).flatMap { number in
            options(in: screen).first { $0.number == number }
        }
    }
}
