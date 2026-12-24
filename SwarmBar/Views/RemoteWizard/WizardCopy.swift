import Foundation

/// The wizard's sentences that depend on counts and names, kept out of the
/// views so their grammar is tested. One that names an account is one line
/// of the usual length at most: each name is short enough to show
/// (ProbeResult.usable), and a host decides how many there are.
enum WizardCopy {
    /// The most accounts a sentence names before it counts the rest.
    static let maxNames = 5

    /// "alice, root", or the first few and "12 others".
    private static func names(_ users: [String]) -> String {
        guard users.count > maxNames else { return users.joined(separator: ", ") }
        let rest = users.count - maxNames
        return users.prefix(maxNames).joined(separator: ", ") + (rest == 1 ? " and 1 other" : " and \(rest) others")
    }

    static func hosts(_ count: Int) -> String {
        count == 1 ? "1 host" : "\(count) hosts"
    }

    static func sessions(_ count: Int) -> String {
        count == 1 ? "1 session" : "\(count) sessions"
    }

    /// "The 2 Codex sessions here run as root." Shown above the watch-as
    /// choice, and only when someone else runs agents here.
    static func othersRunAs(_ context: RemoteWizardModel.WatchContext) -> String? {
        guard let count = context.otherSessions, count > 0 else { return nil }
        let users = names(context.otherUsers)
        let line = if context.otherSummary.contains(",") {
            "\(count) sessions here run as \(users): \(context.otherSummary)."
        } else if count == 1 {
            "The \(context.otherSummary) session here runs as \(users)."
        } else {
            "The \(context.otherSummary) sessions here run as \(users)."
        }
        return DisplayText.line(line)
    }

    /// Why watching every user does or doesn't work yet.
    static func loginLine(_ context: RemoteWizardModel.WatchContext) -> String {
        let line = context.sudoOK
            ? "You log in as \(context.loginUser) with passwordless sudo, so SwarmBar can read them."
            : "You log in as \(context.loginUser) without passwordless sudo, so SwarmBar can't read them yet."
        return DisplayText.line(line)
    }

    /// What a host watched as just the login user leaves out.
    static func hiddenLine(_ context: RemoteWizardModel.WatchContext) -> String? {
        guard let count = context.otherSessions, count > 0 else { return nil }
        let users = names(context.otherUsers)
        let line = count == 1
            ? "1 session runs as \(users) and isn't shown"
            : "\(count) sessions run as \(users) and aren't shown"
        return DisplayText.line(line)
    }

    /// "Just u · 1 session runs as root and isn't shown", a ready row that
    /// leaves some out.
    static func partialLine(_ context: RemoteWizardModel.WatchContext) -> String? {
        hiddenLine(context).map { DisplayText.line("Just \(context.loginUser) · \($0)") }
    }

    /// The done step's title for an undo.
    static func undoTitle(name: String, undone: Bool) -> String {
        undone ? "SwarmBar's changes were removed from \(name)." : "SwarmBar's changes are still on \(name)."
    }

    /// The lead for changes the paste prompt leaves out, naming only the
    /// ways that can make them here.
    static func omissionsLead(letSwarmBar: Bool, command: Bool) -> String {
        let ways = (letSwarmBar ? ["Let SwarmBar do it"] : []) + (command ? ["the command"] : [])
        guard !ways.isEmpty else {
            return "Left out of the prompt. Neither other way is available here, so these can't be made from this window:"
        }
        return "Left out of the prompt. Use \(ways.joined(separator: " or ")) for these:"
    }

    /// The lead for changes a setup command would be too long to paste with.
    static let commandHasNoRoom = "The command has no room for these. Run it, then check again for what's left:"

    /// A lead and the lines it is about, as one notice.
    static func notice(_ lead: String, _ lines: [String]) -> String {
        ([lead] + lines.map { "• \($0)" }).joined(separator: "\n")
    }
}
