import Foundation
import Network

/// Local bridge for agent hooks. Bridge scripts POST their stdin JSON to
/// /hook/<EventName> on SwarmBar's owner-only Unix socket (see
/// UnixHookSocket); most events get an instant empty response, while
/// pending permission requests are held open until the user decides in the
/// popover (or a timeout fails open). The loopback port 127.0.0.1:48620
/// still answers token-carrying requests from bridges installed before the
/// socket. HookListener reads both off the main actor, within fixed
/// limits. Hook events from remote hosts never reach either: each host's
/// RemoteHookRelay hands them to `handleRemote`, which routes them through
/// the same code.
@MainActor
final class HookServer: ApprovalResponding {
    /// Whether the local hook bridge is actually accepting connections.
    /// Config detection alone cannot answer this: the entries can be
    /// installed correctly while another process holds the port.
    enum ServerState: Equatable {
        case starting
        case listening
        case unavailable(String)
    }

    static let port: UInt16 = 48620
    /// Held-decision window. Kept under the hook command's own timeout so
    /// the fail-open path is a clean empty response, not a killed process.
    /// Long on purpose: the popover is a glance-later surface, and once
    /// this expires the prompt can only be answered at the terminal.
    static let decisionHold: Duration = .seconds(345)
    /// Largest hook payload accepted. Well above any real Claude or OpenCode
    /// payload, well under the 512 KB read ceiling in `receive`.
    nonisolated static let maxBodyBytes = 256 * 1024

    private let store: SessionStore
    private var listener: NWListener?
    /// nil means the token could not be persisted; run unauthenticated rather
    /// than dropping every hook event.
    private var tokenForRequests: String?

    /// How the held connection expects its decision encoded: Claude hooks
    /// take the PermissionRequest hookSpecificOutput schema, the OpenCode
    /// plugin takes a bare {"decision": "allow"|"deny"}.
    private enum ApprovalKind {
        case claudeHook
        case openCodePlugin
    }

    /// A request held for the popover to answer, from this Mac's socket or
    /// relayed from a host. Neither the routing nor the popover cares which:
    /// both are answered by `respond`, which ends the request.
    private struct PendingApproval {
        let kind: ApprovalKind
        /// Sends the answer. The callback, where given, hears whether the
        /// answer reached the client; a remote reply's fate is not known
        /// here, so a remote responder never calls it.
        let respond: (Data, ((Bool) -> Void)?) -> Void
        /// True once the client can no longer take an answer.
        let isGone: () -> Bool
        let timeout: Task<Void, Never>
        /// Set for a request relayed from a host: the helper's id for it,
        /// and the host it came from.
        let remote: (rid: String, hostID: UUID)?
    }
    private var pendingApprovals: [UUID: PendingApproval] = [:] {
        didSet {
            // A remote row's buttons depend on whether its request is held,
            // which no view can observe here, so the store carries a signal
            // that moves when the set of relayed holds does.
            let before = Set(oldValue.filter { $0.value.remote != nil }.keys)
            let after = Set(pendingApprovals.filter { $0.value.remote != nil }.keys)
            if before != after { store.remoteHoldRevision &+= 1 }
        }
    }

    /// How long a relayed request stays answerable. Just past the helper's
    /// own 345 s hold, so a row never offers Approve for a request the
    /// helper has already let go, even if its hook_resolved was lost with
    /// the connection. Injectable so tests need not wait it out.
    private let remoteDecisionHold: Duration

    /// Whose agent state tells local hooks apart. This Mac's home, except
    /// in tests, which must never read a real one.
    private let localHome: URL

    init(
        store: SessionStore, remoteDecisionHold: Duration = .seconds(350),
        localHome: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.store = store
        self.remoteDecisionHold = remoteDecisionHold
        self.localHome = localHome
    }

    /// Reads requests off the main actor; set once `start` runs.
    private var hookListener: HookListener?
    private var loopback: NWListener?
    private var ownerSocket: UnixHookSocket?
    /// How long a transport that could not start waits before trying
    /// again, so a process that held the port or socket for a while does
    /// not keep the bridges out for the rest of the session.
    static let retryDelay: Duration = .seconds(5)

    func start() {
        // Must exist before any old bridge script needs it: hand-installed
        // scripts read the file on every run. A token from before the
        // owner-only socket is replaced here, since those bridges sent it
        // in clear to whatever held the port.
        tokenForRequests = HookToken.loadOrCreate()
        let listener = HookListener(
            deliver: { [weak self] delivery in
                Task { @MainActor in self?.route(delivery.request, client: delivery.client) }
            },
            clientGone: { [weak self] in
                Task { @MainActor in self?.dropGonePending() }
            })
        hookListener = listener
        startOwnerSocket(listener)
        // With no persisted token the port would take requests from every
        // account and every web page with no check at all. The owner-only
        // socket, whose peer uid is checked, is the only way in then.
        if tokenForRequests != nil { startLoopback(listener) }
    }

