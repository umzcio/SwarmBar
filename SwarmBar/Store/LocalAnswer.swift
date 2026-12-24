import Foundation

/// Carries out an Approve or a Deny on this Mac for a request that nothing
/// holds open, so that it reaches the request the row showed or nobody.
///
/// Each step used to check something near the request rather than the
/// request. Codex got a bare `y` because its rollout still had the call
/// waiting, which it also has while the prompt is off the screen, behind
/// another one, or approved already. Grok and Antigravity had the label of
/// an option confirmed, which every gate they draw carries, a subagent's
/// included. And the terminal was the one the session's process had,
/// whoever was reading it.
///
/// Now the request is read from the tool's own record as the answer is
/// given, and must be the one on the row. Codex's own server is asked first,
/// since it takes an answer to a request by its number, whatever a screen
/// shows. Keys go only into a terminal that draws this very request and
/// that the session's own agent is the one to read. Anything short of that
/// types nothing and brings the terminal to the front.
enum LocalAnswer {
    /// What an answer reaches out to. The app uses the real ones; a test
    /// brings its own, so that no refusal takes a terminal to try.
    struct Channels: Sendable {
        /// The request the session's own record has waiting now.
        var waiting: @Sendable (AgentSession) -> WaitingCall?
        /// The one request a Kimi-family session's hooks say is waiting.
        var kimiRequest: @Sendable (AgentSession) -> KimiRequestLedger.Request?
        var askCodexServer: @Sendable (CodexServer.Request, _ allow: Bool) -> CodexServer.Outcome
        /// Where what is typed for the session goes now.
        var target: @Sendable (AgentSession) -> TerminalFocuser.TypingTarget?
        /// Whether it still goes there.
        var takesKeys: @Sendable (TerminalFocuser.TypingTarget, AgentTool) -> Bool
        var screen: @Sendable (TerminalFocuser.TypingTarget) -> TerminalFocuser.Screen?
        var press: @Sendable (PromptAnswer, TerminalFocuser.TypingTarget) -> TerminalFocuser.PressOutcome
        var pressNumber: @Sendable (
            TuiPromptLayout.Option, _ block: String, TerminalFocuser.TypingTarget) -> TerminalFocuser.PressOutcome
        var focus: @Sendable (AgentSession) -> Void
    }

    /// Blocking, for as long as Codex's server may take to say what came of
    /// it. Call it off the main actor, one at a time for a session.
    static func give(
        _ session: AgentSession, route: ApprovalRoute, allow: Bool, through channels: Channels = .live()
    ) -> AnswerOutcome {
        guard case .waitingApproval(let shown) = session.status else { return .notSent }
        do throws(Stop) {
            switch route {
            // Both say only that keys may go. Which ones is the prompt's to say.
            case .keys, .navigateSelector:
                return try answer(shown, of: session, allow: allow, through: channels)
            case .numberedSelector:
                return try number(shown, of: session, allow: allow, through: channels)
            case .focusTerminal, .mockTransition:
                return .notSent
            }
        } catch {
            FocusLog.log.notice(
                "answer: \(session.tool.rawValue, privacy: .public): \(error.reason, privacy: .public), nothing sent")
            channels.focus(session)
            return .notSent
        }
    }

    /// Why nothing was typed, for the log: the person is brought to the
    /// terminal, which shows the prompt itself.
    private struct Stop: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// Codex, Grok Build and Antigravity.
    private static func answer(
        _ shown: ApprovalPrompt, of session: AgentSession, allow: Bool, through channels: Channels
    ) throws(Stop) -> AnswerOutcome {
        guard let call = channels.waiting(session), call.isWhat(shown) else {
            throw Stop("its record does not have the row's request waiting")
        }
        if case .codex(let request) = call.asked {
            switch channels.askCodexServer(request, allow) {
            case .answered: return .confirmed
            case .refused(let why): return .refused(why)
            case .unconfirmed(let why): return .unconfirmed(why)
            // Its server has nothing to do with this session, and only then
            // is there a terminal to type into. Where it has the session, `y`
            // would become text and ESC would end the turn.
            case .notServed: break
            }
        }
        let target = try target(session, channels)
        guard let screen = channels.screen(target) else { throw Stop("its screen cannot be read") }
        let answer: PromptAnswer
        switch call.answer(allow: allow, screen: screen.text, columns: screen.columns) {
        case .success(let found): answer = found
        case .failure(let refusal): throw Stop(refusal.reason)
        }
        // No screen says all there is about its request: the folder it runs
        // in, or whose of two that look the same it is. So the record has
        // to say the same after the screen was read as it did before.
        guard channels.waiting(session) == call else { throw Stop("its record changed while the screen was read") }
        return try press(for: session, at: target, channels) { channels.press(answer, target) }
    }

