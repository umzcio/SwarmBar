import SwiftUI

/// A section renders nothing at all when it has no rows; an orange label
/// with nothing to show (or worse, a mascot line) is noise. The header's
/// count line already answers the at-a-glance question.
struct SessionSection: View {
    enum Emphasis { case normal, attention }

    let title: String
    let emphasis: Emphasis
    let sessions: [AgentSession]

    @Environment(SessionStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("compactRows") private var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title.uppercased())
                .swarmFont(.sectionHeader)
                .kerning(0.6)
                .foregroundStyle(emphasis == .attention ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                .padding(.horizontal, 16)
                .padding(.top, compact ? 6 : 8)
                .padding(.bottom, compact ? 3 : 5)

            ForEach(sessions) { session in
                Group {
                    if compact {
                        CompactSessionRow(session: session)
                    } else {
                        SessionRow(session: session)
                    }
                }
                .padding(.horizontal, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
                // A row that grows or shrinks moves its own Approve and every
                // one under it, whatever the reason: a request opened in
                // full, a note, a label that wraps, the density or the text
                // size. The first layout reports the same height twice.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
                    if emphasis == .attention, old != new { store.noteRowsMoved(from: session.id) }
                }
                // A remote row's Approve comes and goes with whatever can
                // take the answer, and in a compact row it stands where the
                // note about the terminal did, at the same height.
                .onChange(of: saysTerminalOnly(session)) { store.noteRowsMoved(from: session.id) }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: sessions.map(\.id))
    }

    private func saysTerminalOnly(_ session: AgentSession) -> Bool {
        emphasis == .attention && session.host != nil
            && store.remoteAnswerability(for: session) == .terminalOnly
    }
}
