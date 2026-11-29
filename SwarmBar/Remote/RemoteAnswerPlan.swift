import Foundation

/// What to press in a remote session's tmux pane, and what must still be
/// on its screen when the helper presses it. The helper re-reads the pane
/// immediately before sending and sends nothing if any `expect` string is
/// missing, any `expectOnce` string is not there exactly once, or any
/// `expectOption` is not what the bottom-most line drawn as that option
/// carries, which is the remote form of the local path's one-script read
/// and press.
struct RemoteKeyCommand: Equatable, Sendable {
    var keys: [String]
    var expect: [String]
    var expectOnce: [String] = []
    /// Each option's label, confirmed AT its number: on the bottom-most
    /// line that opens "N." once cursor markers and box edges are trimmed,
    /// exactly and with case, as TerminalFocuser.optionLineHandlers reads
    /// it on this Mac.
    var expectOption: [TuiPromptLayout.Option] = []
    /// For Grok: the events.jsonl the row's request was read from, and how
    /// much of it was read (GrokAnswerCheck.remoteBinding).
    var events: RemoteEventsAnchor?
    /// For the Kimi family: the prompt's panel, header to key hint, as
    /// KimiAnswerCheck read it off the capture, one right-trimmed line
    /// each. The helper presses only while it is still the last copy on the
    /// pane with nothing below that reads as an option, as the local digit
    /// script's blockStillAtBottom checks it.
    var kimiBlock: [String]?

    /// The request's `expect` list: each `expect` string as itself, each
    /// `expectOnce` one as {"once": text}, each `expectOption` as
    /// {"option": {"number", "label"}}, `events` as {"grok_events":
    /// {"path", "size"}}, and `kimiBlock` as {"kimi_block": {"lines"}}. A
    /// helper from before a form requires every item to be one it knows and
    /// answers "bad keys", so a mixed install presses nothing rather than
    /// checking less.
    var expectJSON: JSONValue {
        .array(expect.map(JSONValue.string)
            + expectOnce.map { .object(["once": .string($0)]) }
            + expectOption.map { .object(["option": .object([
                "number": .int($0.number), "label": .string($0.label),
            ])]) }
            + (events.map { [.object(["grok_events": .object([
                "path": .string($0.path), "size": .int($0.size),
            ])])] } ?? [])
            + (kimiBlock.map { [.object(["kimi_block": .object([
                "lines": .array($0.map(JSONValue.string)),
            ])])] } ?? []))
    }
}

/// A Grok session's events.jsonl on its host and the size it had when the
/// Mac read the pending request from it. The helper presses only while
/// nothing written past `size` records a permission prompt opening or
/// closing, or a phase change: Grok writes those as a prompt is answered
/// and as the next one opens, so a prompt answered at the terminal since
/// the row was drawn, or another gated in its place, leaves its mark there
/// even when the selector reads the same.
struct RemoteEventsAnchor: Equatable, Sendable {
    var path: String
    var size: Int
}

/// Turns the route `ApprovalRouter` chose into a key command, from a screen
/// the helper captured. Pure, so the one table that decides which keys land
/// in somebody's live session on a server is assertable without one.
///
/// Every rule here is the local path's, unchanged: the same router, the same
/// selector reader, the same fixed sequences and the same strings
/// re-confirmed before pressing. A remote session gets no answer the local
/// one would not, so nothing settled by a live round is re-derived.
enum RemoteAnswerPlan {
    /// Nil whenever nothing can be pressed safely, which leaves the row as
    /// it is rather than guessing at a prompt nobody read.
    ///
    /// `kimi` is what a numbered selector's digit is bound to: the prompt
    /// the row showed and the one request its session's hooks say is
    /// waiting (KimiRequests.answerable). Without it no digit is pressed.
    static func command(
        route: ApprovalRoute, screen: String?,
        choose: (String) -> TuiPromptLayout.Option?,
        tool: AgentTool? = nil,
        kimi: (shown: ApprovalPrompt, request: KimiRequestLedger.Request?)? = nil
    ) -> RemoteKeyCommand? {
        switch route {
        case .keys(let keys):
            // Fixed sequences are positional or hotkeys, verified live as
            // they are and sent unconfirmed exactly as the local path sends
            // them to a tty.
            return RemoteKeyCommand(keys: keys, expect: [])

        case .numberedSelector:
            // The digit is read off the screen, never assumed, and the helper
            // re-confirms the label is still AT that digit, on the line the
            // selector draws for it: between the capture and the press the
            // prompt can be answered at the terminal and redrawn, with
            // "Reject" still showing at another number, and "N. Label" as
            // a bare substring was satisfied by the agent's prose or a
            // command echo quoting it, or by a longer label that opens
            // with it.
            //
            // Every Kimi prompt carries the same options, so the label says
            // nothing about which request is drawn: two gated calls in one
            // message leave the pane drawing one while the row shows the
            // other. The capture must show the row's own request as the
            // panel at its bottom (KimiAnswerCheck), and the helper finds
            // that panel again, last on the pane, in the read that presses.
            guard let screen, let option = choose(screen), let kimi,
                  let block = KimiAnswerCheck.promptBlock(
                    shown: kimi.shown, screen: screen, request: kimi.request)
            else { return nil }
            return RemoteKeyCommand(
                keys: ["\(option.number)"], expect: [], expectOption: [option],
                kimiBlock: block.components(separatedBy: "\n"))

        case .navigateSelector:
            // Walked by label from the marked line, only ever the distance
            // within the list, so a wrapping selector cannot come into it.
            // The marked line is confirmed as well as the label, since the
            // label is on screen wherever the cursor happens to be, and it
            // must be there exactly once, as in
            // TerminalFocuser.answerByNavigation: the Mac's read refused two
            // marked lines, but the pane can change before the press. So is
            // the target's own line, number included: with the marked line
            // alone, a selector redrawn with the cursor where it was and
            // another option at the target's place takes the same presses
            // to that option.
            guard let screen, let option = choose(screen) else { return nil }
            // Antigravity's gate is its own selector last on screen, never a
            // list the model wrote, as on this Mac.
            if tool == .antigravity, !TuiPromptLayout.endsInAgyGate(screen) { return nil }
            let selector = TuiPromptLayout.selector(in: screen)
            guard let cursor = selector.cursor,
                  let cursorLine = selector.cursorLine,
                  let targetLine = TuiPromptLayout.drawnLine(of: option, in: screen),
                  let move = TuiPromptLayout.navigation(from: cursor, to: option.number)
            else { return nil }
            return RemoteKeyCommand(
                keys: Array(repeating: move.key, count: move.presses) + ["\n"],
                expect: [option.label, targetLine], expectOnce: [cursorLine])

        case .focusTerminal, .mockTransition:
            return nil
        }
    }

