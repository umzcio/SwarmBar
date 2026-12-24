import Foundation
import Observation

/// Starts, stops and restarts one monitor per configured remote host as the
/// registry changes, so adding or removing a host takes effect without a
/// relaunch. A removed or renamed host's rows are cleared here because its
/// monitor is cancelled and will never sync again to delete them itself.
///
/// Observable for Settings › Hosts, which shows the result of checking a
/// host again. Only `checks` and `checking` are watched.
@MainActor @Observable
final class RemoteMonitorSupervisor {
    /// Builds a host's monitor and, for a real host, the connection it polls
    /// through. Tests that only watch the supervisor's bookkeeping return a
    /// nil connection.
    typealias Factory = @MainActor (RemoteHost) -> (monitor: any SessionMonitor, connection: RemoteHostConnection?)

    private struct Running {
        let host: RemoteHost
        let task: Task<Void, Never>
        let connection: RemoteHostConnection?
        /// The host's hook relay, which runs and stops with its monitor.
        let relay: Task<Void, Never>?
    }

    /// What checking a host again from Settings found: the wizard's own
    /// assessment, plus what the row needs to say it in words.
    struct HostCheck: Equatable, Sendable {
        var assessment: HostAssessment
        /// The alias and pick it was judged for. A change to either makes
        /// it describe some other host.
        var alias: String
        var watchAs: WatchAs
        /// Who the probe logged in as, for "Just dev". nil when it never
        /// connected.
        var loginUser: String?
        /// The accounts running the agents a login-user host cannot show.
        /// Empty when there are none or the process list was unreadable.
        var hiddenUsers: [String]
        /// Tools with state or a running agent in the view being watched.
        var tools: Set<AgentTool>
        /// Root's installed helper was there, however the host is watched.
        var rootHelper = false
    }

    @ObservationIgnored let store: SessionStore
    @ObservationIgnored let registry: RemoteHostRegistry
    @ObservationIgnored private let factory: Factory
    /// Where relayed hook events go. Nil in tests that only watch the
    /// supervisor's bookkeeping, which then start no relay.
    @ObservationIgnored let hookServer: HookServer?
    /// What a host's helper commands go through when answering. The
    /// connection's own channel, or a recorder in tests.
    @ObservationIgnored var requester: @MainActor (RemoteHostConnection) -> any RemoteRequesting = { $0.channel }
    /// The Grok and Antigravity keystroke switches, which apply to remote
    /// sessions exactly as to local ones. Injectable so tests never read
    /// the real defaults.
    @ObservationIgnored var keystrokeToggles: @MainActor () -> (grok: Bool, antigravity: Bool) = {
        (SessionStore.grokKeystrokesEnabled, SessionStore.antigravityKeystrokesEnabled)
    }
    /// Waits until a snapshot the helper took after this call has reached
    /// the store's rows for the tool, and says whether one did. See
    /// `performAnswer`. A stub in tests, which run no poll.
    @ObservationIgnored var freshState: @MainActor (RemoteHostConnection, AgentTool) async -> Bool = {
        await RemoteMonitorSupervisor.awaitFreshPoll($0, tool: $1)
    }
    /// The owner of the home a row was read from by the newest poll, or
    /// nil for a row no poll read (RemoteHostConnection.readOwners). See
    /// `paneTarget`. A stub in tests, which run no poll.
    @ObservationIgnored var rowOwner: @MainActor (RemoteHostConnection, UUID) -> String? = {
        $0.readOwners[$1]
    }
    /// Sessions with an answer in flight. See `performAnswer`.
    @ObservationIgnored var answering: Set<UUID> = []
    /// Rows, as they were clicked, whose Deny came while an Approve was on
    /// its way. That Approve goes no further, and the Deny is given instead.
    @ObservationIgnored var overruled: [UUID: AgentSession] = [:]
    @ObservationIgnored private var running: [UUID: Running] = [:]
    /// A stopped monitor until it has actually finished, and its mirror is
    /// deleted where that was asked for. Cancel is only a request: a poll in
    /// flight can still be writing the mirror, so a monitor started again
    /// for the same host waits on this rather than sharing the directory
    /// with its predecessor, and a deletion never races a write.
    @ObservationIgnored private var stopping: [UUID: Task<Void, Never>] = [:]

