import ServiceManagement
import SwiftUI

struct PopoverRootView: View {
    @Environment(SessionStore.self) private var store
    @AppStorage("popoverScale") private var scaleSetting = PopoverScale.medium.rawValue

    private var scale: CGFloat { PopoverScale.stored(scaleSetting).factor }

    /// What a scroll bar that is always shown takes from the width of the
    /// list. Every row gives it up whether or not there is one just now: the
    /// bar comes and goes with any row at all, a host's included, and each
    /// time the buttons at the end of every compact row moved.
    private var gutter: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    // MenuBarExtra windows size to their content's ideal height, which
    // collapses a ScrollView to zero; measure the content instead.
    @State private var contentHeight: CGFloat = 100

    // Nil under --mock, which never shows the remote hosts hint.
    @Environment(RemoteHostRegistry.self) private var registry: RemoteHostRegistry?
    @Environment(\.openRemoteWizard) private var openRemoteWizard
    @State private var candidateAliases = 0

    var body: some View {
        // Drilling in replaces the list rather than opening a second window.
        // The target lives on the store because the rows that open it are two
        // layers down, and threading a closure through would be noisier than
        // one observable field.
        Group {
            if let id = store.replyingTo,
               let session = store.sessions.first(where: { $0.id == id }) {
                ReplyComposer(session: session) { store.replyingTo = nil }
                    // Closed, or its session is gone: the list comes back
                    // under a pointer that was on Send or Back.
                    .onDisappear { store.noteRowsMoved() }
            } else {
                sessionList
            }
        }
        .environment(\.swarmScale, scale)
        .task {
            guard registry != nil else { return }
            candidateAliases = await RemoteHostCandidateCache.shared.count()
        }
    }

    private var sessionList: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                PopoverHeader()
                NotificationsBlockedNotice()
            }
            // The notice comes and goes, and every row with it.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                if old != new { store.noteRowsMoved() }
            }

            ScrollView {
                VStack(spacing: 0) {
                    if store.visibleCount == 0 {
                        VStack(spacing: 6) {
                            Text("No agent sessions")
                                .swarmFont(.body)
                                .foregroundStyle(.tertiary)
                            if let registry, RemoteHostHint.shouldShow(
                                visibleSessions: store.visibleCount,
                                configuredHosts: registry.hosts.count,
                                candidateAliases: candidateAliases) {
                                VStack(spacing: 2) {
                                    Text("Running agents on other machines?")
                                        .swarmFont(.body)
                                        .foregroundStyle(.tertiary)
                                    Button("Set up remote hosts") { openRemoteWizard(.fresh) }
                                        .buttonStyle(.link)
                                        .swarmFont(.body)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        if !store.attention.isEmpty {
                            SessionSection(
                                title: "Needs you",
                                emphasis: .attention,
                                sessions: store.attention
                            )
                        }
                        if !store.active.isEmpty {
                            if !store.attention.isEmpty { Divider().padding(.top, 6) }
                            SessionSection(
                                title: "Active",
                                emphasis: .normal,
                                sessions: store.active
                            )
                        }
                        if !store.recent.isEmpty {
                            if !store.attention.isEmpty || !store.active.isEmpty {
                                Divider().padding(.top, 6)
                            }
                            SessionSection(
                                title: "Recent",
                                emphasis: .normal,
                                sessions: store.recent
                            )
                        }
                    }
                }
                .padding(.bottom, 6)
                .frame(maxWidth: 380 * scale - gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    contentHeight = height
                }
            }
            .frame(height: min(contentHeight, 480 * scale))
            // A list scrolled to its end that gets shorter slides down, every
            // row of it, even when what went was below them all. Scrolling by
            // hand moves the offset and leaves the reach alone.
            .onScrollGeometryChange(for: ListScroll.self) { geometry in
                ListScroll(
                    offset: geometry.contentOffset.y,
                    reach: max(0, geometry.contentSize.height - geometry.containerSize.height))
            } action: { old, new in
                if new.reach < old.reach, new.offset > new.reach { store.noteRowsMoved() }
            }

            PopoverFooter()
        }
        .frame(width: 380 * scale)
    }
}

