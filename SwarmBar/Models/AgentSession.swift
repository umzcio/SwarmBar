import Foundation

/// Every string a row or a notification shows passes through
/// `DisplayText` here, where a session is built and wherever one changes,
/// so no source (a monitor, a hook, a relayed remote event) can hand the
/// popover unbounded or unneutralised text. Exact approval requests are
/// the exception: they are what Approve answers and are compared at press
/// time, so they stay whole under `ApprovalPrompt`'s own cap.
struct AgentSession: Identifiable, Equatable, Sendable {
    let id: UUID
    let tool: AgentTool
    let projectName: String       // e.g. repo dir basename
    var projectPath: URL?         // for "Open in Terminal"
    var status: SessionStatus {
        didSet { status = status.forDisplay }
    }
    var startedAt: Date
    var lastActivityAt: Date      // resumed sessions can be weeks old; rows
                                  // show this for waiting/idle states
    var pid: pid_t?               // liveness checks
    var accountLabel: String? {   // e.g. GMAIL / TEAM / CIO, from hook env
        didSet { accountLabel = DisplayText.line(accountLabel) }
    }
    /// The tool's own name for this session, when it has one. Kimi and
    /// BearCode put `sessionTitle` on every hook payload. Several rows
    /// often share a project name, so this is what tells them apart.
    /// Shown as the row's tooltip rather than replacing the project name,
    /// which is the label the prototype specifies.
    var title: String? {
        didSet { title = DisplayText.line(title) }
    }
    /// Whether the tool's process still runs. A live session that just
    /// finished a turn belongs in Active, not buried in Recent history.
    var processAlive: Bool
    /// Which host this session runs on. Nil means this Mac. Remote and
    /// local rows of the same tool must never delete each other during
    /// sync, and two hosts can legitimately hold the same session id if a
    /// home directory is copied between them.
    var host: String?
    /// Identity of the request itself, independent of transcript mtime.
    /// Nil for providers that only expose a status snapshot.
    var attentionEventID: String?
    /// When the request on the row was asked, by this Mac's clock, for a
    /// tool whose own record says so. Nil for the rest.
    var promptAskedAt: Date?
    /// For a remote row, the home on its host it was read from, spelled as
    /// the helper's `homes` spells it, and the account that owns that home
    /// by the same list. Nil for this Mac. Both come from the helper's own
    /// attribution, never from anything written inside the home. A host
    /// watched as every user lists other accounts' sessions beside the
    /// user's own, and any account can write state that reads like the
    /// user's project, so the row names whose it is (RemoteRowLabel), and
    /// a home that was not looked at keeps only its own rows
    /// (RemoteDiscovery.carryingFrozenHomes).
    ///
    /// The home is matched against, so it stays exactly as sent and is
    /// never shown. The owner is only ever shown, so it is held to one
    /// bounded line like the row's other text; what is matched against a
    /// process's user is kept beside the rows (RemoteDiscovery.Result.owners).
    var remoteHome: String?
    var remoteOwner: String? {
        didSet { remoteOwner = DisplayText.line(remoteOwner) }
    }

    /// This session under another id and host. `id` is a constant, so the
    /// copy is rebuilt field by field, and it lives here beside the stored
    /// properties so a field added above is added below in the same edit.
    /// Remote discovery uses it to scope a tool's own id to its host.
    func withID(_ id: UUID, host: String?) -> AgentSession {
        AgentSession(
            id: id,
            tool: tool,
            projectName: projectName,
            projectPath: projectPath,
            status: status,
            startedAt: startedAt,
            lastActivityAt: lastActivityAt,
            pid: pid,
            accountLabel: accountLabel,
            title: title,
            processAlive: processAlive,
            host: host,
            attentionEventID: attentionEventID,
            remoteHome: remoteHome,
            remoteOwner: remoteOwner,
            promptAskedAt: promptAskedAt)
    }

    init(
        id: UUID = UUID(),
        tool: AgentTool,
        projectName: String,
        projectPath: URL? = nil,
        status: SessionStatus,
        startedAt: Date = .now,
        lastActivityAt: Date? = nil,
        pid: pid_t? = nil,
        accountLabel: String? = nil,
        title: String? = nil,
        processAlive: Bool = false,
        host: String? = nil,
        attentionEventID: String? = nil,
        remoteHome: String? = nil,
        remoteOwner: String? = nil,
        promptAskedAt: Date? = nil
    ) {
        self.id = id
        self.tool = tool
        self.projectName = DisplayText.line(projectName)
        self.projectPath = projectPath
        self.status = status.forDisplay
        self.startedAt = startedAt
        self.lastActivityAt = lastActivityAt ?? startedAt
        self.pid = pid
        self.accountLabel = DisplayText.line(accountLabel)
        self.title = DisplayText.line(title)
        self.processAlive = processAlive
        self.host = host
        self.attentionEventID = attentionEventID
        self.remoteHome = remoteHome
        self.promptAskedAt = promptAskedAt
        self.remoteOwner = DisplayText.line(remoteOwner)
    }

    /// What the row's elapsed timer should measure: run length while
    /// active, waiting time otherwise.
    var elapsedAnchor: Date {
        status.isActive ? startedAt : lastActivityAt
    }
}
