import ServiceManagement
import SwiftUI

/// Settings in the System Settings idiom: toolbar tabs for General
/// (behavior), Providers (per-tool approval wiring), Notifications (alerts
/// when an agent needs you), and Hosts (remote hosts watched over ssh).
struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsTab()
                .tabItem { Label("General", systemImage: "gearshape") }
            ProvidersSettingsTab()
                .tabItem { Label("Providers", systemImage: "circle.hexagongrid") }
            NotificationSettingsTab()
                .tabItem { Label("Notifications", systemImage: "bell.badge") }
            HostsSettingsTab()
                .tabItem { Label("Hosts", systemImage: "server.rack") }
        }
        .frame(width: 440)
        .background(
            // Esc closes the window, as it should for a utility panel.
            Button("") { NSApp.keyWindow?.close() }
                .keyboardShortcut(.cancelAction)
                .hidden()
        )
    }
}

// MARK: - General

struct GeneralSettingsTab: View {
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @AppStorage("compactRows") private var compactRows = false
    @AppStorage("popoverScale") private var popoverScale = PopoverScale.medium.rawValue
    @AppStorage("doubleClickOpensTerminal") private var doubleClickOpensTerminal = true
    /// Sparkle owns checking, downloading, installing and relaunching.
    /// The hand-rolled checker this replaces could only ever open a link,
    /// which meant every update was a manual download.
    @State private var updater = SwarmUpdater()

