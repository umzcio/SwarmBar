import SwiftUI

struct ApprovalActions: View {
    @Environment(SessionStore.self) private var store
    let session: AgentSession

    private var prompt: ApprovalPrompt? {
        if case .waitingApproval(let prompt) = session.status { return prompt }
        return nil
    }

    var body: some View {
        HStack(spacing: 6) {
            if prompt?.takesAnswerHere ?? false {
                Button("Approve") { store.approve(session) }
                    .buttonStyle(ActionPill.approve)
                    .accessibilityLabel("Approve")
                    .countsOnceStill(session)
                Button("Deny") { store.deny(session) }
                    .buttonStyle(ActionPill.deny)
                    .accessibilityLabel("Deny")
                    .opacity(store.answersUnderWay[session.id] == false ? 0.4 : 1)
                // Behind both, so that neither moves under a second click.
                if let allow = store.answersUnderWay[session.id] {
                    Text(allow ? "Sending Approve…" : "Sending Deny…")
                        .swarmFont(.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let host = session.host {
                // A remote row's terminal is on its host, never here.
                Text(RemoteRowLabel.terminalOnlyNote(host: host))
                    .swarmFont(.meta)
                    .foregroundStyle(.secondary)
            } else if session.projectPath != nil {
                // Nothing here can show what Approve would allow, or
                // answer it, so the row offers the place that can.
                Button("Open terminal") { store.openInTerminal(session) }
                    .buttonStyle(ActionPill.deny)
                    .accessibilityLabel("Open terminal")
            }
        }
    }
}

extension View {
    /// For Approve, wherever a row draws it. A click on it counts only once
    /// the row has stood still for a moment (SessionStore.approveSettle).
    ///
    /// It is faint until then, and while an answer is on its way: a click
    /// that did nothing on a button that looked ready read as a dead button.
    /// And it says when it moves sideways, which neither the store nor the
    /// height of a row can tell.
    func countsOnceStill(_ session: AgentSession) -> some View {
        modifier(CountsOnceStill(session: session))
    }
}

private struct CountsOnceStill: ViewModifier {
    @Environment(SessionStore.self) private var store
    let session: AgentSession
    /// The wait last seen out. Nothing in the store changes when one ends.
    @State private var seenOut: Date?

    func body(content: Content) -> some View {
        let since = store.approveWaitsSince(session)
        let isUnderWay = store.answersUnderWay[session.id] != nil
        content
            .opacity(!isUnderWay && (since == nil || since == seenOut) ? 1 : 0.4)
            .task(id: since) {
                guard let since else { return }
                let left = store.approveSettleInterval - store.clock().timeIntervalSince(since)
                try? await Task.sleep(for: .seconds(left))
                if !Task.isCancelled { seenOut = since }
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { old, new in
                if old != new { store.noteApproveMoved(session.id) }
            }
    }
}
