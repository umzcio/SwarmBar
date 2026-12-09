import Foundation
import Testing
@testable import SwarmBar

/// Row and notification text comes from transcripts, state files, hook
/// payloads and remote hosts, any of which can hold megabytes in one
/// value. SwiftUI lays it out on the main thread, so every such string is
/// bounded and made visible where a session is built or changed, once,
/// for every source at once. Approval requests keep their own, larger cap
/// and are left exact.
@MainActor
struct DisplayTextTests {
    private let huge = String(repeating: "x", count: 4 << 20)
    private let fused = "a" + String(repeating: "\u{301}", count: 1 << 20)

    @Test func aLongLineIsCutAndMarked() {
        let line = DisplayText.line(huge)
        #expect(line.unicodeScalars.count == DisplayText.maxScalars)
        #expect(line.hasSuffix("…"))
        #expect(DisplayText.line("short") == "short")
        #expect(DisplayText.line("") == "")
    }

    /// One Character can hold megabytes of combining marks, so a cut by
    /// Character (a parser's 90 Character preview) bounds nothing.
    @Test func oneFusedCharacterIsBoundedToo() {
        #expect(fused.count == 1)
        let line = DisplayText.line(fused)
        #expect(line.unicodeScalars.count <= DisplayText.maxScalars)
        #expect(line.contains("combining marks"))
        #expect(!line.unicodeScalars.contains("\u{301}"))
    }

    /// A row's text is one line. Every line break, by scalar, becomes a
    /// space, and controls and format characters are shown by name as in
    /// an approval preview.
    @Test func lineBreaksControlsAndFormatCharactersAreNeutralised() {
        let line = DisplayText.line("a\nb\r\nc\rd\u{2028}e\u{2029}f\u{85}g\u{0B}h\u{0C}i\tj")
        #expect(line == "a b  c d e f g h i j")
        #expect(DisplayText.line("ls\u{1B}[2K\u{202E}x\u{7F}") == "ls\u{241B}[2K<U+202E>x\u{2421}")
        #expect(DisplayText.line("cafe\u{301}") == "cafe\u{301}")
    }

    /// Applying it twice changes nothing, so a value made safe once and
    /// compared with one made safe again still matches.
    @Test func itIsIdempotent() {
        for text in [huge, fused, "a\nb\u{202E}c", String(repeating: "\u{301}", count: 400) + "x",
                     String(repeating: "é", count: 500)] {
            let once = DisplayText.line(text)
            #expect(DisplayText.line(once) == once)
        }
    }

    @Test func aLongInputIsBoundedPromptly() {
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            _ = DisplayText.line(huge)
            _ = DisplayText.line(fused)
        }
        #expect(elapsed < .milliseconds(200), "took \(elapsed)")
    }

    /// Every string a session carries is bounded where the session is
    /// built: its project name, account label, title and status text.
    @Test func aSessionBoundsEveryStringItCarries() {
        for status in [SessionStatus.working(activity: huge), .runningTool(activity: fused),
                       .waitingInput(prompt: huge), .done(summary: fused)] {
            let session = AgentSession(
                tool: .claudeCode, projectName: huge, status: status,
                accountLabel: fused, title: "line one\nline two" + huge)
            #expect(session.projectName.unicodeScalars.count <= DisplayText.maxScalars)
            #expect(session.accountLabel.map { $0.unicodeScalars.count <= DisplayText.maxScalars } == true)
            #expect(session.title.map { $0.unicodeScalars.count <= DisplayText.maxScalars } == true)
            #expect(session.title?.contains("\n") == false)
            #expect(Self.texts(of: session.status).allSatisfy { $0.unicodeScalars.count <= DisplayText.maxScalars })
            // And the same when they change later, as hooks change them.
            var changed = AgentSession(tool: .kimiCode, projectName: "p", status: .idle)
            changed.status = status
            changed.accountLabel = huge
            changed.title = fused
            #expect(Self.texts(of: changed.status).allSatisfy { $0.unicodeScalars.count <= DisplayText.maxScalars })
            #expect(changed.accountLabel.map { $0.unicodeScalars.count <= DisplayText.maxScalars } == true)
            #expect(changed.title.map { $0.unicodeScalars.count <= DisplayText.maxScalars } == true)
            // A copy under another id keeps them bounded.
            let copy = changed.withID(UUID(), host: "host-a")
            #expect(copy.status == changed.status)
        }
    }

    /// An exact approval request is the request Approve answers, compared
    /// at press time, so it is left whole; an unreadable one's reason and
    /// the agent's description beside it are row text like any other.
    @Test func approvalRequestsStayExactAndUnreadableOnesAreBounded() {
        let command = "echo one\necho two"
        let session = AgentSession(
            tool: .codex, projectName: "p", status: .waitingApproval(command: ApprovalPrompt(command)))
        #expect(session.status == .waitingApproval(command: ApprovalPrompt(command)))
        let unreadable = ApprovalPrompt.unreadable(huge, context: fused)
        guard case .unreadable(let reason) = unreadable.fidelity else {
            Issue.record("expected an unreadable prompt"); return
        }
        #expect(reason.unicodeScalars.count <= DisplayText.maxScalars)
        #expect(unreadable.text.unicodeScalars.count <= DisplayText.maxScalars)
        #expect(!unreadable.offersApprove)
    }

    /// Each source the finding names reaches a row through one of these
    /// paths: a monitor building a session, a hook changing one, a relayed
    /// remote event creating one.
    @Test func hookEventsAreBoundedInTheStore() {
        let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
        let id = UUID()
        store.applyHookEvent(
            sessionID: id, tool: .claudeCode, status: .waitingInput(prompt: huge),
            sticky: false, cwd: "/tmp/" + String(repeating: "d", count: 5_000),
            accountLabel: huge, title: fused)
        let created = store.sessions.first { $0.id == id }
        #expect(created.map { $0.projectName.unicodeScalars.count <= DisplayText.maxScalars } == true)
        #expect(created?.accountLabel.map { $0.unicodeScalars.count <= DisplayText.maxScalars } == true)
        store.applyHookEvent(
            sessionID: id, tool: .claudeCode, status: .runningTool(activity: fused),
            sticky: false, cwd: nil, accountLabel: huge, title: huge)
        let changed = store.sessions.first { $0.id == id }
        #expect(changed.map { Self.texts(of: $0.status).allSatisfy { $0.unicodeScalars.count <= DisplayText.maxScalars } } == true)
        #expect(changed?.title.map { $0.unicodeScalars.count <= DisplayText.maxScalars } == true)
    }

    private static func texts(of status: SessionStatus) -> [String] {
        switch status {
        case .working(let text), .runningTool(let text), .waitingInput(let text), .done(let text):
            [text]
        case .waitingApproval(let prompt):
            [prompt.text]
        case .idle:
            []
        }
    }
}