    var body: some View {
        SettingsCardList {
            SettingsCard {
                HStack(spacing: 11) {
                    Image(nsImage: SwarmGlyphRenderer.solid())
                        .renderingMode(.template)
                        .resizable()
                        .frame(width: 26, height: 26)
                        .foregroundStyle(.secondary)
                        .padding(1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SwarmBar")
                            .font(.system(size: 13, weight: .semibold))
                        Text(versionLine)
                            .font(.system(size: 11.5))
                            .foregroundStyle(versionStyle)
                    }
                    Spacer(minLength: 12)
                    Button("Check for updates") { updater.checkForUpdates() }
                        .controlSize(.small)
                        .disabled(!updater.canCheckForUpdates)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
            }
            .padding(.bottom, 12)

            SettingsCard {
                SettingsToggleRow(
                    symbol: "power",
                    title: "Launch at login",
                    detail: "Start SwarmBar when you sign in",
                    isOn: $launchAtLogin
                )
                .onChange(of: launchAtLogin) { _, enable in
                    do {
                        if enable {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
                SettingsDivider()
                SettingsToggleRow(
                    symbol: "rectangle.compress.vertical",
                    title: "Compact rows",
                    detail: "Single-line sessions in the popover",
                    isOn: $compactRows
                )
                SettingsDivider()
                SettingsPickerRow(
                    symbol: "textformat.size",
                    title: "Text size",
                    detail: "Scales the whole popover, not just the text"
                ) {
                    Picker("", selection: $popoverScale) {
                        ForEach(PopoverScale.allCases) { scale in
                            Text(scale.label).tag(scale.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    // The control's own width (188pt on macOS 27). A fixed
                    // frame narrower than that does not shrink it, it lets it
                    // spill past the card's edge.
                    .fixedSize()
                }
                SettingsDivider()
                SettingsToggleRow(
                    symbol: "cursorarrow.click.2",
                    title: "Double-click opens Terminal",
                    detail: "Jump to a session's terminal from its row",
                    isOn: $doubleClickOpensTerminal
                )
            }
        }
    }

    private var versionLine: String {
        "Version \(SwarmUpdater.currentVersion) (\(SwarmUpdater.currentBuild))"
    }

    private var versionStyle: AnyShapeStyle { AnyShapeStyle(.secondary) }
}

// MARK: - Providers

struct ProvidersSettingsTab: View {
    @Environment(SessionStore.self) private var store
    @State private var manager = IntegrationManager()

    private static let bridgeTools: [AgentTool] = [.claudeCode, .kimiCode, .bearCode, .openCode]
    private static let builtInTools: [AgentTool] = [.codex, .grokBuild, .antigravity]

    var body: some View {
        SettingsCardList {
            SettingsCard {
                HStack(spacing: 11) {
                    Image(systemName: bridgeSymbol)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(bridgeTint)
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.06), in: .rect(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hook bridge")
                            .font(.system(size: 13, weight: .semibold))
                        Text(bridgeDetail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 12)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
            }
            .padding(.bottom, 12)

            SettingsGroupLabel("Approval bridges")
            SettingsCard {
                ForEach(Array(Self.bridgeTools.enumerated()), id: \.element) { index, tool in
                    if index > 0 { SettingsDivider() }
                    IntegrationRow(tool: tool, manager: manager)
                }
            }

            SettingsGroupLabel("Built in")
                .padding(.top, 12)
            SettingsCard {
                ForEach(Array(Self.builtInTools.enumerated()), id: \.element) { index, tool in
                    if index > 0 { SettingsDivider() }
                    IntegrationRow(tool: tool, manager: manager)
                }
            }

            Text("Applies to new sessions. Agents already running keep the hooks they started with. Configs are backed up beside the original before the first change.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 6)
                .padding(.top, 10)
        }
        .onAppear { manager.refresh() }
    }

    private var bridgeSymbol: String {
        if case .listening = store.hookServerState { return "antenna.radiowaves.left.and.right" }
        return "exclamationmark.triangle"
    }

    private var bridgeTint: Color {
        if case .listening = store.hookServerState { return .secondary }
        return .orange
    }

    private var bridgeDetail: String {
        switch store.hookServerState {
        case .starting:    "Starting up"
        case .listening:   "Listening for this Mac's agents"
        case .unavailable(let reason):
            "Not listening, so remote approve and deny will not reach your agents. \(reason)"
        }
    }
}

private struct IntegrationRow: View {
    @Environment(SessionStore.self) private var store
    let tool: AgentTool
    let manager: IntegrationManager

    @AppStorage("grokKeystrokeAnswers") private var grokKeystrokes = true
    @AppStorage("antigravityKeystrokeAnswers") private var antigravityKeystrokes = true
    @State private var hovering = false

    var body: some View {
        let state = manager.states[tool] ?? .toolMissing
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                ToolChip(tool: tool, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tool.label)
                        .font(.system(size: 13, weight: .semibold))
                    Text(detail(state))
                        .font(.system(size: 11.5))
                        .foregroundStyle(detailStyle(state))
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                control(state)
            }
            if tool == .openCode, let notice = manager.openCodeOrderNotice {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: notice)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if manager.canRestoreOpenCodeOrder {
                        Button("Restore order") { manager.restoreOpenCodeOrder() }
                            .controlSize(.small)
                    }
                }
                // Under the tool's name: the chip's width and its spacing.
                .padding(.leading, 39)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(hovering ? AnyShapeStyle(.white.opacity(0.03)) : AnyShapeStyle(.clear))
        .opacity(state == .toolMissing ? 0.45 : 1)
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private func control(_ state: IntegrationManager.InstallState) -> some View {
        switch state {
        case .toolMissing:
            EmptyView()
        default:
            // One switch, and it means what the row implies: show this
            // tool. For a tool with a bridge it installs or removes that
            // as well, which is ALL it used to do. That is why switching
            // Claude Code off pulled its hooks and left every Claude row
            // sitting in the popover.
            Toggle("", isOn: Binding(
                get: { store.isEnabled(tool) },
                set: { on in
                    store.setToolEnabled(tool, on)
                    if state != .noSetupNeeded { manager.setEnabled(tool, on) }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .tint(.orange)
            .help(state == .noSetupNeeded
                  ? "Show \(tool.label) sessions in SwarmBar"
                  : "Show \(tool.label) sessions, and install its approval bridge")
        }
    }

    /// What the channel is, plus whether it is currently wired up.
    ///
    /// This used to describe the channel only, on the reasoning that
    /// restating the switch is redundant. It is not: the switch was the
    /// single piece of feedback a toggle produced, the text was identical
    /// either way, and turning a bridge off looked like nothing had
    /// happened. That is what "disabling a hook does not work" turned out
    /// to be, with the write itself working correctly all along.
    private func detail(_ state: IntegrationManager.InstallState) -> String {
        if case .failed(let message) = state { return message }
        if state == .toolMissing { return "Not installed on this Mac" }
        guard store.isEnabled(tool) else { return "Hidden from the popover" }
        return channel
    }

    private var channel: String {
        switch tool {
        case .claudeCode: return "Hook bridge in settings.json, held decisions"
        case .kimiCode:   return "Hooks in config.toml, answers on screen"
        case .bearCode:   return "Hooks in config.toml, answers on screen"
        case .openCode:   return "Plugin inside the opencode server"
        case .codex:      return "Reads the session log, answers through its server or hotkeys"
        case .antigravity:
            return antigravityKeystrokes
                ? "Reads the conversation database, answers on screen"
                : "Reads the conversation database, focus only"
        case .grokBuild:
            return grokKeystrokes
                ? "Answers by typing into the terminal"
                : "Focus only: buttons open the terminal"
        }
    }

    private func detailStyle(_ state: IntegrationManager.InstallState) -> AnyShapeStyle {
        if case .failed = state { return AnyShapeStyle(.orange) }
        return AnyShapeStyle(.secondary)
    }
}

// MARK: - Notifications

struct NotificationSettingsTab: View {
    @AppStorage("notifyApprovals") private var notifyApprovals = true
    @AppStorage("notifyWaiting") private var notifyWaiting = false
    @AppStorage("notifySound") private var notifySound = true
    @AppStorage(NotificationSounds.Kind.approval.defaultsKey) private var approvalSound = ""
    @AppStorage(NotificationSounds.Kind.waiting.defaultsKey) private var waitingSound = ""
    @State private var systemAllows: Bool?
    @State private var soundOptions = NotificationSounds.installedOptions()

    var body: some View {
        SettingsCardList {
            // These three switches say what SwarmBar will send. macOS
            // decides whether anything is sent at all, and when it says no
            // it does so silently: the switches stay on, and nothing ever
            // arrives. This app shipped in exactly that state, so the
            // permission is stated here rather than left to be discovered.
            if systemAllows == false {
                SettingsCard {
                    HStack(spacing: 11) {
                        Image(systemName: "bell.slash")
                            .foregroundStyle(.orange)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("macOS is blocking notifications")
                                .font(.system(size: 13, weight: .semibold))
                            Text("The switches below have no effect until SwarmBar is allowed in System Settings.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("Open") { AgentNotifier.openSystemSettings() }
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 11)
                }
            }

            SettingsCard {
                SettingsToggleRow(
                    symbol: "exclamationmark.circle",
                    symbolTint: .orange,
                    title: "Approval requests",
                    detail: "Notify when an agent asks permission",
                    isOn: $notifyApprovals
                )
                SettingsDivider()
                SettingsToggleRow(
                    symbol: "bubble.left",
                    symbolTint: .blue,
                    title: "Waiting on you",
                    detail: "Notify when an agent asks a question",
                    isOn: $notifyWaiting
                )
                SettingsDivider()
                SettingsToggleRow(
                    symbol: "speaker.wave.2",
                    title: "Sound",
                    detail: "Play a sound with notifications",
                    isOn: $notifySound
                )
                SettingsDivider()
                soundRow(
                    title: "Approval sound",
                    detail: "Plays when an agent asks permission",
                    tint: .orange,
                    choice: $approvalSound,
                    isEnabled: notifySound && notifyApprovals
                )
                SettingsDivider()
                soundRow(
                    title: "Waiting sound",
                    detail: "Plays when an agent asks a question",
                    tint: .blue,
                    choice: $waitingSound,
                    isEnabled: notifySound && notifyWaiting
                )
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // The name matters: macOS holds on to a sound by its path, so a
                // file replaced under the same name stays silent or stale until
                // NotificationCenter restarts, while the preview here sounds fine.
                Text("To use your own sound, add an AIFF, WAV or CAF file under 30 seconds to your Sounds folder. If you replace a sound, give the new file a new name.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Open folder") { NotificationSounds.openUserFolder() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 6)
            .padding(.top, 10)

            Text("A session posts once when it starts needing you, not on every poll.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 6)
                .padding(.top, 10)
        }
        // Asked every time the pane opens, not cached at launch: the user
        // can grant or revoke this in System Settings while SwarmBar runs,
        // and the whole point of the row is to be right.
        .task { systemAllows = await AgentNotifier.isAllowed() }
        // Coming back from Finder is how a newly added sound arrives.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            soundOptions = NotificationSounds.installedOptions()
        }
    }

    private func soundRow(
        title: String, detail: String, tint: Color, choice: Binding<String>, isEnabled: Bool
    ) -> some View {
        // A saved sound whose file is gone shows as Default, which is what
        // the alert will actually play.
        let selection = Binding<String>(
            get: { soundOptions.contains { $0.name == choice.wrappedValue } ? choice.wrappedValue : "" },
            set: { name in
                choice.wrappedValue = name
                if let option = soundOptions.first(where: { $0.name == name }) {
                    NotificationSounds.preview(option)
                }
            })
        return HStack(spacing: 11) {
            Image(systemName: "music.note")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.06), in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Picker(title, selection: selection) {
                Text("Default").tag("")
                Divider()
                ForEach(soundOptions) { option in
                    Text(option.name).tag(option.name)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .opacity(isEnabled ? 1 : 0.5)
        .disabled(!isEnabled)
    }
}

// MARK: - Shared pieces

// The card, its group label, divider and toggle row are internal because the
// remote hosts wizard is built from them too, so the two windows read as one
// app. The card list is internal for the Hosts tab, which has its own file.

struct SettingsCardList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(16)
        .frame(width: 440, alignment: .leading)
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(.white.opacity(0.045), in: .rect(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.white.opacity(0.07), lineWidth: 1)
            )
    }
}

struct SettingsGroupLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title.uppercased())
            .font(.caption.weight(.bold))
            .kerning(0.7)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
    }
}

struct SettingsDivider: View {
    var body: some View {
        Divider()
            .overlay(.white.opacity(0.06))
            .padding(.leading, 54)
    }
}

/// Same shape as `SettingsToggleRow`, with an arbitrary control on the
/// trailing edge instead of a switch.
private struct SettingsPickerRow<Control: View>: View {
    let symbol: String
    var symbolTint: Color = .secondary
    let title: String
    let detail: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(symbolTint)
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.06), in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
    }
}

struct SettingsToggleRow: View {
    let symbol: String
    var symbolTint: Color = .secondary
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(symbolTint)
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.06), in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .tint(.orange)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
    }
}
