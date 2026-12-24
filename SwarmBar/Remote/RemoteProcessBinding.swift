import Foundation
import Synchronization

/// Which process on a host a remote Kimi Code or BearCode session's prompt
/// came from: the remote form of SessionProcessRegistry.
///
/// Discovery can only match their processes to sessions by working
/// directory, and a session that died at its prompt kept its pinned row.
/// With another session of the tool alive in the same directory, the dead
/// row could carry the live process's pid, and Approve on it typed into the
/// live session's prompt: a request the person never saw.
///
/// The hook that raises a prompt proves the process instead. The helper
/// reads the bridge's peer off its socket, walks up to the nearest agent,
/// and relays that agent's pid and start time with the PermissionRequest
/// (peer_agent in swarmbar-helper.py). A keystroke answer then goes only
/// to that process, and only while the host's process table still shows
/// it with the same start time. A helper from before that relays no
/// process, so nothing is bound and the row only says to answer at the
/// terminal.
enum RemoteProcessBinding {
    /// The agent process a relayed hook came from, as the helper named it.
    struct Agent: Equatable, Sendable {
        var pid: Int
        var name: String
        /// The helper's process_start token, compared only with another.
        var start: String
    }

    struct Bound: Equatable, Sendable {
        var hostID: UUID
        /// The remote home the session's id is scoped to. Only a process
        /// its owner runs can be this session's.
        var home: String
        var agent: Agent
        /// Set once a full process table from the host no longer shows the
        /// process, so its pinned prompt can go.
        var gone = false
    }

    private static let table = Mutex<[UUID: Bound]>([:])

    /// The process names the helper gives each member of the family.
    nonisolated static func names(for tool: AgentTool) -> [String] {
        switch tool {
        case .kimiCode: KimiMonitor.processNames
        case .bearCode: [KimiMonitor.BearCode.processName]
        default: []
        }
    }

    /// The tools whose remote rows are bound this way.
    nonisolated static func applies(to tool: AgentTool) -> Bool {
        tool == .kimiCode || tool == .bearCode
    }

    /// A relayed event's `agent`, or nil when it is missing or not in the
    /// shape the helper sends.
    nonisolated static func agent(from value: Any?) -> Agent? {
        guard let object = value as? [String: Any],
              let pid = object["pid"] as? Int, pid > 1,
              let name = object["name"] as? String,
              let start = object["start"] as? String, !start.isEmpty, start.count <= 64
        else { return nil }
        return Agent(pid: pid, name: name, start: start)
    }

    /// Binds a session to the process that raised its prompt, or forgets
    /// any earlier binding when the prompt names no process of this tool:
    /// a new prompt from an unknown process must not leave keys aimed at
    /// an old one. A process holds one session at a time, so a session it
    /// raised earlier (before /new, say) loses its binding.
    ///
    /// Only a session of the same home loses it. A process runs as one
    /// user and holds sessions of that user's home alone, so a prompt from
    /// another home naming it (another account's broker, say) proves
    /// nothing about it, and must not take the buttons off its own row.
    nonisolated static func bind(
        _ id: UUID, hostID: UUID, home: String, agent: Agent?, tool: AgentTool
    ) {
        table.withLock { table in
            guard let agent, names(for: tool).contains(agent.name) else {
                table.removeValue(forKey: id)
                return
            }
            for (other, bound) in table
            where other != id && bound.hostID == hostID && bound.home == home && bound.agent == agent {
                table.removeValue(forKey: other)
            }
            table[id] = Bound(hostID: hostID, home: home, agent: agent)
        }
    }

    nonisolated static func forget(_ id: UUID) {
        _ = table.withLock { $0.removeValue(forKey: id) }
    }

    nonisolated static func bound(_ id: UUID) -> Bound? {
        table.withLock { $0[id] }
    }

    /// The bound process's record in a host's process table while it is
    /// still that process: same pid, one of the tool's own names, the
    /// start time recorded when it was bound, and run by the owner of the
    /// session's home as the same snapshot's `homes` names it. Nil for a
    /// session never bound, one bound on another host, a home the snapshot
    /// does not list, and a record that carries no start time to compare,
    /// as from a helper that predates it.
    ///
    /// The owner check is what keeps one account's relayed prompt from
    /// aiming keys at another's: a pid and start time of any process are
    /// readable by everyone on the host, so an unprivileged user's broker
    /// could name root's Kimi beside a request of their own.
    nonisolated static func record(
        for id: UUID, hostID: UUID, tool: AgentTool,
        in processes: [RemoteProcessRecord], homes: [RemoteHome]
    ) -> RemoteProcessRecord? {
        guard let bound = bound(id), bound.hostID == hostID, !bound.gone,
              let owner = homes.first(where: { $0.path.utf8.elementsEqual(bound.home.utf8) })?.user
        else { return nil }
        return processes.first {
            $0.pid == bound.agent.pid && names(for: tool).contains($0.comm)
                && $0.started == bound.agent.start && $0.isRun(by: owner)
        }
    }

    /// Marks every binding on this host whose process the table no longer
    /// shows: its pid is missing, or now names a process with another start
    /// time or name. Only a table the helper read in full can say that, so
    /// call it only when its ps did not fail. A record without a start time
    /// says nothing either way, and nor does the table about a binding in
    /// one of `frozenHomes`, whose user's processes the helper left out.
    nonisolated static func noteProcesses(
        hostID: UUID, _ processes: [RemoteProcessRecord], frozenHomes: Set<String> = []
    ) {
        table.withLock { table in
            for (id, bound) in table
            where bound.hostID == hostID && !bound.gone && !frozenHomes.contains(bound.home) {
                guard let record = processes.first(where: { $0.pid == bound.agent.pid }) else {
                    table[id]?.gone = true
                    continue
                }
                if record.comm != bound.agent.name
                    || (record.started != nil && record.started != bound.agent.start) {
                    table[id]?.gone = true
                }
            }
        }
    }

    /// Whether a session was bound to a process its host has since shown
    /// to be gone. A session never bound is not known to be gone.
    nonisolated static func isGone(_ id: UUID) -> Bool {
        bound(id)?.gone == true
    }
}
