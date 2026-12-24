/// One conformer per tool. Each discovers live sessions and streams
/// status changes into the store.
@MainActor
protocol SessionMonitor {
    func start(into store: SessionStore) async
}

/// What a monitor's loop last read, for a pass that did not look. The rows
/// are synced from it again rather than left alone, so whatever only a sync
/// lets go of (a hook's status past its grace) still goes.
struct LastReading {
    private let tool: AgentTool
    private var sessions: [AgentSession] = []
    private var looked = true

    init(tool: AgentTool) {
        self.tool = tool
    }

    /// The sessions to sync after a pass that found `found`, which is nil
    /// when it did not look.
    mutating func updated(by found: [AgentSession]?) -> [AgentSession] {
        if found == nil, looked {
            SwarmLog.log("SwarmBar: \(tool.label) sessions keep their last reading: "
                + "what they are kept in could not be read in full")
        }
        looked = found != nil
        sessions = found ?? sessions
        return sessions
    }
}
