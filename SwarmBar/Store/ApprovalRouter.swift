import Foundation

/// Which channel answers a prompt, once a held decision has been ruled out.
///
/// This is the highest-stakes table in the app. Every entry was settled by
/// a live round against a real session, several of them are counterintuitive
/// enough that a reasonable person would guess wrong, and getting one wrong
/// does not fail loudly: it presses a key into somebody's terminal. Kimi's
/// selector wraps, so blind navigation once approved a command that had been
/// denied. Grok's hook runner ignores deny responses, so it cannot be
/// answered the way Claude is. A digit sent to Grok once turned a deny into
/// an approve.
///
/// It lived inside SessionStore as a run of `if session.tool ==` branches,
/// where it could only be exercised by driving a real terminal, so the one
/// thing worth testing was the one thing untestable. As a table of its own
/// it can be asserted.
enum ApprovalRoute: Equatable {
    /// To the tool's own server, where that has the session, and otherwise
    /// into the prompt on the terminal, while it draws the row's very
    /// request. The table names no key: the reader of that prompt says which
    /// ones answer it (CodexPromptScreen, GrokPromptScreen,
    /// AgyPromptScreen), or that none may go.
    case serverOrPrompt
    /// Read the selector off the screen and press the matching option's own
    /// number. For prompts that accept digits, where the number must be
    /// read rather than assumed.
    case numberedSelector
    /// Nothing can answer remotely, so bring the user to the prompt.
    case focusTerminal
    /// A mock session with no project path: move the row along directly.
    /// Demo mode only, and never reachable for a real session.
    case mockTransition
}

enum ApprovalRouter {
    /// The settings and session facts the route depends on. Passed in
    /// rather than read from UserDefaults so the table can be tested at
    /// every combination without touching a real defaults store.
    struct Environment: Equatable {
        var grokKeystrokes: Bool
        var antigravityKeystrokes: Bool
        var hasProjectPath: Bool

        init(
            grokKeystrokes: Bool = true,
            antigravityKeystrokes: Bool = true,
            hasProjectPath: Bool = true
        ) {
            self.grokKeystrokes = grokKeystrokes
            self.antigravityKeystrokes = antigravityKeystrokes
            self.hasProjectPath = hasProjectPath
        }
    }

    /// `allow` is whether it is an Approve. A tool may take the two through
    /// different mechanisms, so the table is asked about each. None does now:
    /// what differs is the key, and that is not the table's to say.
    static func route(
        tool: AgentTool, allow: Bool, in environment: Environment
    ) -> ApprovalRoute {
        switch tool {
        case .grokBuild:
            // Grok's hook runner ignores deny responses (all four dialects
            // verified live), so the prompt is answered at the TUI, by arrows
            // counted on the gate it draws. Never by a fixed walk: a
            // clamp-to-the-bottom sequence answered it until Grok 1.0 put
            // "Never allow" below reject, and the same keys then denied on
            // Approve and saved a permanent rule on Deny. Reading the gate
            // survives the next redesign by focusing the terminal instead.
            // Never a digit: one deny sent as a digit approved a write.
            guard environment.grokKeystrokes else { return .focusTerminal }
            return .serverOrPrompt

        case .codex:
            // Since 0.157 a default launch runs its sessions in Codex's own
            // background server, which takes the answer itself and has no
            // terminal. Any other draws a prompt with labeled hotkeys rather
            // than positions: y approves once, ESC rejects and aborts the
            // turn, which is the only deny Codex offers. Both verified live
            // against the decision records.
            return .serverOrPrompt

        case .kimiCode, .bearCode:
            // The selector WRAPS, so a navigation count is unsafe: eight
            // DOWNs on a four-item prompt landed back on "Approve once".
            // Layouts differ too, so the digit is read off the screen and
            // re-confirmed, never assumed.
            return .numberedSelector

        case .antigravity:
            // Its prompt advertises arrows and enter and says nothing about
            // digits, so there is no evidence it takes one. The arrows are
            // counted on the gate it draws, as Grok's are.
            guard environment.antigravityKeystrokes else { return .focusTerminal }
            return .serverOrPrompt

        case .claudeCode, .openCode:
            // Both answer only through a held decision, which the caller
            // has already tried by the time this is reached. Reaching here
            // means there was nothing to answer.
            return environment.hasProjectPath ? .focusTerminal : .mockTransition
        }
    }
}
