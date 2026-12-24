import Foundation

/// What to press in a remote session's tmux pane, by what must still be on
/// its screen when the helper presses it. The helper reads the pane again
/// immediately before sending and sends nothing unless that is there, which
/// is the remote form of the local path's one-script read and press.
///
/// There is no command without it. Codex's `y` used to go to a host with
/// nothing to confirm, and answered whatever prompt was in front.
enum RemoteKeyCommand: Equatable, Sendable {
    /// For Codex, Grok and Antigravity: the whole prompt, which its tool's
    /// reader has found to draw the very request the row showed. The screen
    /// must still end in it (PromptScreen.stillShows). For Grok also the
    /// events.jsonl the request was read from, and how much of it was read
    /// (GrokAnswerCheck.remoteWaiting), and for Codex the rollout.
    case prompt(PromptAnswer, events: RemoteEventsAnchor? = nil, rollout: RemoteRolloutAnchor? = nil)
    /// For the Kimi family: an option's own number, on the bottom-most line
    /// that opens "N." once cursor markers and box edges are trimmed, with
    /// that very label, as TerminalFocuser.optionLineHandlers reads it on
    /// this Mac. And the prompt's panel, header to key hint, as
    /// KimiAnswerCheck read it off the capture, one right-trimmed line each:
    /// it must still be the last copy on the pane with nothing below that
    /// reads as an option, as the local digit script's blockStillAtBottom
    /// checks it.
    case digit(TuiPromptLayout.Option, panel: [String])

    var keys: [String] {
        switch self {
        case .prompt(let answer, _, _): answer.keys
        case .digit(let option, _): ["\(option.number)"]
        }
    }

    /// The request's `expect` list. A helper from before one of these forms
    /// requires every item to be one it knows and answers "bad keys", so a
    /// mixed install presses nothing rather than checking less.
    var expectJSON: JSONValue {
        func texts(_ list: [String]) -> JSONValue { .array(list.map(JSONValue.string)) }
        func anchor(_ name: String, _ path: String, _ size: Int) -> JSONValue {
            .object([name: .object(["path": .string(path), "size": .int(size)])])
        }
        switch self {
        case .prompt(let answer, let events, let rollout):
            return .array([.object(["prompt": .object([
                "rows": texts(answer.rows), "not_above": texts(answer.notAbove), "once": texts(answer.once),
            ])])] + [
                events.map { anchor("grok_events", $0.path, $0.size) },
                rollout.map { anchor("codex_rollout", $0.path, $0.size) },
            ].compactMap(\.self))
        case .digit(let option, let panel):
            return .array([
                .object(["option": .object(["number": .int(option.number), "label": .string(option.label)])]),
                .object(["kimi_block": .object(["lines": texts(panel)])]),
            ])
        }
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

/// The same for a Codex session: its rollout, which Codex only ever adds to.
/// It writes down what one call came to, and the next call, before it asks
/// about that, and while it waits next to nothing. So the helper presses only
/// while the rollout is no longer than this. Codex draws neither the folder a
/// command runs in nor a tab in it, and a prompt that came in the place of
/// the row's could look just like it.
struct RemoteRolloutAnchor: Equatable, Sendable {
    var path: String
    var size: Int
}

/// What is sent to a host to answer a prompt there, and what its helper's
/// replies come to. Pure, so what decides which keys land in somebody's
/// live session on a server is assertable without one.
///
/// Every rule here is the local path's, unchanged: the same readers of the
/// same screens, the same keys and the same check before pressing. A remote
/// session gets no answer the local one would not, so nothing settled by a
/// live round is re-derived.
enum RemoteAnswerPlan {
    /// The most sessions one `codex_waiting` takes (CODEX_LOOK_MAX there).
    static let maxCodexLook = 64

    /// Which of `asked` a `codex_waiting` reply says wait on an approval, or
    /// nil when it does not say.
    static func codexWaiting(from data: Data, among asked: [UUID]) -> Set<UUID>? {
        guard let object = BoundedRead.json(data) as? [String: Any], object["ok"] as? Bool == true,
              let waiting = object["waiting"] as? [String]
        else { return nil }
        return Set(asked).intersection(waiting.compactMap(UUID.init(uuidString:)))
    }

    /// The digit that answers a Kimi-family prompt, or nil whenever none can
    /// be pressed safely.
    ///
    /// The digit is read off the screen, never assumed, and the helper
    /// re-confirms the label is still AT that digit, on the line the selector
    /// draws for it: between the capture and the press the prompt can be
    /// answered at the terminal and redrawn, with "Reject" still showing at
    /// another number, and "N. Label" as a bare substring was satisfied by
    /// the agent's prose or a command echo quoting it, or by a longer label
    /// that opens with it.
    ///
    /// Every Kimi prompt carries the same options, so the label says nothing
    /// about which request is drawn: two gated calls in one message leave
    /// the pane drawing one while the row shows the other. The capture must
    /// show the row's own request, the one its session's hooks say is
    /// waiting (KimiRequests.answerable), as the panel at its bottom
    /// (KimiAnswerCheck), and the helper finds that panel again, last on the
    /// pane, in the read that presses.
    static func digit(
        on screen: String, choose: (String) -> TuiPromptLayout.Option?,
        shown: ApprovalPrompt, request: KimiRequestLedger.Request?
    ) -> RemoteKeyCommand? {
        guard let option = choose(screen),
              let panel = KimiAnswerCheck.promptBlock(shown: shown, screen: screen, request: request)
        else { return nil }
        return .digit(option, panel: panel.components(separatedBy: "\n"))
    }

    /// A pane as the helper's `capture` read it.
    struct Screen: Equatable, Sendable {
        /// What it shows, without its history.
        var text: String
        /// How wide it is, which decides where a prompt wraps its command. 0
        /// from a reply that does not say, which is too narrow for any.
        var columns = 0
        /// Whether it is in one of tmux's modes, copy mode above all, which
        /// somebody scrolling back is in. The pane then takes keys itself.
        var isInMode = false
    }

    /// The visible screen from a `capture` reply, or nil for an error reply
    /// or anything unreadable. Success replies carry no `ok` field, so an
    /// explicit `ok: false` is the error and the text is the success.
    static func screen(fromCapture data: Data) -> Screen? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["ok"] as? Bool != false, let text = object["text"] as? String
        else { return nil }
        return Screen(
            text: text, columns: object["columns"] as? Int ?? 0, isInMode: object["in_mode"] as? Bool ?? false)
    }

    /// What an answer through Codex's own server came to, from the reply to
    /// `codex_answer`, in the words CodexServer has for it on this Mac. The
    /// helper gives a code for them, and nothing else of its reply is shown.
    ///
    /// `ok: false` always means that nothing was sent, as from a helper that
    /// does not know the command. Any other reply that cannot be read may
    /// stand for an answer that went out.
    static func codexOutcome(from data: Data) -> CodexServer.Outcome {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .unconfirmed(CodexServer.Reason.unconfirmed) }
        if object["ok"] as? Bool == false { return .refused(CodexServer.Reason.unchecked) }
        let reason = (object["reason"] as? String).flatMap { codexReasons[$0] }
        switch object["outcome"] as? String {
        case "answered": return .answered
        case "not_served": return .notServed(reason ?? CodexServer.Reason.noServer)
        case "refused": return .refused(reason ?? unknownCodexReason)
        default: return .unconfirmed(reason ?? CodexServer.Reason.unconfirmed)
        }
    }