    /// Kimi Code and BearCode, whose prompts take the number of an option.
    /// Every one of them offers the same options, so the label proves
    /// nothing about which request is drawn. The row's request must be the
    /// one its session's hooks say is waiting, and the panel at the bottom
    /// of the screen must draw exactly that one (KimiAnswerCheck), in this
    /// read and again in the one that presses.
    private static func number(
        _ shown: ApprovalPrompt, of session: AgentSession, allow: Bool, through channels: Channels
    ) throws(Stop) -> AnswerOutcome {
        let target = try target(session, channels)
        let choose = allow ? TuiPromptLayout.approveOnceOption(in:) : TuiPromptLayout.rejectOption(in:)
        guard let screen = channels.screen(target)?.text, let option = choose(screen),
              let block = KimiAnswerCheck.promptBlock(
                shown: shown, screen: screen, request: channels.kimiRequest(session))
        else { throw Stop("its screen does not show the row's request") }
        return try press(for: session, at: target, channels) { channels.pressNumber(option, block, target) }
    }

    private static func target(
        _ session: AgentSession, _ channels: Channels
    ) throws(Stop) -> TerminalFocuser.TypingTarget {
        guard let target = channels.target(session) else {
            throw Stop("no terminal is known to hand its agent what is typed there")
        }
        return target
    }

    /// Runs the script that types, once it is known again whose keys they
    /// will be: an agent can be suspended, or start another, while its
    /// screen is being read.
    private static func press(
        for session: AgentSession, at target: TerminalFocuser.TypingTarget, _ channels: Channels,
        script: () -> TerminalFocuser.PressOutcome
    ) throws(Stop) -> AnswerOutcome {
        guard channels.takesKeys(target, session.tool) else {
            throw Stop("its agent no longer reads the terminal alone")
        }
        switch script() {
        case .sent: return .sent
        case .promptChanged: throw Stop("the prompt changed before the keys")
        case .tooLate: throw Stop("its screen had been read too long before the keys")
        case .noTerminal: throw Stop("no iTerm2 session has its terminal")
        case .unsure:
            channels.focus(session)
            return .unconfirmed(unsure)
        }
    }

    static let unsure = "SwarmBar can't tell whether that answer reached the terminal. Check the session there."
}

extension LocalAnswer.Channels {
    /// The real ones. What they rest on can be replaced, so that a test goes
    /// through the very checks the app does: every rule here once held for
    /// the test's own channels alone.
    static func live(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        lookups: TerminalFocuser.SessionLookups = .live, kernel: TerminalInput.Kernel = .live,
        iTerm: TerminalFocuser.ITerm = .live
    ) -> LocalAnswer.Channels {
        LocalAnswer.Channels(
            waiting: { session in
                switch session.tool {
                case .codex: CodexAnswerCheck.waiting(sessionID: session.id, home: home)
                case .grokBuild: GrokAnswerCheck.waiting(
                    sessionID: session.id, root: GrokBuildMonitor.defaultRoot(home: home))
                case .antigravity: AntigravityAnswerCheck.waiting(
                    sessionID: session.id, home: AntigravityReader.defaultHome(userHome: home))
                // Held by a hook, or known by one.
                case .claudeCode, .openCode, .kimiCode, .bearCode: nil
                }
            },
            kimiRequest: { KimiRequests.answerable($0.id) },
            askCodexServer: { CodexServer.answer($0, allow: $1) },
            target: { session in
                TerminalFocuser.typingTarget(
                    forSession: session.id, tool: session.tool, projectPath: session.projectPath, forAnswer: true,
                    lookups: lookups, kernel: kernel)
            },
            takesKeys: { TerminalFocuser.takesKeys($0, of: $1, kernel: kernel) },
            screen: { TerminalFocuser.screen(tty: $0.tty, in: iTerm) },
            press: { TerminalFocuser.press($0, tty: $1.tty, in: iTerm) },
            pressNumber: { option, block, target in
                TerminalFocuser.answerNumbered(
                    tty: target.tty, number: option.number, expectedLabel: option.label, expectedBlock: block,
                    in: iTerm)
            },
            focus: { TerminalFocuser.focus(sessionID: $0.id, tool: $0.tool, projectPath: $0.projectPath) })
    }
}
