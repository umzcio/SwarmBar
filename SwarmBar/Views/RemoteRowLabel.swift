import Foundation

/// Pure labelling for remote rows, kept out of the view so it is testable.
enum RemoteRowLabel {
    /// The host, and for a row read from a home, the account that owns it:
    /// `user@host`. A host watched as every user lists other accounts'
    /// sessions beside the user's own, and any of them can write state that
    /// reads like the user's project, so a row never looks like the user's
    /// without saying whose it is. The owner is the helper's attribution of
    /// the home, never anything written inside it.
    static func badge(for session: AgentSession) -> String? {
        guard let host = session.host else { return nil }
        guard let owner = session.remoteOwner, !owner.isEmpty else { return host }
        return "\(owner)@\(host)"
    }

    /// What a banner calls the session: its project, and for a remote row
    /// where it runs and as whom, so an alert from another account's home
    /// does not read as the user's own.
    static func subject(of session: AgentSession) -> String {
        guard let badge = badge(for: session) else { return session.projectName }
        return "\(session.projectName) on \(badge)"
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
    /// can answer: no held request, no tmux pane, or approvals switched off
    /// for that tool on that host. Buttons that silently did nothing would
    /// leave the user waiting on an agent that is waiting on them.
    static func terminalOnlyNote(host: String) -> String {
        "Answer in the terminal on \(host)"
    }
}
