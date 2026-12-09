import SwiftUI

enum SessionStatus: Equatable, Sendable {
    case working(activity: String)
    case runningTool(activity: String)
    case waitingApproval(command: ApprovalPrompt)
    case waitingInput(prompt: String)
    case idle
    case done(summary: String)

    /// Drives the three popover sections.
    var needsAttention: Bool {
        switch self {
        case .waitingApproval, .waitingInput: true
        default: false
        }
    }

    var isActive: Bool {
        switch self {
        case .working, .runningTool: true
        default: false
        }
    }

    var label: String {
        switch self {
        case .working:         "Working"
        case .runningTool:     "Running tool"
        case .waitingApproval: "Approval"
        case .waitingInput:    "Waiting on you"
        case .idle:            "Idle"
        case .done:            "Done"
        }
    }

    var tint: Color {
        switch self {
        case .working:         .green
        case .runningTool:     .purple
        case .waitingApproval: .orange
        case .waitingInput:    .blue
        case .idle:            .gray
        case .done:            .green
        }
    }

    /// The status with its text made safe for a row and a banner
    /// (`DisplayText`). An exact approval request is left whole, since it
    /// is what Approve answers; an unreadable one was made safe where it
    /// was built.
    var forDisplay: SessionStatus {
        switch self {
        case .working(let activity): .working(activity: DisplayText.line(activity))
        case .runningTool(let activity): .runningTool(activity: DisplayText.line(activity))
        case .waitingInput(let prompt): .waitingInput(prompt: DisplayText.line(prompt))
        case .done(let summary): .done(summary: DisplayText.line(summary))
        case .waitingApproval, .idle: self
        }
    }

    var pulses: Bool { isActive }
    var blinks: Bool { needsAttention }

    /// Finished states show "how long ago"; live ones show a duration.
    var timerReadsAgo: Bool {
        switch self {
        case .idle, .done: true
        default: false
        }
    }

    /// Classifies a finished turn: a message that asks something is
    /// waiting on the user, a plain report is done. The full text decides
    /// (questions often sit in the last paragraph), the preview is shown.
    /// Empty text stays waiting, since there is nothing to classify.
    static func finishedTurn(fullText: String, preview: String) -> SessionStatus {
        let trimmed = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .waitingInput(prompt: preview) }
        return trimmed.contains("?")
            ? .waitingInput(prompt: preview)
            : .done(summary: preview)
    }
}
