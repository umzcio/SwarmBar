import Foundation

/// Everything SwarmBar holds open for one running host: the helper channel,
/// the mirror its snapshots fill, and the last snapshot that was applied in
/// full. The monitor polls through it, and answering and relaying go
/// through the same channel, so a host never has more than one helper
/// process.
@MainActor
final class RemoteHostConnection {
    let host: RemoteHost
    let channel: SSHChannel
    let mirror: RemoteMirror
    /// The newest snapshot applied and synced, whose pids and panes keys
    /// are aimed by. A file it lists may still not be in the mirror as the
    /// host has it (RemoteMirror.behind), so which rows may be answered by
    /// what theirs say is `vouchedSessions`.
    private(set) var lastSnapshot: RemoteSnapshot?
    /// The agents in it whose pane another agent is in as well
    /// (RemoteSnapshot.agentsSharingAPane). Told once a snapshot, since every
    /// row asks each time it is drawn.
    private(set) var agentsSharingAPane: Set<Int> = []
    /// Whether the helper answering on this channel is known to run the
    /// bundled code. A host reads reachable while an out-of-date helper
    /// still answers: a push that failed for a reason other than sudo, or
    /// the wait before the next push. An old helper ignores the press-time
    /// pid and comm check on `keys`, so keystroke answers wait for this.
    /// False until a poll proves otherwise, and again after any gap.
    private(set) var helperIsCurrent = false

    init(host: RemoteHost, channel: SSHChannel, mirror: RemoteMirror) {
        self.host = host
        self.channel = channel
        self.mirror = mirror
    }

    /// Returns whether any process's pane differs from the previous
    /// snapshot's, a pane appearing or vanishing included, or who else is in
    /// it, or which are servers, so the caller can redraw the rows whose
    /// buttons depend on one.
    @discardableResult
    func noteApplied(_ snapshot: RemoteSnapshot) -> Bool {
        let sharing = RemoteSnapshot.agentsSharingAPane(snapshot.processes)
        let changed = sharing != agentsSharingAPane || Self.reach(of: lastSnapshot) != Self.reach(of: snapshot)
        lastSnapshot = snapshot
        agentsSharingAPane = sharing
        return changed
    }

    /// The helper went away or a poll failed. Which pane each process sat
    /// in is only known as of before the gap, and a pane can be closed,
    /// reused or handed to another program while nobody is looking, so no
    /// key is aimed by it until a fresh snapshot lands. Returns whether
    /// there was a snapshot to forget.
    /// The helper that comes back after a gap is unknown until the next
    /// ping, so it is no longer taken to be current either. Returns whether
    /// anything was forgotten.
    @discardableResult
    func noteLost() -> Bool {
        let changed = lastSnapshot != nil || helperIsCurrent || !vouchedSessions.isEmpty
            || !readOwners.isEmpty
        lastSnapshot = nil
        agentsSharingAPane = []
        helperIsCurrent = false
        vouchedSessions = []
        readOwners = [:]
        return changed
    }

    /// Returns whether the flag flipped, so the caller can redraw the rows
    /// whose buttons depend on it.
    @discardableResult
    func noteHelperCurrent(_ current: Bool) -> Bool {
        guard helperIsCurrent != current else { return false }
        helperIsCurrent = current
        return true
    }

    // MARK: - State read after a click

    /// Snapshots asked of the helper so far. Each poll takes the next
    /// number just before it sends its request, so a poll numbered above
    /// a count read at some moment read the host's files after that moment.
    private(set) var snapshotsRequested = 0
    /// Per tool, the number of the newest poll whose rows for that tool
    /// reached the store. A tool a poll could not vouch for keeps its old
    /// rows, so it is not counted as synced by that poll.
    private var syncedThrough: [AgentTool: Int] = [:]
    /// Set by an answer that wants a poll now rather than at the end of the
    /// usual wait. The monitor stops resting for it, and takes it as it polls,
    /// paused or not.
    private(set) var isPollWanted = false

    func noteSnapshotRequested() -> Int {
        snapshotsRequested += 1
        return snapshotsRequested
    }

    /// The Codex, Grok and Antigravity rows whose state files the newest poll
    /// that synced them read, rather than kept from an older mirror copy
    /// (RemoteStateVouch). Set in the same step as `noteSynced`, so the
    /// rows a fresh-state wait sees and this set always come from one poll.
    private(set) var vouchedSessions: Set<UUID> = []

    /// Returns whether the set changed, so the caller can redraw the rows
    /// whose buttons depend on it.
    @discardableResult
    func noteVouched(_ ids: Set<UUID>) -> Bool {
        guard vouchedSessions != ids else { return false }
        vouchedSessions = ids
        return true
    }

    /// The rows the newest poll read and synced, by id, each with the
    /// owner of the home it was read from. A row carried from a home the
    /// poll did not look at, or kept for a tool it could not vouch for,
    /// holds a pid checked against an older process table, which may since
    /// name another user's agent, so it is not here and takes no keys or
    /// reply. Set in the same step as the sync.
    private(set) var readOwners: [UUID: String] = [:]

    /// Returns whether the map changed, so the caller can redraw the rows
    /// whose buttons depend on it.
    @discardableResult
    func noteRead(_ owners: [UUID: String]) -> Bool {
        guard readOwners != owners else { return false }
        readOwners = owners
        return true
    }

    func noteSynced(_ poll: Int, tools: some Sequence<AgentTool>) {
        for tool in tools { syncedThrough[tool] = max(syncedThrough[tool] ?? 0, poll) }
    }

    func syncedThrough(_ tool: AgentTool) -> Int { syncedThrough[tool] ?? 0 }

    func wantPoll() { isPollWanted = true }

    /// Whether a poll was wanted, clearing the request.
    func takePollWanted() -> Bool {
        defer { isPollWanted = false }
        return isPollWanted
    }

    /// Each process an answer could reach, and the pane it does so in, or
    /// none for a server, which takes one itself.
    private static func reach(of snapshot: RemoteSnapshot?) -> [Int: RemotePane?] {
        var reach: [Int: RemotePane?] = [:]
        for process in snapshot?.processes ?? [] where process.pane != nil || process.isServer {
            reach.updateValue(process.pane, forKey: process.pid)
        }
        return reach
    }
}
