import Foundation

/// One request a tool has waiting, read from the tool's own record at the
/// moment somebody answers it.
///
/// The row that was clicked can be a poll old, and no screen says all there
/// is about the request it draws. So the record is read again for every
/// answer. `prompt` must then still be what the row showed, and `asked` is
/// what the tool's server, or its screen, is held to. That comes from the
/// record itself, never out of the row's text, which adds lines of its own.
struct WaitingCall: Equatable, Sendable {
    /// What a row drawn from this record shows.
    var prompt: ApprovalPrompt
    /// Nil where the record cannot say exactly what an answer would allow,
    /// and then nothing is answered.
    var asked: Asked?
    /// The record's own name for the request, as a Codex row carries it too
    /// (AgentSession.attentionEventID). An agent can ask for the same words
    /// again, and that is another request. Nil where the record gives none.
    var eventID: String?
    /// When it was asked, by the clock of the machine it was asked on. Nil
    /// where the record does not say.
    var askedAt: Date?

    /// `prompt` as the row shows it, with buttons only for a request that an
    /// answer could reach.
    init(prompt: ApprovalPrompt, asked: Asked? = nil, eventID: String? = nil) {
        self.prompt = (asked?.terminalReason).map { prompt.answeredInTerminal(because: $0) } ?? prompt
        self.asked = asked
        self.eventID = eventID
    }

    enum Asked: Equatable, Sendable {
        case codex(CodexServer.Request)
        /// `arguments` is the call's own JSON object, as text.
        case grok(tool: String, arguments: String)
        case antigravity(AgyPromptScreen.Request)

        /// Longer than any request on a screen, so not worth parsing at every
        /// pass.
        private static let maxDrawnBytes = 1 << 16

        /// Why no screen could ever prove this request, in the row's words, or
        /// nil where one may, however unlikely in the terminal it is in.
        /// Codex's own server takes an answer without one.
        var terminalReason: String? {
            let agent: String, drawsWhole: Bool
            switch self {
            case .codex:
                return nil
            case .grok(let tool, let arguments):
                agent = "Grok"
                drawsWhole = arguments.utf8.count <= Self.maxDrawnBytes
                    && StrictJSONObject.arguments(StrictJSONObject.parsed(arguments[...])).map {
                        GrokPromptScreen.drawsWhole(tool: tool, arguments: $0)
                    } == true
            case .antigravity(let request):
                agent = "Antigravity"
                drawsWhole = AgyPromptScreen.drawsWhole(request)
            }
            return drawsWhole ? nil
                : "\(agent)'s prompt does not show enough for SwarmBar to know it is this request. Answer it in the terminal."
        }
    }

    /// A request nothing can be answered for, and why, in the row's words.
    static func unreadable(_ reason: String) -> WaitingCall { WaitingCall(prompt: .unreadable(reason)) }

    /// Whether answering this is answering `shown`, the request on the row
    /// that was clicked, which the row may name by its `eventID` as well.
    func isWhat(_ shown: ApprovalPrompt, eventID shownID: String? = nil) -> Bool {
        shown.offersApprove && prompt == shown && asked != nil
            && (shownID == nil || eventID == nil || shownID == eventID)
    }

    /// The keys that give this answer in a terminal drawn as `screen`,
    /// `columns` wide, and what it must still draw when they are pressed. Or
    /// why no key may be.
    func answer(allow: Bool, screen: String, columns: Int) -> Result<PromptAnswer, PromptScreen.Refusal> {
        switch asked {
        case nil:
            return .failure(PromptScreen.Refusal("the record does not say what is asked"))
        case .codex(let request):
            return CodexPromptScreen.answer(
                allow: allow, command: request.command, screen: screen, columns: columns)
        case .grok(let tool, let arguments):
            guard let parsed = StrictJSONObject.arguments(StrictJSONObject.parsed(arguments[...])) else {
                return .failure(PromptScreen.Refusal("the record of the call cannot be read"))
            }
            return GrokPromptScreen.answer(allow: allow, tool: tool, arguments: parsed, screen: screen)
        case .antigravity(let request):
            return AgyPromptScreen.answer(allow: allow, request: request, screen: screen)
        }
    }
}

/// How an answer that was typed into a terminal, or given to a tool's own
/// server, ended.
enum AnswerOutcome: Equatable, Sendable {
    /// The tool itself said that it took it.
    case confirmed
    /// The keys went into the prompt the row showed.
    case sent
    /// It went out, and what came of it is not known. It is never sent
    /// again: the row says so and offers neither button until the tool asks
    /// about something else.
    case unconfirmed(String)
    /// It went out, and the way to its host was gone before anything came
    /// back, so nobody will say what came of it. The row says so for a while.
    /// A request that still waits after that is offered again: whatever takes
    /// an answer looks at it afresh, and refuses one that is settled.
    case lost(String)
    /// Nothing was sent, and the row says why.
    case refused(String)
    /// Nothing was sent, and nothing more is to be said: the terminal is in
    /// front, or the row has already moved on.
    case notSent
}