/// How far down the list is scrolled, and the furthest it can be.
private struct ListScroll: Equatable {
    let offset: CGFloat
    let reach: CGFloat
}

struct PopoverHeader: View {
    @Environment(SessionStore.self) private var store
    @AppStorage("compactRows") private var compact = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("SwarmBar")
                    .swarmFont(.title)
                SummaryLine()
            }
            Spacer()
            HStack(spacing: 4) {
                HeaderIconButton(
                    symbol: "list.dash",
                    active: compact,
                    help: compact ? "Comfortable view" : "Compact view"
                ) { compact.toggle() }
                HeaderIconButton(
                    symbol: store.isPaused ? "play.fill" : "pause.fill",
                    tint: store.isPaused ? .orange : nil,
                    help: store.isPaused ? "Resume all agents" : "Pause all agents"
                ) { store.pauseAll() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 11)
    }
}

struct HeaderIconButton: View {
    @Environment(\.swarmScale) private var scale
    let symbol: String
    var active: Bool = false
    var tint: Color? = nil
    let help: String
    let action: () -> Void

    init(symbol: String, active: Bool = false, tint: Color? = nil,
         help: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.active = active
        self.tint = tint
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .swarmFont(.icon)
                .frame(width: 26 * scale, height: 26 * scale)
        }
        .buttonStyle(HeaderIconStyle(active: active, tint: tint))
        .help(help)
        // Icon-only, so it needs a spoken name as well as a tooltip. The
        // help text already describes the action it will perform, which is
        // what a label should say.
        .accessibilityLabel(help)
    }
}

/// The header's icon buttons get the footer's feedback: a highlight under
/// the pointer and a firmer one the instant they are pressed. An active
/// toggle keeps its own fill, which hover and press build on.
private struct HeaderIconStyle: ButtonStyle {
    let active: Bool
    let tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        Appearance(configuration: configuration, active: active, tint: tint)
    }

    private struct Appearance: View {
        let configuration: Configuration
        let active: Bool
        let tint: Color?
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let rest = active ? 0.14 : 0
            let fill = configuration.isPressed ? rest + 0.13 : hovering ? rest + 0.07 : rest
            configuration.label
                .foregroundStyle(tint.map(AnyShapeStyle.init)
                                 ?? (active || hovering || configuration.isPressed
                                     ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
                .background(.primary.opacity(fill), in: .rect(cornerRadius: 7))
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .contentShape(.rect(cornerRadius: 7))
                .onHover { hovering = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }
}

struct SummaryLine: View {
    @Environment(SessionStore.self) private var store

    var body: some View {
        summary
            .swarmFont(.body)
            .foregroundStyle(.secondary)
    }

    private var summary: Text {
        let count = store.visibleCount
        let base = Text("\(count) session\(count == 1 ? "" : "s") · ")
        if store.attentionCount > 0 {
            let word = store.attentionCount == 1 ? "needs" : "need"
            return base + Text("\(store.attentionCount) \(word) you")
                .foregroundStyle(.orange)
                .fontWeight(.semibold)
        }
        return base + Text("\(store.active.count) active")
    }
}

struct PopoverFooter: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack {
            Button {
                openSettings()
                NSApp.activate()
                // The Settings scene restores its last frame, which can be
                // anywhere (including where UI automation once dragged it);
                // a menu bar app's settings should just open centered.
                DispatchQueue.main.async {
                    NSApp.windows
                        .first { $0.identifier?.rawValue.contains("Settings") == true }?
                        .center()
                }
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .labelStyle(.titleAndIcon)
                    .swarmFont(.body)
            }
            .buttonStyle(FooterButton())
            Spacer()
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit", systemImage: "power")
                    .labelStyle(.titleAndIcon)
                    .swarmFont(.body)
            }
            .buttonStyle(FooterButton())
            .accessibilityLabel("Quit")
        }
        // The buttons carry their own 8 by 4 inset for the highlight, so
        // the text sits where it did.
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
        .overlay(alignment: .top) { Divider() }
    }
}