    static let unknownCodexReason = "Codex's background server did not take the answer. Answer it in the terminal."

    /// The sentence for each code the helper can give (CODEX_REASONS there),
    /// which are the names of `CodexServer.Reason`'s constants. A test reads
    /// the helper's list and holds this one to it.
    static let codexReasons: [String: String] = {
        typealias Reason = CodexServer.Reason
        return [
            "no_server": Reason.noServer, "not_loaded": Reason.notLoaded,
            "unchecked": Reason.unchecked, "misplaced": Reason.misplaced, "unclear": Reason.unclear,
            "slow": Reason.slow, "closed": Reason.closed, "restarting": Reason.restarting,
            "not_waiting": Reason.notWaiting, "subagent": Reason.subagent, "gone": Reason.gone,
            "several": Reason.several, "different": Reason.different, "not_offered": Reason.notOffered,
            "anything": Reason.other(Reason.anything), "unmatched": Reason.other(Reason.unmatched),
            "input": Reason.other(Reason.input), "network": Reason.other(Reason.network),
            "permissions": Reason.other(Reason.permissions), "environment": Reason.other(Reason.environment),
            "unknown": Reason.other(Reason.unknown), "unreadable": Reason.other(Reason.unreadable),
            "unconfirmed": Reason.unconfirmed, "overtaken": Reason.overtaken, "stopped": Reason.stopped,
        ]
    }()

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
        /// Nothing was pressed: the helper's reason, or the error it
        /// returned instead.
        case refused(String)
        /// A key failed on its way, so it and the ones before it may be in
        /// the pane, or the reply could not be read.
        case uncertain(String)
    }

    /// Only an explicit `sent: true` counts as sent. What else may have
    /// pressed something says so: a row that offered its request again then
    /// would have it answered twice.
    static func keysOutcome(from data: Data) -> KeysOutcome {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .uncertain("unreadable reply")
        }
        if object["ok"] as? Bool == false {
            return .refused(object["error"] as? String ?? "error")
        }
        if object["sent"] as? Bool == true { return .sent }
        let reason = object["reason"] as? String ?? "not sent"
        // The two that the helper gives before it presses the first key.
        if reason == "changed" || reason == "capture failed" { return .refused(reason) }
        // How many keys are in the pane is the one thing the log reader
        // needs to know.
        if let count = object["sent_count"] as? Int {
            return .uncertain("\(reason) (sent_count \(count))")
        }
        return .uncertain(reason)
    }
}