    /// The last check of each host, made only when the user asks. A host
    /// missing here is "Not checked yet", never assumed Ready.
    private(set) var checks: [UUID: HostCheck] = [:]
    /// Hosts being checked right now.
    private(set) var checking: Set<UUID> = []
    /// "Check all again" is running. Set before its first await, so a
    /// second press cannot start a second batch beside it.
    private(set) var checkingAll = false
    /// Probes a host by alias. Injectable so tests never start ssh.
    @ObservationIgnored var prober: @MainActor (String) async -> ProbeRunner.Outcome = { alias in
        guard let runner = RemoteMonitorSupervisor.bundledProbeRunner else {
            return (nil, nil, LiveRemoteWizardServices.helperMissing)
        }
        return await runner.probe(alias: alias)
    }

    /// Built on the first check, so a user who never asks for one never
    /// reads the bundled helper for it.
    private static let bundledProbeRunner: ProbeRunner? =
        HelperInstaller.bundledHelper.map { ProbeRunner(helperSource: $0) }

    /// Each check's assessment, by host id.
    var assessments: [UUID: HostAssessment] { checks.mapValues(\.assessment) }

    init(
        store: SessionStore, registry: RemoteHostRegistry,
        factory: @escaping Factory = defaultFactory, hookServer: HookServer? = nil
    ) {
        self.store = store
        self.registry = registry
        self.factory = factory
        self.hookServer = hookServer
        // A host that answers again proves a "can't connect" check wrong.
        store.remoteReachableHandler = { [weak self] name in self?.dropFailedCheck(hostName: name) }
    }

    /// One ssh helper per host, and a mirror in Caches keyed by the host's
    /// id, which outlives renames and alias changes.
    static let defaultFactory: Factory = { host in
        let connection = RemoteHostConnection(
            host: host,
            channel: SSHChannel(launch: .ssh(alias: host.alias, watchAs: host.watchAs)),
            mirror: RemoteMirror(root: RemoteMirror.root(forHost: host.id)))
        return (RemoteHostMonitor(connection: connection), connection)
    }

    var runningHostIDs: Set<UUID> { Set(running.keys) }

    /// The connection a running host polls through, for answering and
    /// relaying over the same helper.
    func connection(forHostID id: UUID) -> RemoteHostConnection? {
        running[id]?.connection
    }

    /// Rows carry their host's display name, which is unique among hosts.
    func connection(forHostName name: String) -> RemoteHostConnection? {
        running.values.first { $0.host.displayName == name }?.connection
    }