    /// The bridges' way in. Its state is the one Settings shows, since a
    /// bridge that cannot reach it fails open to the agent's own prompt.
    private func startOwnerSocket(_ listener: HookListener) {
        let socket = UnixHookSocket(path: UnixHookSocket.defaultPath)
        do {
            try socket.start(queue: listener.queue) { [weak listener] client in
                listener?.adopt(client, transport: .ownerSocket, token: nil)
            }
            ownerSocket = socket
            store.hookServerState = .listening
        } catch {
            store.hookServerState = .unavailable(String(describing: error))
            retry { $0.startOwnerSocket(listener) }
        }
    }

    /// The loopback port, kept for bridge scripts installed before the
    /// socket existed (refreshInstalledScripts replaces them at launch).
    /// Requests here must carry the hook token.
    private func startLoopback(_ listener: HookListener) {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: Self.port)!
            )
            let tcp = try NWListener(using: parameters)
            let token = tokenForRequests
            tcp.newConnectionHandler = { [weak listener] connection in
                guard let listener else { connection.cancel(); return }
                listener.adopt(NWHookClient(connection), transport: .loopback, token: token)
            }
            tcp.stateUpdateHandler = { [weak self, weak tcp] state in
                guard case .failed = state, let tcp else { return }
                // Port taken. Old bridges cannot be answered until it is
                // free again, so keep trying rather than give up for good.
                tcp.cancel()
                Task { @MainActor in
                    guard let self, self.loopback === tcp else { return }
                    self.loopback = nil
                    self.retry { $0.startLoopback(listener) }
                }
            }
            tcp.start(queue: listener.queue)
            loopback = tcp
        } catch {
            retry { $0.startLoopback(listener) }
        }
    }

    private func retry(_ attempt: @escaping @MainActor (HookServer) -> Void) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.retryDelay)
            guard let self else { return }
            attempt(self)
        }
    }

    // MARK: - Connections

    /// A held hook client went away (process killed, its own timeout fired,
    /// the prompt was answered at the terminal). The row must stop offering
    /// buttons that can no longer answer anything.
    private func dropGonePending() {
        for (sessionID, pending) in pendingApprovals where pending.isGone() {
            dropPending(sessionID: sessionID)
        }
    }

    /// Forgets a held request without answering it, and releases its row.
    private func dropPending(sessionID: UUID) {
        guard let pending = pendingApprovals.removeValue(forKey: sessionID) else { return }
        pending.timeout.cancel()
        store.clearHookOverride(sessionID: sessionID)
    }

    struct Request {
        var path: String
        var accountLabel: String?
        var token: String?
        var body: [String: Any]
    }

    /// Parsing a request either completes, needs more bytes, or is refused.
    /// The distinction matters: `incomplete` means keep receiving, `malformed`
    /// means close the connection rather than route an empty body.
    enum ParseOutcome {
        case complete(Request)
        case incomplete
        case malformed
    }

    /// One request read whole. The server itself reads incrementally,
    /// through HookRequestReader, which this shares its rules with.
    nonisolated static func parseRequest(_ data: Data) -> ParseOutcome {
        var reader = HookRequestReader()
        return reader.append(data)
    }

    // MARK: - Routing

    /// Routes a request read from a NWConnection, as tests drive it.
    func route(_ request: Request, connection: NWConnection) {
        route(request, client: NWHookClient(connection))
    }

    /// Routes a complete request. Its token, where its transport needs
    /// one, was checked by the listener before it got here.
    func route(_ request: Request, client: any HookClient) {
        func finishEmpty() { client.respond(Data("{}".utf8), completion: nil) }
        let event = Self.eventName(fromPath: request.path)
        let body = request.body
        // A hook payload's cwd becomes a session's projectPath, which is handed
        // to the terminal integration. Anything that is not a real directory is
        // dropped rather than displayed.
        let cwd = (body["cwd"] as? String).flatMap {
            TerminalFocuser.isDirectory($0) ? $0 : nil
        }
        let context = HookContext(
            rowID: { $0 },
            // Grok Build imports Claude-compatible hooks from the shared
            // settings and runs them too, so events arriving here are not
            // necessarily Claude Code's.
            tool: { [localHome] in Self.originTool(rawSessionID: $0, home: localHome) },
            cwd: cwd,
            accountLabel: request.accountLabel,
            host: nil,
            // Only Claude honors a held decision response. Kimi's
            // PermissionRequest is observation-only, and Grok 0.2.118
            // treats a timed-out hook as consent, so holding its
            // connection AUTO-APPROVED prompts about 3s in; both get an
            // instant empty response and answer through the terminal.
            mayHold: { kind, tool in kind == .openCodePlugin || tool == .claudeCode },
            release: finishEmpty,
            hold: { [weak self] sessionID, kind in
                self?.holdForDecision(
                    sessionID: sessionID, kind: kind, window: Self.decisionHold,
                    respond: { json, completion in
                        // The completion is the main actor's; the client
                        // calls back from its own queue, so hop back.
                        let done = MainActorCallback(completion)
                        client.respond(json) { delivered in
                            Task { @MainActor in done.call(delivered) }
                        }
                    },
                    isGone: { client.isGone },
                    remote: nil)
            },
            peerAncestry: client.peerAncestry)
        dispatch(event: event, body: body, context: context)
    }

    /// "/hook/PermissionRequest" to "PermissionRequest".
    nonisolated static func eventName(fromPath path: String) -> String {
        path.replacingOccurrences(of: "/hook/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// What differs between a hook that reached this Mac's own socket and
    /// one a host's helper relayed. Everything else, which event moves a
    /// row to which status, is the same code for both, so a remote session
    /// can never drift from a local one in how it reads.
    private struct HookContext {
        /// The row id for the id a tool reported, already mapped through
        /// StableID where the tool's ids are not UUIDs.
        let rowID: (UUID) -> UUID
        /// Which tool a session id belongs to, or nil when that cannot be
        /// told, in which case the event is released and shows nothing.
        let tool: (String) -> AgentTool?
        let cwd: String?
        let accountLabel: String?
        /// The host a row created by this event belongs to.
        let host: String?
        /// Whether a request of this kind from this tool may be held.
        let mayHold: (ApprovalKind, AgentTool) -> Bool
        /// Answers {} where something is waiting on an answer.
        let release: () -> Void
        /// Parks the request for the popover to answer.
        let hold: (UUID, ApprovalKind) -> Void
        /// The processes above the bridge that sent a local request,
        /// nearest first. Empty for remote.
        var peerAncestry: [Int] = []
        /// Records which host process raised a relayed Kimi-family prompt
        /// (RemoteProcessBinding). Nil for local.
        var bindRemoteProcess: ((UUID, AgentTool) -> Void)? = nil
        /// The home a relayed event came from and its owner, for a row it
        /// creates (AgentSession.remoteHome). Nil for local.
        var remoteHome: String? = nil
        var remoteOwner: String? = nil
    }

    /// A tool switched off in Settings shows no row, so a held request
    /// from it could only stall its agent for the whole hold with nothing
    /// on screen to answer. It is answered {} at once instead.
    private func mayHold(_ kind: ApprovalKind, _ tool: AgentTool, _ context: HookContext) -> Bool {
        store.isEnabled(tool) && context.mayHold(kind, tool)
    }

    /// Every path through here calls exactly one of `release` and `hold`,
    /// so no request is ever left without an answer.
    private func dispatch(event: String, body: [String: Any], context: HookContext) {
        let rawSessionID = body["session_id"] as? String
        // Claude and Grok use bare UUIDs; Kimi prefixes ("session_<uuid>"),
        // which map through StableID exactly like KimiMonitor's rows.
        let sessionID = rawSessionID.map {
            context.rowID(UUID(uuidString: $0) ?? StableID.uuid(for: $0))
        }
        let cwd = context.cwd
        // The Kimi family puts sessionTitle on every payload. Several rows
        // routinely share a project name, so this is what distinguishes
        // them. Absent for tools that do not send it, which is fine: the
        // store only overwrites when a real value arrives.
        let sessionTitle = (body["sessionTitle"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        // OpenCode's plugin bridge posts its own event shapes with ses_
        // ids, which map through StableID like the poller's sessions do.
        switch event {
        case "OpenCodePermission":
            handleOpenCodePermission(body, context: context)
            return
        case "OpenCodeReplied":
            if let raw = body["sessionID"] as? String {
                let id = context.rowID(StableID.uuid(for: raw))
                cancelPending(sessionID: id)
                store.clearHookOverride(sessionID: id)
                // Not at the next poll: until then the row went on asking,
                // with its buttons gone, and a host that asked and replied
                // in turn kept it changing height over everyone below it.
                leaveApproval(sessionID: id)
            }
            context.release()
            return
        default:
            break
        }

        guard let sessionID, let rawSessionID, let tool = context.tool(rawSessionID) else {
            context.release()
            return
        }

        func apply(_ status: SessionStatus, sticky: Bool) {
            store.applyHookEvent(
                sessionID: sessionID, tool: tool, status: status, sticky: sticky,
                cwd: cwd, accountLabel: context.accountLabel, title: sessionTitle,
                host: context.host, remoteHome: context.remoteHome, remoteOwner: context.remoteOwner)
        }

        switch event {
        case "PermissionRequest", "PreToolUseHold":
            if context.host == nil, tool == .kimiCode || tool == .bearCode,
               !context.peerAncestry.isEmpty, let cwd {
                // The prompt's own process, so a keystroke answer can only
                // ever reach this session's terminal. Off the main actor:
                // matching the tool's processes runs ps.
                let ancestry = context.peerAncestry
                Task.detached {
                    SessionProcessRegistry.bind(sessionID: sessionID, tool: tool, ancestry: ancestry, cwd: cwd)
                }
            }
            if RemoteProcessBinding.applies(to: tool), let bind = context.bindRemoteProcess {
                // The same for a host: the process the helper found above
                // this prompt's bridge, or no binding at all.
                bind(sessionID, tool)
            }
            let holding = mayHold(.claudeHook, tool, context)
            // The command a row shows beside Approve is the command Approve
            // answers. A request nobody holds cannot be answered from the
            // row, so while one is held it must not replace that text:
            // Approve would then allow a command the person never saw.
            // Only a new hold, which supersedes the old one, changes it.
            if !holding, pendingApprovals[sessionID] != nil {
                context.release()
                return
            }
            let prompt = Self.approvalPrompt(body)
            // This request replaces the row, so an earlier hold for the
            // session can no longer be answered from it. A request held
            // here supersedes that hold itself; one too long to show is
            // not held, so the earlier one is let go now, failing open to
            // the agent's own prompt, instead of waiting out the whole
            // hold with nothing on screen to answer it.
            if holding, !prompt.offersApprove {
                cancelPending(sessionID: sessionID)
            }
            if Self.answersBySelector(tool) {
                // Kimi draws one prompt at a time and announces them all,
                // so the row shows a request only while it is the only
                // one waiting (KimiRequestLedger). A request already
                // settled shows nothing.
                guard let shown = KimiRequests.requested(sessionID, .init(
                    key: KimiRequests.key(body), prompt: prompt,
                    drawn: KimiDrawnRequest(hookBody: body)))
                else {
                    context.release()
                    return
                }
                apply(.waitingApproval(command: shown), sticky: true)
                context.release()
                return
            }
            // Grok records its own prompts in events.jsonl, and sends no
            // hook when one is answered at its terminal, so a pin that
            // never expired kept offering Approve for a prompt long gone.
            // Its pin bridges the gap to the next poll and then yields to
            // what Grok itself records.
            apply(.waitingApproval(command: prompt), sticky: tool != .grokBuild)
            // A request the row cannot show whole is not offered for
            // approval there, so holding it would only keep the agent's
            // own prompt off screen for the whole hold.
            if holding, prompt.offersApprove {
                context.hold(sessionID, .claudeHook)
            } else {
                context.release()
            }

        case "PermissionResult":
            cancelPending(sessionID: sessionID)
            // A Kimi-family session may still have another request waiting,
            // which the terminal draws next.
            if Self.answersBySelector(tool),
               let shown = KimiRequests.resolved(sessionID, key: KimiRequests.key(body)) {
                apply(.waitingApproval(command: shown), sticky: true)
                context.release()
                return
            }
            store.clearHookOverride(sessionID: sessionID)
            leaveApproval(sessionID: sessionID)
            context.release()

        case "PreToolUse":
            apply(.runningTool(activity: "Running \(Self.commandDescription(body))"), sticky: false)
            context.release()

        case "Stop", "SubagentStop":
            if event == "Stop" {
                // Stop only says the turn ended. Let the transcript decide
                // whether it ended with a question or a completed report.
                // Release the working override so the next poll can do so.
                store.clearHookOverride(sessionID: sessionID)
                // A turn that ended is asking nothing.
                KimiRequests.forget(sessionID)
            }
            context.release()

        case "UserPromptSubmit":
            KimiRequests.forget(sessionID)
            apply(.working(activity: "Thinking…"), sticky: false)
            context.release()

        case "SessionEnd":
            KimiRequests.forget(sessionID)
            SessionProcessRegistry.forget(sessionID)
            RemoteProcessBinding.forget(sessionID)
            cancelPending(sessionID: sessionID)
            store.markSessionEnded(sessionID)
            context.release()

        default:
            context.release()
        }
    }

    // MARK: - Relayed from a host

    /// A hook event a host's helper relayed, routed exactly as a local one
    /// with four differences: row ids are scoped to the host and home, the
    /// tool is looked up in the host's mirror, `cwd` is a path on the host
    /// and is kept as given, and holding needs the helper's say-so as well
    /// as this Mac's.
    ///
    /// `held` is the helper's: false means it has already answered {}, so
    /// nothing here may hold the request or reply to it. When it is true and
    /// this Mac declines to hold, `respond` gets {} before this returns, so
    /// the helper lets go at once. That matters most for Grok, which counts
    /// a hook that takes about 3 s as consent.
    func handleRemote(
        event: String, body: [String: Any], accountLabel: String?,
        origin: RemoteHookOrigin, rid: String, held: Bool,
        respond: @escaping (Data, ((Bool) -> Void)?) -> Void
    ) {
        // A follower that reconnects replays every hold still open. The
        // first copy is already answerable, and holding the second would
        // supersede the first by answering it {}.
        if held, pendingApprovals.values.contains(where: { $0.remote?.rid == rid }) { return }

        let release: () -> Void = held ? { respond(Data("{}".utf8), nil) } : {}
        // The host chooses every session id it relays, so one it has not
        // shown before makes a row only while its home and host are under
        // their share (SessionStore.admitsRemoteHookRow). Past that it is
        // let go now, before any row, pin, hold or record is made for it.
        if let local = Self.relayedSessionID(event: event, body: body) {
            let id = RemoteIdentity.sessionID(hostID: origin.hostID, home: origin.home, localID: local)
            guard store.admitsRemoteHookRow(id, host: origin.hostName, home: origin.home) else {
                release()
                return
            }
        }
        let context = HookContext(
            rowID: { RemoteIdentity.sessionID(hostID: origin.hostID, home: origin.home, localID: $0) },
            // A home the mirror refuses cannot say whose session this is,
            // so it is treated as unknown rather than guessed at. The relay
            // reads the answer ahead, off the main actor.
            tool: { raw in origin.tool(forRawSessionID: raw) },
            cwd: body["cwd"] as? String,
            accountLabel: accountLabel,
            host: origin.hostName,
            mayHold: { kind, tool in
                guard held else { return false }
                switch kind {
                case .claudeHook:
                    // Both the transcript state and the process chain must
                    // say Claude. Either one alone has been wrong before.
                    return tool == .claudeCode
                        && origin.peer.contains("claude")
                        && !origin.peer.contains("grok")
                        && !origin.approvalsOff.contains(.claudeCode)
                case .openCodePlugin:
                    return !origin.approvalsOff.contains(.openCode)
                }
            },
            release: release,
            hold: { [weak self] sessionID, kind in
                guard let self else { release(); return }
                self.holdForDecision(
                    sessionID: sessionID, kind: kind, window: self.remoteDecisionHold,
                    respond: respond,
                    isGone: { false },
                    remote: (rid, origin.hostID))
            },
            bindRemoteProcess: { sessionID, tool in
                RemoteProcessBinding.bind(
                    sessionID, hostID: origin.hostID, home: origin.home, agent: origin.agent, tool: tool)
            },
            remoteHome: origin.home,
            remoteOwner: origin.owner)
        dispatch(event: event, body: body, context: context)
    }

    /// The tool's own id for the session a relayed event names, mapped as
    /// `dispatch` maps it, before it is scoped to the host and home. Nil
    /// for an event that names none, which `dispatch` lets go itself.
    nonisolated static func relayedSessionID(event: String, body: [String: Any]) -> UUID? {
        if event == "OpenCodePermission" || event == "OpenCodeReplied" {
            return (body["sessionID"] as? String).map { StableID.uuid(for: $0) }
        }
        return (body["session_id"] as? String).map { UUID(uuidString: $0) ?? StableID.uuid(for: $0) }
    }

    /// The helper says a held request is over: answered from another Mac,
    /// at the terminal, or let go. Nothing is sent back for it, and the row
    /// stops asking, as it does for a local PermissionResult.
    func cancelRemote(rid: String) {
        for (sessionID, pending) in pendingApprovals where pending.remote?.rid == rid {
            dropPending(sessionID: sessionID)
            leaveApproval(sessionID: sessionID)
        }
    }

    /// The prompt was settled somewhere other than this popover, so the
    /// row stops claiming it needs approval rather than waiting a poll.
    private func leaveApproval(sessionID: UUID) {
        store.update(id: sessionID) { session in
            if case .waitingApproval = session.status {
                session.status = .working(activity: "Working…")
            }
        }
    }

    /// A host's relay stopped, or its helper process exited. Its holds are
    /// forgotten without an answer: the helper that held them is gone, so
    /// a reply could only reach a new one that has never heard of them,
    /// and replying to a stopped host would start a helper for it. The row
    /// keeps its prompt, which an agent whose hook lost its helper falls
    /// back to showing in its own terminal; a hold a surviving owner still
    /// has is replayed to the next helper and held again.
    func dropRemote(hostID: UUID) {
        for (sessionID, pending) in pendingApprovals where pending.remote?.hostID == hostID {
            dropPending(sessionID: sessionID)
        }
    }

    /// Whether a decision can still be sent for this row. A row can show an
    /// approval prompt that nothing here is holding, when the helper or
    /// this Mac declined to hold it, and only a held one can be answered
    /// from the popover.
    func isHolding(sessionID: UUID) -> Bool {
        guard let pending = pendingApprovals[sessionID] else { return false }
        return !pending.isGone()
    }

    /// Which tool a hook event came from. Grok Build's Claude-compat layer
    /// runs the same hook commands, and Kimi's own hooks post the same
    /// schema, so check both before assuming Claude Code.
    ///
    /// `home` is whose state to consult: this Mac's for the local hook
    /// server, a host's mirrored home for an event relayed from it.
    ///
    /// Nil for an id that could name a path: Grok's lookup joins the id
    /// onto a directory, and a relayed id is the remote host's to choose,
    /// so one holding a slash or a dot component could reach outside the
    /// mirror. Such an id is no tool's, and above all not Claude's, so it is
    /// never held. Neither is one longer than any file's name: looking for
    /// a quarter of a megabyte of near matches in an index the same account
    /// wrote kept every other hook from that host waiting for minutes.
    nonisolated static func originTool(
        rawSessionID: String,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentTool? {
        guard !rawSessionID.isEmpty, rawSessionID.utf8.count <= Int(NAME_MAX),
              !rawSessionID.contains("/"), !rawSessionID.contains("\0"),
              rawSessionID != ".", rawSessionID != ".."
        else { return nil }
        if rawSessionID.hasPrefix("session_") {
            let indexes: [(String, AgentTool)] = [
                (".kimi-code/session_index.jsonl", .kimiCode),
                (".bearcode/session_index.jsonl", .bearCode),
            ]
            // The tail, as discovery reads it, so a mirrored index whose
            // size the remote host chose is never loaded whole here on the
            // main actor.
            for (path, tool) in indexes {
                if let text = ClaudeCodeMonitor.tail(
                    of: home.appendingPathComponent(path), startingAt: ClaudeCodeMonitor.maxTailBytes),
                   text.contains(rawSessionID) {
                    return tool
                }
            }
        }
        let grokRoot = home.appendingPathComponent(".grok")
        let active = grokRoot.appendingPathComponent("active_sessions.json")
        if let data = BoundedRead.data(of: active),
           let entries = StrictJSONObject.parsed(data) as? [[String: Any]],
           entries.contains(where: { ($0["session_id"] as? String) == rawSessionID }) {
            return .grokBuild
        }
        let sessionsDir = grokRoot.appendingPathComponent("sessions")
        if let cwdDirs = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil) {
            for cwdDir in cwdDirs
            where FileManager.default.fileExists(
                atPath: cwdDir.appendingPathComponent(rawSessionID).path) {
                return .grokBuild
            }
        }
        return .claudeCode
    }

    /// A permission.ask payload from the OpenCode plugin: the full
    /// PermissionRequest (id per_..., sessionID ses_..., permission,
    /// patterns, metadata), the plugin's project directory, and the tool
    /// call the request gates, which is what the row shows and Approve
    /// releases (see `openCodePrompt`).
    private func handleOpenCodePermission(_ body: [String: Any], context: HookContext) {
        guard let rawSessionID = body["sessionID"] as? String else {
            context.release()
            return
        }
        let sessionID = context.rowID(StableID.uuid(for: rawSessionID))
        let prompt = Self.openCodePrompt(body, onHost: context.host != nil)
        let holding = mayHold(.openCodePlugin, .openCode, context)
        // As for Claude: a request nobody holds must not replace a held
        // row's text, and a held one that cannot be shown ends the hold it
        // replaces rather than leaving it stranded.
        if !holding, pendingApprovals[sessionID] != nil {
            context.release()
            return
        }
        if !prompt.offersApprove {
            cancelPending(sessionID: sessionID)
        }
        store.applyHookEvent(
            sessionID: sessionID, tool: .openCode,
            status: .waitingApproval(command: prompt),
            sticky: true, cwd: body["directory"] as? String, accountLabel: nil,
            host: context.host, remoteHome: context.remoteHome, remoteOwner: context.remoteOwner
        )
        if prompt.offersApprove, holding {
            context.hold(sessionID, .openCodePlugin)
        } else {
            context.release()
        }
    }

    /// The tools whose prompts are answered by pressing a numbered option
    /// read off the terminal, which therefore keep a KimiRequestLedger.
    nonisolated static func answersBySelector(_ tool: AgentTool) -> Bool {
        tool == .kimiCode || tool == .bearCode
    }

    /// The one line a "Running …" activity shows while a tool runs. Never
    /// used for an approval, which shows `approvalPrompt` in full.
    static func commandDescription(_ body: [String: Any]) -> String {
        let toolName = body["tool_name"] as? String ?? "tool"
        let input = body["tool_input"] as? [String: Any]
        if toolName == "Bash", let command = input?["command"] as? String {
            return shorten(command)
        }
        if toolName == Self.questionTool, let question = questionText(input) {
            return shorten(question)
        }
        if let path = input?["file_path"] as? String {
            return "\(toolName) \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        return toolName
    }

    /// Claude Code's own question tool. Its questions stand in for the
    /// tool name only for this tool: an agent can put a `questions` field
    /// on any call, and reading it by shape let any tool show a question
    /// where its name and arguments belonged.
    nonisolated static let questionTool = "AskUserQuestion"

    /// Everything a held PermissionRequest allows, for the row to show
    /// before Approve: the whole command for Bash, the questions for the
    /// question tool, and for anything else the tool's name and every
    /// argument it was called with, full paths and URLs included. A call
    /// whose arguments cannot all be shown (`StrictJSONObject.arguments`) is
    /// unreadable, so it is not held and the row offers the terminal; one
    /// with no arguments is its name.
    nonisolated static func approvalPrompt(_ body: [String: Any]) -> ApprovalPrompt {
        let toolName = (body["tool_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "tool"
        var input: [String: Any] = [:]
        if let given = body["tool_input"], !(given is NSNull) {
            guard let arguments = StrictJSONObject.arguments(given) else {
                return .unreadable(
                    "SwarmBar cannot read what this \(toolName) call would do. Review it in the terminal.")
            }
            input = arguments
        }
        if toolName == "Bash", let command = input["command"] as? String {
            // The description, timeout and background flag change nothing
            // about what runs. Anything else might, and is shown after the
            // command: dangerouslyDisableSandbox is what turns a sandboxed
            // command into an unsandboxed one.
            var rest = input
            for key in ["command", "description", "timeout", "run_in_background"] {
                rest.removeValue(forKey: key)
            }
            let extra = ApprovalPrompt.describeArguments(rest)
            return ApprovalPrompt(extra.isEmpty ? command : command + "\n" + extra)
        }
        if toolName == Self.questionTool,
           let questions = input["questions"] as? [[String: Any]] {
            let lines = questions.compactMap {
                ($0["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            if !lines.isEmpty { return ApprovalPrompt(lines.joined(separator: "\n")) }
        }
        return ApprovalPrompt(ApprovalPrompt.describe(
            tool: toolName, arguments: input, acting: ActingArguments.claudeCode))
    }

    /// What Approve on an OpenCode request releases: the tool call the
    /// permission gates, from the call's own input, which the plugin sends
    /// as `call: {sessionID, tool, input}`. For a shell call that is the whole
    /// command and anything else that changes what runs; for any other
    /// tool, its name and every argument.
    ///
    /// Never the permission's patterns or metadata. Patterns are what a
    /// rule matches, not the call: for bash OpenCode keeps only command
    /// names and plain words, dropping redirections, cd, assignments and
    /// expansions, and a generic tool asks with "*". Metadata is the tool's
    /// own summary, and bash sends none. A row built from either showed a
    /// part as the whole, and Approve released the rest. A request without
    /// the call (an older plugin, or one that could not find it), or whose
    /// arguments cannot all be shown, is unreadable, so it is not held and
    /// the row offers the terminal.
    ///
    /// So is one whose call does not say it is the asking session's own.
    /// An id means one call only within its session, and the plugin once
    /// looked calls up by id alone, so a request came with whichever
    /// session's call had used the id last. OpenCode keeps the plugin it
    /// started with, and a host the one last installed there, so that one
    /// can still be running.
    nonisolated static func openCodePrompt(_ body: [String: Any], onHost: Bool = false) -> ApprovalPrompt {
        guard let call = body["call"] as? [String: Any],
              let tool = (call["tool"] as? String).flatMap({ $0.isEmpty ? nil : $0 }),
              var input = StrictJSONObject.arguments(call["input"])
        else {
            return .unreadable(
                "SwarmBar cannot read the exact call OpenCode is asking about. Review it in the terminal.")
        }
        guard call["sessionID"] as? String == body["sessionID"] as? String else {
            return .unreadable(onHost
                ? "This host has SwarmBar's older OpenCode plugin. Review this in the terminal, "
                    + "then set the host up again and restart OpenCode."
                : "OpenCode is still running SwarmBar's older plugin. Review this in the terminal, "
                    + "then restart OpenCode to answer from here.")
        }
        // Taken out of the arguments only once it is known to be a string:
        // removeValue runs before the cast, so removing first dropped an
        // argv array from a prompt still offered as exact. Anything else
        // stays an argument and is described as JSON.
        if openCodeShellTools.contains(tool), let command = input["command"] as? String {
            input.removeValue(forKey: "command")
            // The description and timeout change nothing about what runs.
            // Anything else might (the working directory, the shell, a
            // background flag), and is shown after the command.
            for key in ["description", "timeout"] { input.removeValue(forKey: key) }
            let rest = ApprovalPrompt.describeArguments(input)
            return ApprovalPrompt(rest.isEmpty ? command : command + "\n" + rest)
        }
        return ApprovalPrompt(ApprovalPrompt.describe(
            tool: tool, arguments: input, acting: ActingArguments.openCode))
    }

    /// OpenCode 1's shell tool is "bash"; OpenCode 2 renamed it "shell".
    nonisolated static let openCodeShellTools: Set<String> = ["bash", "shell"]

    /// The first question of an AskUserQuestion call, with a count when
    /// there are more.
    nonisolated static func questionText(_ input: [String: Any]?) -> String? {
        guard let questions = input?["questions"] as? [[String: Any]],
              let first = questions.first,
              let question = (first["question"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !question.isEmpty
        else { return nil }
        return questions.count > 1 ? "\(question) (+\(questions.count - 1) more)" : question
    }

    private nonisolated static func shorten(_ text: String, limit: Int = 80) -> String {
        let flattened = text.replacingOccurrences(of: "\n", with: " ")
        return flattened.count <= limit ? flattened : String(flattened.prefix(limit)) + "…"
    }

    // MARK: - Pending decisions

    private func holdForDecision(
        sessionID: UUID, kind: ApprovalKind, window: Duration,
        respond: @escaping (Data, ((Bool) -> Void)?) -> Void,
        isGone: @escaping () -> Bool,
        remote: (rid: String, hostID: UUID)?
    ) {
        // A newer request for the same session supersedes any stale one.
        cancelPending(sessionID: sessionID)
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled, let self else { return }
            if remote == nil {
                // Fail open: no decision, terminal prompt proceeds as normal.
                self.finishPending(sessionID: sessionID, json: Data("{}".utf8))
            } else {
                // The helper let go at 345 s and answered {} itself, so
                // there is nothing left to reply to. Claude now shows its
                // own prompt, so the row keeps asking, exactly as a local
                // timeout leaves it, and the next poll decides.
                self.pendingApprovals.removeValue(forKey: sessionID)
            }
            // Drop the sticky override too, or the row keeps showing
            // Approve/Deny buttons that can no longer answer anything.
            self.store.clearHookOverride(sessionID: sessionID)
        }
        pendingApprovals[sessionID] = PendingApproval(
            kind: kind, respond: respond, isGone: isGone, timeout: timeout, remote: remote)
    }

    private func finishPending(sessionID: UUID, json: Data) {
        guard let pending = pendingApprovals.removeValue(forKey: sessionID) else { return }
        pending.timeout.cancel()
        pending.respond(json, nil)
    }

    private func cancelPending(sessionID: UUID) {
        finishPending(sessionID: sessionID, json: Data("{}".utf8))
    }

    func resolveApproval(sessionID: UUID, allow: Bool) -> Bool {
        guard let pending = pendingApprovals[sessionID] else { return false }
        if pending.isGone() {
            dropPending(sessionID: sessionID)
            return false
        }
        let decision: [String: Any]
        switch pending.kind {
        case .claudeHook:
            // PermissionRequest decision schema: decision.behavior
            // allow/deny, both verified honored by the CLI.
            let behavior: [String: Any] = allow
                ? ["behavior": "allow"]
                : ["behavior": "deny", "message": "Denied from SwarmBar"]
            decision = [
                "hookSpecificOutput": [
                    "hookEventName": "PermissionRequest",
                    "decision": behavior,
                ],
            ]
        case .openCodePlugin:
            // The plugin relays this through the server's own permission
            // endpoint as respond once/reject.
            decision = ["decision": allow ? "allow" : "deny"]
        }
        let json = (try? JSONSerialization.data(withJSONObject: decision)) ?? Data("{}".utf8)
        pendingApprovals.removeValue(forKey: sessionID)
        pending.timeout.cancel()
        pending.respond(json) { [weak self] delivered in
            guard !delivered else { return }
            Task { @MainActor in
                self?.store.noteApprovalDeliveryFailed(sessionID: sessionID)
            }
        }
        store.clearHookOverride(sessionID: sessionID)
        return true
    }
}

/// A main-actor callback carried through a client's queue and only ever
/// called back on the main actor.
private struct MainActorCallback: @unchecked Sendable {
    private let callback: ((Bool) -> Void)?
    init(_ callback: ((Bool) -> Void)?) { self.callback = callback }
    @MainActor func call(_ value: Bool) { callback?(value) }
}
