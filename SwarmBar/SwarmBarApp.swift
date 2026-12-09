import SwiftUI

@main
struct SwarmBarApp: App {
    @State private var store: SessionStore
    private let hookServer: HookServer
    /// Held for the life of the app. Nil under --mock, which has no remote hosts.
    private let remoteRegistry: RemoteHostRegistry?
    private let remoteSupervisor: RemoteMonitorSupervisor?
    /// The remote hosts wizard's one model, built with the registry above
    /// the first time the wizard opens.
    @State private var remoteWizard: RemoteWizardLauncher

    /// True when XCTest launched this process to host the unit tests. The
    /// test bundle is injected after launch, so this reads the environment
    /// XCTest sets up front rather than looking for a test class.
    static let isUnitTestHost: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
    }()

    init() {
        // A write to a pipe whose reader has already gone raises SIGPIPE,
        // and the default disposition kills the whole menu bar app. Every
        // child SwarmBar writes to can be gone by the time the write lands:
        // the remote helper install runs ssh and immediately pushes 9 KB
        // into its stdin, so a fast failure closes the read end first. With
        // the signal ignored the same case surfaces as EPIPE through the
        // throwing write, which every call site already handles.
        signal(SIGPIPE, SIG_IGN)

        let store = SessionStore()
        _store = State(initialValue: store)
        let hookServer = HookServer(store: store)
        self.hookServer = hookServer
        store.approvalResponder = hookServer
        // The unit tests use this app as their host, so a test run launches
        // it. It must start nothing a running copy owns: binding the hook
        // port, rewriting the installed hook scripts, discarding the remote
        // mirrors, or connecting to the hosts, where its helper version would
        // fight the installed app's. The tests drive what they need directly.
        if Self.isUnitTestHost {
            remoteRegistry = nil
            remoteSupervisor = nil
            _remoteWizard = State(initialValue: RemoteWizardLauncher(makeModel: nil))
            return
        }
        hookServer.start()
        AgentNotifier.prepare()
        // Off the main thread: it reads and may rewrite three small files.
        Task.detached { IntegrationManager.refreshInstalledScripts() }
        // Clicking a banner brings you to the session it is about. The
        // popover cannot be opened programmatically without reaching into
        // MenuBarExtra's private status item, and the terminal is where
        // the agent is waiting anyway.
        AgentNotifier.onClick = { [weak store] id in
            guard let session = store?.sessions.first(where: { $0.id == id }) else {
                FocusLog.log.notice("click: session \(id.uuidString, privacy: .public) is no longer in the store")
                return
            }
            store?.openInTerminal(session)
        }
        store.attentionAlertHandler = { session in
            let defaults = UserDefaults.standard
            let wantsIt: Bool
            let title: String
            let kind: NotificationSounds.Kind
            if case .waitingApproval = session.status {
                wantsIt = (defaults.object(forKey: "notifyApprovals") as? Bool) ?? true
                // Not "wants to run a command": AskUserQuestion also arrives
                // through the permission hook, with the question as the body.
                title = "\(RemoteRowLabel.subject(of: session)) needs your approval"
                kind = .approval
            } else {
                wantsIt = (defaults.object(forKey: "notifyWaiting") as? Bool) ?? false
                title = "\(RemoteRowLabel.subject(of: session)) is waiting on you"
                kind = .waiting
            }
            guard wantsIt else { return }
            let body: String
            switch session.status {
            case .waitingApproval(let prompt): body = ApprovalPreviewText.bannerBody(prompt)
            case .waitingInput(let prompt): body = prompt.isEmpty ? session.tool.label : prompt
            default: return
            }
            Self.postUnlessOnScreen(
                session, title: title, body: body, sound: NotificationSounds.current(for: kind))
        }
        store.idleTurnHandler = { session in
            let defaults = UserDefaults.standard
            guard (defaults.object(forKey: "notifyWaiting") as? Bool) ?? false,
                  case .done(let summary) = session.status else { return }
            Self.postUnlessOnScreen(
                session,
                title: "\(RemoteRowLabel.subject(of: session)) is waiting on you",
                body: summary.isEmpty ? session.tool.label : summary,
                sound: NotificationSounds.current(for: .waiting))
        }
        // Real monitors by default; --mock replays the prototype simulation
        // so the demo mode survives.
        if CommandLine.arguments.contains("--mock") {
            remoteRegistry = nil
            remoteSupervisor = nil
            _remoteWizard = State(initialValue: RemoteWizardLauncher(makeModel: nil))
            Task { await MockSessionMonitor().start(into: store) }
        } else {
            // Every mirror from the previous run is meaningless now: each
            // was filled from a helper stream that ended with that run, so
            // its files would only be reset by the first snapshot anyway.
            // Moved aside at once and deleted in the background; with no
            // mirror there, nothing is created.
            RemoteMirror.discard()
            Task { await ClaudeCodeMonitor().start(into: store) }
            Task { await CodexMonitor().start(into: store) }
            Task { await KimiMonitor().start(into: store) }
            Task { await KimiMonitor.BearCode().start(into: store) }
            Task { await OpenCodeMonitor().start(into: store) }
            Task { await GrokBuildMonitor().start(into: store) }
            Task { await AntigravityMonitor().start(into: store) }
            let registry = RemoteHostRegistry(defaults: .standard)
            let supervisor = RemoteMonitorSupervisor(
                store: store, registry: registry, hookServer: hookServer)
            registry.onChange = { [supervisor] in supervisor.reconcile() }
            store.remoteActions = supervisor
            supervisor.reconcile()
            remoteRegistry = registry
            remoteSupervisor = supervisor
            _remoteWizard = State(initialValue: RemoteWizardLauncher {
                let model = RemoteWizardModel(services: LiveRemoteWizardServices(), registry: registry)
                model.publishCheck = { [weak supervisor] alias, outcome in
                    supervisor?.adopt(outcome, alias: alias)
                }
                return model
            })
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView()
                .environment(store)
                .environment(remoteRegistry)
                .remoteWizardLauncher(remoteWizard)
        } label: {
            MenuBarLabel()
                .environment(store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(store)
                // Nil under --mock, where the Hosts tab says so.
                .environment(remoteRegistry)
                .environment(remoteSupervisor)
                .remoteWizardLauncher(remoteWizard)
        }

        // Opened only through `openRemoteWizard`, from Settings or the
        // popover: never at launch and never restored, since the wizard
        // must not open by itself.
        Window("Add remote hosts", id: RemoteWizardLauncher.windowID) {
            RemoteWizardWindow(launcher: remoteWizard)
                .environment(store)
        }
        .defaultSize(width: 520, height: 560)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
    }
}

extension SwarmBarApp {
    /// Posts a banner unless the user is already looking at that session's
    /// terminal. Off the main thread: finding the tty and asking iTerm2 for
    /// its current tab are both process launches.
    nonisolated static func postUnlessOnScreen(
        _ session: AgentSession, title: String, body: String, sound: AlertSound
    ) {
        let id = session.id, tool = session.tool, path = session.projectPath
        let isLocal = session.host == nil
        Task.detached {
            if isLocal, TerminalFocuser.isSessionOnScreen(sessionID: id, tool: tool, projectPath: path) { return }
            AgentNotifier.post(title: title, body: body, sound: sound, sessionID: id)
        }
    }
}