    func reconcile() {
        let wanted = Dictionary(uniqueKeysWithValues: registry.hosts.map { ($0.id, $0) })

        for (id, entry) in running {
            let current = wanted[id]
            if let current, current.isEnabled {
                // Approval toggles are read live, so only a change to what
                // the monitor connects to or how it labels rows restarts it.
                let changed = current.alias != entry.host.alias
                    || current.watchAs != entry.host.watchAs
                    || current.displayName != entry.host.displayName
                guard changed else { continue }
                // The mirror is kept: the new monitor's first snapshot comes
                // from a new helper stream, which resets it anyway.
                stop(id, deletingMirror: false)
            } else {
                // Disabled or removed, the stopped monitor's rows can no
                // longer be trusted, and clearing now also keeps a later
                // removal from finding nothing left to clear. The mirror
                // goes too: it can hold other users' transcripts, and
                // nothing will read it again before a fresh stream would
                // reset it.
                stop(id, deletingMirror: true)
            }
        }
        // A check is about one host as it was picked. Gone, or picked the
        // other way since, it no longer says anything true.
        let staleChecks = checks.filter { id, check in
            wanted[id].map { $0.alias != check.alias || $0.watchAs != check.watchAs } ?? true
        }
        for id in staleChecks.keys { checks.removeValue(forKey: id) }
        // Hosts gone from the registry never start again, so nothing will
        // wait on their stopping tasks. Dropping the reference does not
        // cancel the task; the deletion still runs.
        stopping = stopping.filter { wanted[$0.key] != nil }

        for host in registry.hosts where host.isEnabled && running[host.id] == nil {
            let (monitor, connection) = factory(host)
            let store = store
            let previous = stopping.removeValue(forKey: host.id)
            let task = Task {
                await previous?.value
                await monitor.start(into: store)
            }
            var relay: Task<Void, Never>?
            if let connection, let hookServer {
                let id = host.id, fallback = host.approvalsOff
                let relayer = RemoteHookRelay(
                    connection: connection, hookServer: hookServer,
                    approvalsOff: { [weak registry = self.registry] in
                        registry?.host(id: id)?.approvalsOff ?? fallback
                    },
                    onHelperExited: { [weak store] in store?.noteRemotePanesChanged() })
                relay = Task { await relayer.run() }
            }
            running[host.id] = Running(host: host, task: task, connection: connection, relay: relay)
        }
    }

    // MARK: Checking again

    /// Probes one host the way the wizard does and publishes what it found.
    /// Never on a timer. Hosts not yet added are never probed this way: the
    /// wizard reaches them only when asked.
    func checkAgain(hostID id: UUID) async {
        guard let host = registry.host(id: id), !checking.contains(id) else { return }
        checking.insert(id)
        defer { checking.remove(id) }
        let outcome = await prober(host.alias)
        // Removed, or pointed somewhere else, while the probe ran.
        guard let current = registry.host(id: id), current.alias == host.alias else { return }
        publish(outcome, for: current)
    }

    /// Publishes a look at a host, and keeps with the host what it said of
    /// root's helper: the check itself is gone with the next one that fails,
    /// a change of pick, or the app.
    private func publish(_ outcome: ProbeRunner.Outcome, for host: RemoteHost) {
        let check = Self.check(outcome, alias: host.alias, watchAs: host.watchAs)
        checks[host.id] = check
        guard check.loginUser != nil, host.watchAs == .loginUser,
              check.rootHelper ? host.rootHelper != true : host.rootHelper == nil
        else { return }
        var host = host
        host.rootHelper = check.rootHelper
        registry.upsert(host)
    }

    /// Every host, at most as many at once as the wizard probes.
    func checkAllAgain() async {
        guard !checkingAll else { return }
        checkingAll = true
        defer { checkingAll = false }
        await check(registry.hosts.map(\.id))
    }

    /// Every watched host with no result yet, as Settings › Hosts opens.
    /// They are hosts the user added and SwarmBar stays connected to, so
    /// this reaches nothing new; without it a restart left every row "Not
    /// checked yet" until the user thought to ask.
    func checkUnchecked() async {
        await check(registry.hosts.filter { $0.isEnabled && checks[$0.id] == nil }.map(\.id))
    }

    private func check(_ ids: [UUID]) async {
        await withTaskGroup(of: Void.self) { group in
            var pending = ids[...]
            for _ in 0..<min(ProbeRunner.maxConcurrent, pending.count) {
                let id = pending.removeFirst()
                group.addTask { await self.checkAgain(hostID: id) }
            }
            while await group.next() != nil {
                if let id = pending.popFirst() {
                    group.addTask { await self.checkAgain(hostID: id) }
                }
            }
        }
    }

    // MARK: Removing

    /// What removing a host did on the host itself.
    enum Cleanup: Equatable {
        /// SwarmBar's own files are gone. `kept` names what stayed, such as
        /// a ~/.swarmbar still holding a bridge script Undo never removed.
        /// `rootUnknown` is that root's helper may have too, and that
        /// nothing said.
        case cleaned(kept: [String], rootUnknown: Bool = false)
        /// Another Mac is still watching, so nothing there was touched.
        case shared
        /// Nothing was removed on the host, and why.
        case failed(String)
    }

