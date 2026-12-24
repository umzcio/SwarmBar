import Foundation

/// Pure labelling for remote rows, kept out of the view so it is testable.
enum RemoteRowLabel {
    /// The host, and for a row read from a home, the account that owns it:
    /// `user@host`. A host watched as every user lists other accounts'
    /// sessions beside the user's own, and any of them can write state that
    /// reads like the user's project, so a row never looks like the user's
    /// without saying whose it is. The owner is the helper's attribution of
    /// the home, never anything written inside it.
    ///
    /// One bounded line, whatever the helper called the owner, and each
    /// part gives way within its own length, so an owner cannot be long
    /// enough to push the host off the end.
    static func badge(for session: AgentSession) -> String? {
        guard let host = session.host.map({ cut($0, to: maxHostScalars) }) else { return nil }
        guard let owner = session.remoteOwner, !owner.isEmpty else { return host }
        return "\(cut(owner, to: maxOwnerScalars))@\(host)"
    }

    /// What a banner calls the session: its project, and for a remote row
    /// where it runs and as whom, so an alert from another account's home
    /// does not read as the user's own. The project is a directory that
    /// account names, so a long one is cut here rather than the account.
    static func subject(of session: AgentSession) -> String {
        guard let badge = badge(for: session) else { return session.projectName }
        return "\(cut(session.projectName, to: maxProjectScalars)) on \(badge)"
    }

    /// The longest owner, host and project a label spells out, in scalars.
    /// Real ones are far shorter. Together, with the words a heading or a
    /// notification title puts round them, they stay within the one line
    /// other row text is held to (DisplayText.maxScalars).
    static let maxOwnerScalars = 64, maxHostScalars = 80, maxProjectScalars = 100

    /// `text` as one visible line of at most `limit` scalars, its last a
    /// "…" when any were left out.
    private static func cut(_ text: String, to limit: Int) -> String {
        let line = DisplayText.line(text)
        guard line.unicodeScalars.count > limit else { return line }
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(limit - 1))) + "…"
    }

    /// The reply composer's heading, which names the account a remote reply
    /// goes to before anything is sent.
    static func replyHeading(for session: AgentSession) -> String {
        guard let badge = badge(for: session) else { return "Reply to \(session.tool.label)" }
        return "Reply to \(session.tool.label) on \(badge)"
    }

    /// A host going away does not end its sessions. The row keeps its last
    /// known status and says the host cannot be reached, because marking it
    /// ended would be a lie and dropping it would look like the work
    /// finished.
    static func unreachableNote(
        host: String?, reachability: [String: RemoteReachability]
    ) -> String? {
        guard let host, case .unreachable = reachability[host] else { return nil }
        return "Cannot reach \(host)"
    }

    /// Shown in place of Approve and Deny on a remote prompt nothing here
    /// can answer: no held request, no tmux pane or one with another agent
    /// in it, a request that its prompt there never shows whole or that was
    /// read from files not read this time, or approvals switched off for that
    /// tool on that host. And beside why an answer was not sent. Buttons that
    /// silently did nothing would leave the user waiting on an agent that is
    /// waiting on them.
    static func terminalOnlyNote(host: String) -> String {
        "Answer in the terminal on \(host)"
    }
}