    /// Whether the route chooses its keys from the screen, and so needs a
    /// capture first. A fixed sequence is pressed without one, as locally.
    static func needsScreen(_ route: ApprovalRoute) -> Bool {
        switch route {
        case .numberedSelector, .navigateSelector: true
        case .keys, .focusTerminal, .mockTransition: false
        }
    }

    /// The visible screen from a `capture` reply, or nil for an error reply
    /// or anything unreadable. Success replies carry no `ok` field, so an
    /// explicit `ok: false` is the error and the text is the success.
    static func screen(fromCapture data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["ok"] as? Bool != false
        else { return nil }
        return object["text"] as? String
    }

    /// A reply as the helper will paste it: C0 controls other than newline
    /// and tab, and DEL, removed by the same rule as the helper's
    /// PASTE_STRIP. Stripped here too so the on-screen probe is taken from
    /// the text that actually lands, not from text the helper will alter.
    /// By scalar, because "\r\n" is one Character and would otherwise be
    /// kept or dropped whole.
    ///
    /// The local reply path pastes through the same rule
    /// (TerminalFocuser.sendReply), so there is one definition of what a
    /// reply may carry into a terminal, not one per path.
    nonisolated static func pasteText(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F)
        })
        return String(scalars)
    }

    enum PasteOutcome: Equatable {
        case pasted
        /// Refused before anything was typed: the target changed, or the
        /// request itself was rejected.
        case refused(String)
        /// A step failed partway, or the reply could not be read, so some
        /// of the text may be in the composer.
        case uncertain(String)
    }

    /// Unlike keys, a paste's failures differ in what they leave behind,
    /// and a reply that says "nothing was sent" over half a paste invites
    /// a second Send that pastes it twice.
    static func pasteOutcome(from data: Data) -> PasteOutcome {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .uncertain("unreadable reply")
        }
        if object["ok"] as? Bool == false {
            return .refused(object["error"] as? String ?? "error")
        }
        if object["sent"] as? Bool == true { return .pasted }
        let reason = object["reason"] as? String ?? "not sent"
        // "changed" refused before loading anything, and "load failed" means
        // the text never reached tmux. Anything later may have typed some.
        return reason == "changed" || reason == "load failed" ? .refused(reason) : .uncertain(reason)
    }

    /// How many times `needle` occurs in `screen`, without overlap, counted
    /// by unicode scalar as the helper's str.count counts code points, so
    /// the number the Mac sends is the number the helper compares against.
    /// Zero for an empty needle, which the probe never is.
    static func occurrences(of needle: String, in screen: String) -> Int {
        let needle = Array(needle.unicodeScalars), haystack = Array(screen.unicodeScalars)
        guard !needle.isEmpty, haystack.count >= needle.count else { return 0 }
        var count = 0, index = 0
        while index + needle.count <= haystack.count {
            if haystack[index..<index + needle.count].elementsEqual(needle) {
                count += 1
                index += needle.count
            } else {
                index += 1
            }
        }
        return count
    }

    enum KeysOutcome: Equatable {
        case sent
        /// The helper's reason, or the error it returned instead.
        case notSent(String)
    }

    /// Only an explicit `sent: true` counts. Anything else, including a
    /// reply that does not parse, is treated as nothing pressed, because
    /// moving the row on for keys that never landed would hide a prompt
    /// that is still waiting.
    static func keysOutcome(from data: Data) -> KeysOutcome {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .notSent("unreadable reply")
        }
        if object["ok"] as? Bool == false {
            return .notSent(object["error"] as? String ?? "error")
        }
        if object["sent"] as? Bool == true { return .sent }
        let reason = object["reason"] as? String ?? "not sent"
        // A send that failed partway left some keys in the pane, and how
        // many is the one thing the log reader needs to know.
        if let count = object["sent_count"] as? Int {
            return .notSent("\(reason) (sent_count \(count))")
        }
        return .notSent(reason)
    }
}