    /// What is known of root's helper on a host, and of the sudo rule for it.
    enum RootFiles: Equatable {
        /// Never put there, and a look found none.
        case absent
        /// There once, or never looked for, and the last look doesn't say.
        case unknown
        case there
    }

    /// One watched as every user has them. One that was, before it was
    /// switched to the login user, may still: nothing took them off it then.
    func rootFiles(_ host: RemoteHost) -> RootFiles {
        if host.watchAs == .everyUser || checks[host.id]?.rootHelper == true { return .there }
        return host.rootHelper == false ? .absent : .unknown
    }

    /// Whether the last poll heard from the host's helper. One that needs
    /// setup answers too: what it needs is a newer helper, and until it has
    /// one the old helper still runs, and can still delete itself.
    private static func answers(_ reachability: RemoteReachability?) -> Bool {
        switch reachability {
        case .reachable?, .needsSetup?: true
        case .connecting?, .unreachable?, nil: false
        }
    }

    /// Hosts being removed right now.
    private(set) var removing: Set<UUID> = []

    /// Asks the host's helper to delete SwarmBar's own files, then stops
    /// watching the host whatever it said. The helper keeps running until
    /// this Mac hangs up, so the monitor never sees it exit and reinstalls
    /// it in the moment before the host leaves the list. Nil when the host
    /// is gone or already being removed.
    func remove(hostID id: UUID) async -> Cleanup? {
        guard let host = registry.host(id: id), !removing.contains(id) else { return nil }
        removing.insert(id)
        defer {
            registry.remove(id: id)
            removing.remove(id)
        }
        guard host.isEnabled else { return .failed("it wasn't being watched, so it wasn't asked") }
        guard let connection = connection(forHostID: id),
              Self.answers(store.remoteReachability[host.displayName])
        else { return .failed("it couldn't be reached") }
        // Root's own helper answers for itself.
        let rootFiles = host.watchAs == .loginUser ? rootFiles(host) : .absent
        do {
            let reply = try await requester(connection).request("uninstall", [:], timeout: .seconds(30))
            return Self.cleanup(from: reply, watchAs: host.watchAs, rootFiles: rootFiles)
        } catch {
            return .failed("it didn't answer")
        }
    }

    /// The most of an uninstall reply that is read. It names a few paths a
    /// home at most, and it is read on the main actor.
    static let maxCleanupBytes = 1024 * 1024
    /// Where the login user's own helper is, in that user's home.
    nonisolated static let ownHelper = "/.swarmbar/swarmbar-helper"

    /// Pure: the helper's uninstall reply. Only an explicit success counts.
    /// The words and paths in it are the host's, and the note shows them.
    /// Until they are cut for that they may be of any length, so they are
    /// compared by their bytes, and the names in the reply are left to
    /// NSDictionary: a megabyte of combining marks would keep a String's
    /// comparison or hash, and the main actor with it, for twenty seconds.
    ///
    /// `rootFiles` is what is known of root's helper on a host watched as the
    /// login user, from when it was watched as every user. The login user's
    /// helper can't delete that one and says nothing about it, so unless the
    /// reply names it, that is still all there is to know.
    static func cleanup(
        from data: Data, watchAs: WatchAs = .everyUser, rootFiles: RootFiles = .absent
    ) -> Cleanup {
        func ends(_ path: String, in end: String) -> Bool {
            path.utf8.suffix(end.utf8.count).elementsEqual(end.utf8)
        }
        guard data.count <= maxCleanupBytes,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary
        else { return .failed("its reply couldn't be read") }
        guard object["ok"] as? Bool == true else {
            return .failed(DisplayText.line(object["error"] as? String ?? "it refused"))
        }
        if object["shared"] as? Bool == true { return .shared }
        var kept = (object["kept"] as? [NSDictionary] ?? []).compactMap { $0["path"] as? String }
        let named = kept + (object["removed"] as? [String] ?? [])
        // The helper that answered runs from the login user's own home, the
        // first it goes through. A root login's deletes the one in
        // /usr/local/lib and not that one, and says only that its folder is
        // still in use.
        if watchAs == .loginUser, !named.contains(where: { ends($0, in: ownHelper) }),
           let folder = kept.first(where: { ends($0, in: "/.swarmbar") }) {
            kept.append(folder + "/swarmbar-helper")
        }
        let isRootNamed = named.contains { $0.utf8.elementsEqual(HelperLaunch.rootHelperPath.utf8) }
        if rootFiles == .there && !isRootNamed { kept.append(HelperLaunch.rootHelperPath) }
        return .cleaned(kept: kept.map { DisplayText.line($0) }, rootUnknown: rootFiles == .unknown && !isRootNamed)
    }

    /// The wizard's last look at a host it just finished with, taken the
    /// same way a check is, so there is no reason to look again.
    func adopt(_ outcome: ProbeRunner.Outcome, alias: String) {
        guard let host = registry.hosts.first(where: { $0.alias == alias }) else { return }
        publish(outcome, for: host)
    }

    /// Drops a host's check, for when the wizard is about to change the
    /// host and the old verdict would outlive what it describes.
    func forgetCheck(hostID id: UUID) {
        if checks[id] != nil { checks.removeValue(forKey: id) }
    }

    /// The live connection outranks a check that could not make one.
    private func dropFailedCheck(hostName: String) {
        guard let host = registry.hosts.first(where: { $0.displayName == hostName }),
              case .cantConnect? = checks[host.id]?.assessment.status else { return }
        checks.removeValue(forKey: host.id)
    }

    /// Pure: the assessment for this pick, and what the row says about it.
    static func check(_ outcome: ProbeRunner.Outcome, alias: String, watchAs: WatchAs) -> HostCheck {
        let assessment = HostAssessment.assess(
            user: outcome.user, root: outcome.root, failure: outcome.failure, watchAs: watchAs)
        guard let user = outcome.user else {
            return HostCheck(assessment: assessment, alias: alias, watchAs: watchAs, loginUser: nil,
                             hiddenUsers: [], tools: [])
        }
        let agents = user.processesFailed ? [] : user.processes.filter {
            ProbeResult.tool(forProcess: $0.comm) != nil
        }
        let hidden = watchAs == .loginUser
            ? ProbeResult.accounts(running: agents.filter { !$0.isRun(by: user.user) }) : []
        // Watching every user, root's view is the one that counts when there
        // is one. Watching the login user, only that user's agents show.
        let view = watchAs == .everyUser ? (outcome.root ?? user) : user
        var tools = Set(view.tools.values.joined().compactMap(ProbeResult.tool(named:)))
        if !view.processesFailed {
            for process in view.processes where watchAs == .everyUser || process.isRun(by: user.user) {
                if let tool = ProbeResult.tool(forProcess: process.comm) { tools.insert(tool) }
            }
        }
        return HostCheck(assessment: assessment, alias: alias, watchAs: watchAs, loginUser: user.user,
                         hiddenUsers: hidden, tools: tools,
                         rootHelper: user.helper.contains { $0.path == HelperLaunch.rootHelperPath })
    }

    private func stop(_ id: UUID, deletingMirror: Bool) {
        guard let entry = running.removeValue(forKey: id) else { return }
        entry.task.cancel()
        entry.relay?.cancel()
        // Before clearHost, so no hold outlives the rows it was for.
        hookServer?.dropRemote(hostID: id)
        store.clearHost(entry.host.displayName)
        let mirrorRoot = deletingMirror ? entry.connection?.mirror.root : nil
        let previous = stopping[id]
        stopping[id] = Task {
            await previous?.value
            await entry.task.value
            guard let mirrorRoot else { return }
            // Off the main actor: a mirror can hold thousands of files.
            await Task.detached { try? FileManager.default.removeItem(at: mirrorRoot) }.value
        }
    }
}
