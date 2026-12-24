import Foundation
import os

/// How a remote row's Approve and Deny can reach its prompt, if at all.
enum RemoteAnswerability: Equatable {
    /// A relayed hook request is held here, so the decision goes back as
    /// its reply. Claude Code and OpenCode only.
    case held
    /// Codex's own background server on the host has the session and takes
    /// the decision, which the helper hands it. It has no terminal, so such
    /// a row needs no pane, and has nowhere to type a reply.
    case server
    /// The session sits in a tmux pane the helper can type into.
    case keystrokes
    /// Nothing on this Mac can answer it. The row says so instead of
    /// offering buttons that would do nothing.
    case terminalOnly
}

/// Answers remote sessions. The store calls it for any row with a host, in
/// place of every route that reaches into a terminal on this Mac.
@MainActor
protocol RemoteActing: AnyObject {
    func answerability(for session: AgentSession) -> RemoteAnswerability
    /// Whether a written reply can reach this session. Separate from
    /// `answerability` because a reply is always typed: a held Claude row
    /// is answerable with no pane at all, but cannot be replied to.
    func canReply(_ session: AgentSession) -> Bool
    func answer(_ session: AgentSession, allow: Bool)
    func reply(
        _ session: AgentSession, text: String,
        completion: @escaping @MainActor (SessionStore.ReplyResult) -> Void)
}

/// One command to a host's helper. The channel in the app, a recorder in
/// tests, so the keystroke path can be checked without ssh or tmux.
protocol RemoteRequesting: Sendable {
    func request(
        _ command: String, _ arguments: [String: JSONValue], timeout: Duration
    ) async throws -> Data
    /// The same to a helper that runs already, or to nobody, which throws
    /// SSHChannelError.notRunning.
    func requestIfRunning(
        _ command: String, _ arguments: [String: JSONValue], timeout: Duration
    ) async throws -> Data
}

extension SSHChannel: RemoteRequesting {
    func requestIfRunning(
        _ command: String, _ arguments: [String: JSONValue], timeout: Duration
    ) async throws -> Data {
        try await request(command, arguments, timeout: timeout, only: generation)
    }
}

private let remoteAnswerLog = Logger(subsystem: "app.swarmbar.SwarmBar", category: "remote")

/// What a remote reply tells the composer when it did not submit. Every
/// message from the moment a paste may have landed says the text may be
/// in the composer, so nobody presses Send again and pastes it twice.
private enum ReplyMessage {
    static func noPane(_ host: String) -> String {
        "This session isn't in tmux on \(host), so reply in its terminal."
    }
    static func inServer(_ host: String) -> String {
        "Codex runs this session in its background server, so SwarmBar can't tell which terminal on \(host) it is open in. Reply there."
    }
    static func sharedPane(_ host: String) -> String {
        "Another agent on \(host) is in the same tmux pane, so SwarmBar can't tell which of them would get this. Reply in its terminal."
    }
    static func sharedPid(_ host: String) -> String {
        "Another session on \(host) runs in the same folder, so SwarmBar can't tell their terminals apart. Reply in its terminal."
    }
    static func pasteUncertain(_ host: String) -> String {
        "The reply may have been partly pasted into the session on \(host), so it may be sitting in the composer. Check the terminal before sending again, or it may be pasted twice."
    }
    static func pastedNotSubmitted(_ host: String) -> String {
        "The reply was pasted into the session on \(host) but not submitted, so it may be sitting in the composer. Check the terminal before sending again, or it will be pasted twice."
    }
    static func notVisible(_ host: String) -> String {
        "The reply did not appear on screen in the session on \(host), so it was not submitted. Part of it may be sitting in the composer. Check the terminal before sending again, or it may be pasted twice."
    }
    static func changedWhilePasting(_ host: String) -> String {
        "The session on \(host) changed while pasting, so the reply was not submitted, but it may be sitting in the composer. Check the terminal before sending again, or it will be pasted twice."
    }
    static func scrolledBack(_ host: String) -> String {
        "Somebody has scrolled back in this session's tmux pane on \(host), and tmux takes what is typed there, so nothing was sent. Leave copy mode there and send again."
    }
    static func selectorShown(_ host: String) -> String {
        "The session on \(host) is showing a list of choices, so nothing was sent. Answer it in its terminal."
    }
    static func selectorAfterPaste(_ host: String) -> String {
        "The session on \(host) is showing a list of choices, so the reply was not submitted, but some of it may have been typed there. Answer it in its terminal and check before sending again."
    }
    static func unconfirmed(_ host: String) -> String {
        "Could not confirm the reply was submitted in the session on \(host). It may be sitting in the composer or already sent. Check the terminal before sending again."
    }
}

/// What a row says when an answer to it ended without one, or without
/// anybody knowing. CodexServer.Reason says the rest, in the same style. The
/// row names the host itself.
enum RemoteAnswerMessage {
    static let unread = "SwarmBar could not read this session again, so nothing was sent. Answer it in the terminal."
    static let notFound = "SwarmBar could not find this request in the session any more, so nothing was sent. Check it in the terminal."
    static let moved = "This session is asking something else than the row showed, so nothing was sent. Check it in the terminal."
    static let unclear = "SwarmBar cannot tell exactly what would be answered, so nothing was sent. Answer it in the terminal."
    static let noServer = "Codex's background server does not hold this session any more, so nothing was sent. Answer it in the terminal."
    static let noScreen = "SwarmBar could not read the screen, so nothing was sent. Answer it in the terminal."
    static let scrolledBack = "Somebody has scrolled back in this session's tmux pane, and tmux takes the keys there, so nothing was sent. Leave copy mode, or answer it in the terminal."
    static let notShown = "The terminal does not show this whole request, so nothing was sent. Answer it there."
    static let changed = "Something changed in the terminal before the answer went in, so nothing was sent. Answer it there."
    static let lostPlace = "SwarmBar lost track of this session while answering, so nothing was sent. Answer it in the terminal."
    static let lostReply = "The host did not say what came of this answer, so it may have gone in. Check the session in the terminal."
    static let keysCut = "The answer may have reached the terminal only in part. Check the session there."
    static let deniedTooLate = "Approve had already gone out when you clicked Deny, so the command may be running. Check the session in the terminal."
}

/// An answer that ended before anything went out, and what the row says.
private struct NothingSent: Error {
    let outcome: AnswerOutcome
    /// The row has moved on by itself, and says something newer.
    static let rowMovedOn = NothingSent(outcome: .notSent)
}

extension RemoteMonitorSupervisor: RemoteActing {
    func answerability(for session: AgentSession) -> RemoteAnswerability {
        switch session.tool {
        case .claudeCode, .openCode:
            // Only a held request can take a decision, and a hold can end
            // at any moment (answered elsewhere, timed out, its helper
            // gone), so this is asked afresh every time.
            return hookServer?.isHolding(sessionID: session.id) == true ? .held : .terminalOnly
        case .codex, .kimiCode, .bearCode, .grokBuild, .antigravity:
            guard let target = answerTarget(for: session) else { return .terminalOnly }
            return target.process.isServer ? .server : .keystrokes
        }
    }

    func answer(_ session: AgentSession, allow: Bool) {
        Task { await performAnswer(session, allow: allow) }
    }

    func canReply(_ session: AgentSession) -> Bool {
        paneTarget(for: session) != nil
    }

    func reply(
        _ session: AgentSession, text: String,
        completion: @escaping @MainActor (SessionStore.ReplyResult) -> Void
    ) {
        Task { completion(await performReply(session, text: text)) }
    }

    /// `reply`, awaitable. The remote form of TerminalFocuser.sendReply:
    /// paste, read the screen back, and press Enter only where the paste
    /// is visible. A reply left unsent in the composer is recoverable, one
    /// submitted half-delivered is not, so `.sent` means only that the
    /// helper confirmed it pressed Enter.
    ///
    /// The screen is read before the paste as well, to count the probe. A
    /// short reply ("ok", "1", "main") is usually on screen already, so
    /// presence alone would confirm a paste that never landed: the count
    /// has to rise, on the Mac's read after the paste and again on the
    /// helper's at press time. Every failure once a paste has landed, or
    /// may have, says so, because sending again would paste the text a
    /// second time.
    ///
    /// A selector or a permission dialog takes arrows and Enter, not text:
    /// a pasted digit could pick an option, and Enter confirms whatever the
    /// cursor sits on. So nothing is pasted while one shows, and Enter goes
    /// only while neither the Mac's read after the paste nor the helper's
    /// at press time shows one, apart from the reply's own lines, by the
    /// local rule (TerminalFocuser.showsSelector, deliverReply).
    ///
    /// The approval switches do not gate this. A reply is not an answer,
    /// and the local reply goes through whatever the keystroke switches
    /// say, so the remote one does too.
    func performReply(_ session: AgentSession, text: String) async -> SessionStore.ReplyResult {
        let host = session.host ?? "?"
        guard let target = paneTarget(for: session) else {
            remoteAnswerLog.notice("reply: \(session.tool.rawValue, privacy: .public) on \(host, privacy: .public) has no pane of its own, nothing sent")
            return .failed(whyNoPane(session, on: host))
        }
        // The helper strips these anyway. Stripping first means the probe
        // looked for on screen is cut from what actually lands.
        let pasted = RemoteAnswerPlan.pasteText(text)
        guard let probe = TerminalFocuser.verificationProbe(for: pasted) else {
            return .failed("Nothing to send.")
        }
        // The answer's guard, shared: a second Send would paste the text
        // twice, and a reply and an answer must not type into one pane at
        // once.
        guard answering.insert(session.id).inserted else {
            remoteAnswerLog.notice("reply: already answering on \(host, privacy: .public), nothing sent")
            return .failed("SwarmBar is already answering this session.")
        }
        defer { answering.remove(session.id) }

        let requester = requester(target.connection)
        let pane: JSONValue = .object([
            "socket": .string(target.pane.socket), "id": .string(target.pane.id),
        ])
        // pid and comm make the helper re-read its process table before
        // pasting and before pressing, and refuse if that pid is gone, is
        // another agent, or has left this pane.
        let process: [String: JSONValue] = [
            "pid": .int(target.process.pid), "comm": .string(target.process.comm),
        ]
        func capture() async -> RemoteAnswerPlan.Screen? {
            guard let data = try? await requester.request("capture", ["pane": pane], timeout: .seconds(30))
            else { return nil }
            return RemoteAnswerPlan.screen(fromCapture: data)
        }
        // A round trip has passed. A host that went dark or a helper that
        // restarted meanwhile leaves a pane map from before the gap.
        func targetHeld() -> Bool {
            guard let current = paneTarget(for: session) else { return false }
            return current.pane == target.pane && current.process.pid == target.process.pid
        }

        guard let before = await capture() else {
            remoteAnswerLog.notice("reply: capture on \(host, privacy: .public) failed, nothing sent")
            return .failed("Could not read the screen on \(host), so nothing was sent.")
        }
        // The helper would refuse the paste too, without saying why.
        guard !before.isInMode else {
            remoteAnswerLog.notice("reply: the pane on \(host, privacy: .public) is in a tmux mode, nothing sent")
            return .failed(ReplyMessage.scrolledBack(host))
        }
        // A row can be a poll behind its pane, which may already show a
        // question or a permission gate.
        guard !TerminalFocuser.showsSelector(before.text) else {
            remoteAnswerLog.notice("reply: \(host, privacy: .public) shows a selector, nothing sent")
            return .failed(ReplyMessage.selectorShown(host))
        }
        let seen = RemoteAnswerPlan.occurrences(of: probe, in: before.text)
        guard targetHeld() else {
            remoteAnswerLog.notice("reply: \(host, privacy: .public) changed while reading the screen, nothing sent")
            return .failed("The session on \(host) changed while reading its screen, so nothing was sent.")
        }

        let outcome: RemoteAnswerPlan.PasteOutcome
        do {
            outcome = RemoteAnswerPlan.pasteOutcome(from: try await requester.request(
                "paste", process.merging(["pane": pane, "text": .string(pasted)]) { $1 },
                timeout: .seconds(30)))
        } catch {
            // A request that timed out may still have pasted.
            outcome = .uncertain(String(describing: error))
        }
        switch outcome {
        case .pasted:
            break
        case .refused(let reason):
            remoteAnswerLog.notice("reply: paste on \(host, privacy: .public) refused: \(reason, privacy: .public)")
            return .failed("Could not paste into this session on \(host), so nothing was sent.")
        case .uncertain(let reason):
            remoteAnswerLog.notice("reply: paste on \(host, privacy: .public) failed: \(reason, privacy: .public)")
            return .failed(ReplyMessage.pasteUncertain(host))
        }

        // From here the text is in the composer, so every failure says so.
        guard let after = await capture() else {
            remoteAnswerLog.notice("reply: capture on \(host, privacy: .public) failed, Enter not sent")
            return .failed(ReplyMessage.pastedNotSubmitted(host))
        }
        guard RemoteAnswerPlan.occurrences(of: probe, in: after.text) > seen else {
            return .failed(ReplyMessage.notVisible(host))
        }
        guard !TerminalFocuser.showsSelector(after.text, typed: pasted) else {
            remoteAnswerLog.notice("reply: \(host, privacy: .public) shows a selector after the paste, Enter not sent")
            return .failed(ReplyMessage.selectorAfterPaste(host))
        }
        guard targetHeld() else {
            remoteAnswerLog.notice("reply: \(host, privacy: .public) changed while pasting, Enter not sent")
            return .failed(ReplyMessage.changedWhilePasting(host))
        }

        do {
            // The probe and its count before the paste go along, so the
            // helper re-confirms the paste is still on screen at the moment
            // it presses Enter, and so does the reply, so it presses only
            // while no selector has come up since. A helper from before
            // "no_selector" answers "bad keys" and presses nothing.
            let more: JSONValue = .array([.object(["text": .string(probe), "before": .int(seen)])])
            let calm: JSONValue = .array([.object(["no_selector": .object(["typed": .string(pasted)])])])
            let reply = try await requester.request(
                "keys", process.merging([
                    "pane": pane, "keys": .array([.string("\n")]), "expect_more": more, "expect": calm,
                ]) { $1 },
                timeout: .seconds(30))
            switch RemoteAnswerPlan.keysOutcome(from: reply) {
            case .sent:
                store.noteReplySent(session.id)
                return .sent
            case .refused(let reason), .uncertain(let reason):
                remoteAnswerLog.notice("reply: Enter on \(host, privacy: .public) not sent: \(reason, privacy: .public)")
                return .failed(ReplyMessage.pastedNotSubmitted(host))
            }
        } catch {
            // A request that timed out may still have pressed Enter, so this
            // claims neither outcome.
            remoteAnswerLog.notice("reply: Enter on \(host, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return .failed(ReplyMessage.unconfirmed(host))
        }
    }

    /// `answer`, awaitable, and saying whether one was given. What became of
    /// it goes to the row (SessionStore.noteAnswer): a click that ends
    /// without an answer says why, and where to give it. It used to leave the
    /// row as it was, so Approve looked like a button that did nothing.
    @discardableResult
    func performAnswer(_ session: AgentSession, allow: Bool) async -> Bool {
        let host = session.host ?? "?"
        // Claude Code and OpenCode are never typed at, pane or not: their
        // only answer is the held one, which the store has already tried.
        // Any other row that nothing here can answer says so by itself.
        guard case .waitingApproval(let shown) = session.status,
              [.keystrokes, .server].contains(answerability(for: session))
        else {
            remoteAnswerLog.notice("answer: \(session.tool.rawValue, privacy: .public) on \(host, privacy: .public) has no channel, nothing sent")
            return false
        }
        // A second click while the first is in flight would read the same
        // screen and could press into whatever the first answer left behind.
        // But an Approve takes seconds to reach a host, and a Deny clicked in
        // that time was dropped without a word while the command ran.
        guard answering.insert(session.id).inserted else {
            if !allow, store.answersUnderWay[session.id] == true {
                overruled[session.id] = session
                log(session, "denied while an Approve was on its way")
            } else {
                remoteAnswerLog.notice("answer: already answering on \(host, privacy: .public), nothing sent")
            }
            return false
        }
        store.noteAnswerUnderWay(session.id, allow: allow)

        let toggles = keystrokeToggles()
        let route = ApprovalRouter.route(
            tool: session.tool, allow: allow,
            in: .init(
                grokKeystrokes: toggles.grok, antigravityKeystrokes: toggles.antigravity,
                // A remote row is never a mock, whatever its path.
                hasProjectPath: true))
        let outcome: AnswerOutcome
        do throws(NothingSent) {
            switch route {
            case .numberedSelector: outcome = try await pressDigit(session, shown: shown, allow: allow)
            case .serverOrPrompt: outcome = try await answerCall(session, shown: shown, allow: allow)
            case .focusTerminal, .mockTransition: outcome = .notSent
            }
        } catch {
            outcome = error.outcome
        }
        store.noteAnswerUnderWay(session.id, allow: nil)
        answering.remove(session.id)
        if let denied = overruled.removeValue(forKey: session.id) {
            switch outcome {
            case .notSent, .refused:
                return await performAnswer(denied, allow: false)
            case .sent, .confirmed, .unconfirmed, .lost:
                store.noteAnswer(.unconfirmed(RemoteAnswerMessage.deniedTooLate), to: session, allow: allow)
                return outcome == .sent || outcome == .confirmed
            }
        }
        store.noteAnswer(outcome, to: session, allow: allow)
        return outcome == .sent || outcome == .confirmed
    }

    /// Ends an Approve that a Deny has overruled, before its next step.
    private func holdIfOverruled(_ session: AgentSession) throws(NothingSent) {
        guard overruled[session.id] != nil else { return }
        log(session, "overruled by a Deny, nothing sent")
        throw NothingSent(outcome: .notSent)
    }

    /// A Kimi-family answer: the digit of the option read off the pane.
    ///
    /// It is bound to the request the row showed, as on this Mac
    /// (LocalAnswer): that must be the one request the session's relayed
    /// hooks say is waiting, and the captured pane must draw it as the panel
    /// at its bottom. A pane drawing another call presses nothing.
    private func pressDigit(
        _ session: AgentSession, shown: ApprovalPrompt, allow: Bool
    ) async throws(NothingSent) -> AnswerOutcome {
        guard let target = keystrokeTarget(for: session) else { throw .rowMovedOn }
        let screen = try await capture(session, in: target)
        guard let command = RemoteAnswerPlan.digit(
            on: screen.text, choose: allow ? TuiPromptLayout.approveOnceOption(in:) : TuiPromptLayout.rejectOption(in:),
            shown: shown, request: KimiRequests.answerable(session.id))
        else { throw refusal(session, RemoteAnswerMessage.notShown, "the pane does not draw the row's request") }
        return try await press(command, for: session, in: target)
    }

    /// An answer to Codex, Grok or Antigravity. Its request is read from the
    /// tool's own files, held to what the row showed, and answered by Codex's
    /// server where that has the session, and otherwise in the prompt that
    /// draws it.
    ///
    /// The row can be a poll behind. In between, its request can be answered
    /// at the terminal and another take its place. Codex's server is told
    /// which one is meant and compares every part of it, so for that the copy
    /// of the files already here will do. A screen does not say all there is
    /// about the request it draws: not the folder, nor what a tool leaves out
    /// of its prompt without a mark, nor which of the sessions open in one
    /// process is in front. The gate of another Grok session took the Approve
    /// of a row that way, and ran the same command in its own folder. So what
    /// is on the screen is the row's request only while the files say so from
    /// after the screen as well as from before it, and that takes a poll.
    private func answerCall(
        _ session: AgentSession, shown: ApprovalPrompt, allow: Bool
    ) async throws(NothingSent) -> AnswerOutcome {
        guard let holder = answerTarget(for: session) else { throw .rowMovedOn }
        let connection = holder.connection
        var (call, before) = try await waitingCall(of: session, showing: shown, on: connection)
        if case .codex(let request)? = call.asked, request.callID == nil, holder.process.isServer {
            // In code mode Codex names the command itself, and its rollout
            // never holds that name. So the server cannot tell this request
            // from the same words asked for again since the last poll, and
            // one click ran both. The files can, once they are from after
            // the click.
            guard await freshState(connection, session.tool) else {
                throw refusal(session, RemoteAnswerMessage.unread, "no poll since the click")
            }
            (call, before) = try await waitingCall(of: session, showing: shown, on: connection)
        }
        if case .codex(let request)? = call.asked {
            switch try await askCodexServer(request, for: session, allow: allow, on: connection) {
            case nil: return .lost(RemoteAnswerMessage.lostReply)
            case .answered: return .confirmed
            case .unconfirmed(let why): return .unconfirmed(why)
            case .refused(let why): throw refusal(session, why, "Codex's server refused it: \(why)")
            case .notServed: break
            }
        }

        // Nothing is typed before here: no server has this session.
        guard let target = keystrokeTarget(for: session) else {
            throw answerTarget(for: session) == nil
                ? refusal(session, RemoteAnswerMessage.lostPlace, "its process or its host is gone")
                : refusal(session, RemoteAnswerMessage.noServer, "the server let go of it, and it has no pane")
        }
        let screen = try await capture(session, in: target)
        let answer: PromptAnswer
        switch call.answer(allow: allow, screen: screen.text, columns: screen.columns) {
        case .success(let read): answer = read
        case .failure(let why): throw refusal(session, RemoteAnswerMessage.notShown, why.reason)
        }
        // A poll that asks for its snapshot after this. One that leaves the
        // request's own files out redraws the old row from the mirror's old
        // copy, and nothing is then read from that copy either
        // (RemoteStateVouch).
        guard await freshState(connection, session.tool) else {
            throw refusal(session, RemoteAnswerMessage.unread, "no poll since its screen was read")
        }
        let (again, after) = try await waitingCall(of: session, showing: shown, on: connection)
        guard again == call else {
            throw refusal(session, RemoteAnswerMessage.moved, "its files moved on while the screen was read")
        }
        // Grok's events as they were before the screen. The same command
        // asked for again since then reads the same everywhere else. Codex's
        // rollout as it is now: it can have grown, by what a call beside the
        // waiting one came to.
        return try await press(
            .prompt(answer, events: before.events, rollout: after.rollout), for: session, in: target)
    }

    /// Whether the row is there and still asks what the click was on. When
    /// it is not, it says something newer than anything known here.
    private func rowStillAsks(_ session: AgentSession) -> Bool {
        store.sessions.contains { $0.id == session.id } && store.isStillAsking(session)
    }

    /// What a press is held to of the files that a request was read from.
    typealias PressAnchors = (events: RemoteEventsAnchor?, rollout: RemoteRolloutAnchor?)

    /// The request that the session's own files on its host have waiting, as
    /// the newest snapshot left them, when it is what the row showed. Read
    /// off the main actor: that waits while a snapshot is written.
    ///
    /// Only the row's own home is looked in. The mirror waits for whoever
    /// reads it, and another account's files can take seconds to go through.
    private func waitingCall(
        of session: AgentSession, showing shown: ApprovalPrompt, on connection: RemoteHostConnection
    ) async throws(NothingSent) -> (call: WaitingCall, anchors: PressAnchors) {
        let mirror = connection.mirror, hostID = connection.host.id, id = session.id, tool = session.tool
        let homes = session.remoteHome.map { [$0] } ?? connection.lastSnapshot?.homes.map(\.path) ?? []
        let found = await Task.detached {
            Self.waiting(inRow: id, of: tool, hostID: hostID, homes: homes, mirror: mirror)
        }.value
        guard let found else {
            throw refusal(session, RemoteAnswerMessage.unread, "its files were not read this time, or not in time")
        }
        guard let call = found.call else {
            throw refusal(session, RemoteAnswerMessage.notFound, "nothing waits by its files")
        }
        guard call.isWhat(shown, eventID: session.attentionEventID) else {
            let why = switch call.prompt.fidelity {
            case .unreadable(let reason): reason
            case .exact: call.asked == nil ? RemoteAnswerMessage.unclear : RemoteAnswerMessage.moved
            }
            throw refusal(session, why, "its files do not name the request the row showed")
        }
        return (call, found.anchors)
    }

    /// What the files of a Codex, Grok or Antigravity row say it has waiting:
    /// no call when that is nothing, and nil when they do not say, because the
    /// newest snapshot did not read all of them or there was no time to go
    /// through them. The row must not be told that its request is gone then:
    /// somebody who believes it walks away from an agent that waits.
    nonisolated static func waiting(
        inRow id: UUID, of tool: AgentTool, hostID: UUID, homes: [String], mirror: RemoteMirror,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> (call: WaitingCall?, anchors: PressAnchors)? {
        func stateFile() -> (path: String, size: Int)? {
            RemoteStateVouch.stateFile(ofRow: id, tool: tool, hostID: hostID, homes: homes, mirror: mirror)
        }
        switch tool {
        case .codex:
            // Its size before what is in it. A snapshot that lands between
            // the two then makes the press refuse, where the other way round
            // the size would take in a request that nobody looked at.
            guard let rollout = stateFile() else { return nil }
            let budget = CodexCellLedger.Budget(uptime: uptime)
            let call = CodexAnswerCheck.remoteWaiting(
                sessionID: id, hostID: hostID, homes: homes, mirror: mirror, budget: budget)
            guard call != nil || budget.hasTime else { return nil }
            return (call, (nil, RemoteRolloutAnchor(path: rollout.path, size: rollout.size)))
        case .grokBuild:
            return GrokAnswerCheck.remoteWaiting(sessionID: id, hostID: hostID, homes: homes, mirror: mirror)
                .map { ($0.call, ($0.events, nil)) }
        case .antigravity:
            let began = uptime()
            let call = AntigravityAnswerCheck.remoteWaiting(
                sessionID: id, hostID: hostID, homes: homes, mirror: mirror)
            guard call != nil || uptime() - began < SQLiteSnapshot.pressTimeBudget && stateFile() != nil
            else { return nil }
            return (call, (nil, nil))
        case .claudeCode, .kimiCode, .bearCode, .openCode:
            return nil
        }
    }

    /// Hands the answer to Codex's own server for the session's home on its
    /// host, through the helper, which runs CodexServer's twin there. Only
    /// after `notServed` may anything be typed. Nil when the reply was lost:
    /// the request may have been carried out.
    ///
    /// Only the helper that runs is asked. This is the first thing a click
    /// sends, and on a Mac that has just woken up the host still reads as
    /// reachable. With no helper there nothing was sent, and that is known.
    private func askCodexServer(
        _ request: CodexServer.Request, for session: AgentSession, allow: Bool, on connection: RemoteHostConnection
    ) async throws(NothingSent) -> CodexServer.Outcome? {
        guard rowStillAsks(session) else { throw .rowMovedOn }
        try holdIfOverruled(session)
        // The home as the helper spells it, found by the row's own id. The
        // request names it in a URL, which may spell it otherwise.
        guard answerTarget(for: session)?.connection === connection,
              let thread = UUID(uuidString: request.threadID),
              let home = connection.lastSnapshot?.homes.map(\.path).first(where: {
                  RemoteIdentity.sessionID(hostID: connection.host.id, home: $0, localID: thread) == session.id
              })
        else { throw refusal(session, RemoteAnswerMessage.lostPlace, "its process, its home or its host is gone") }
        do {
            // Every field, always. The helper takes one that is left out for
            // a request it does not know, and `call` is null in code mode,
            // where Codex names the call itself. It answers within some ten
            // seconds.
            return RemoteAnswerPlan.codexOutcome(from: try await requester(connection).requestIfRunning("codex_answer", [
                "home": .string(home), "thread": .string(request.threadID),
                "call": request.callID.map(JSONValue.string) ?? .null, "command": .string(request.command),
                "cwd": .string(request.directory), "allow": .bool(allow),
            ], timeout: .seconds(30)))
        } catch SSHChannelError.notRunning {
            throw refusal(session, RemoteAnswerMessage.lostPlace, "no helper runs on its host")
        } catch {
            log(session, "codex_answer failed: \(error)")
            return nil
        }
    }

    private func capture(
        _ session: AgentSession, in target: PaneTarget
    ) async throws(NothingSent) -> RemoteAnswerPlan.Screen {
        try holdIfOverruled(session)
        guard let data = try? await requester(target.connection).request(
                  "capture", ["pane": Self.value(of: target.pane)], timeout: .seconds(30)),
              let screen = RemoteAnswerPlan.screen(fromCapture: data)
        else { throw refusal(session, RemoteAnswerMessage.noScreen, "capture failed") }
        // The helper would refuse the keys as well, and not say why.
        guard !screen.isInMode else {
            throw refusal(session, RemoteAnswerMessage.scrolledBack, "the pane is in one of tmux's modes")
        }
        return screen
    }

    /// Has the helper press, once the row still asks the same and its pane
    /// is still the one that was looked at. What came before took round
    /// trips. A snapshot that landed meanwhile may show the request answered,
    /// or another in its place. And the host may have gone dark or its
    /// helper restarted: sending now would start ssh again and aim by a pane
    /// map from before the gap.
    private func press(
        _ command: RemoteKeyCommand, for session: AgentSession, in target: PaneTarget
    ) async throws(NothingSent) -> AnswerOutcome {
        guard rowStillAsks(session) else { throw .rowMovedOn }
        try holdIfOverruled(session)
        guard let current = keystrokeTarget(for: session), current.connection === target.connection,
              current.pane == target.pane, current.process.pid == target.process.pid
        else { throw refusal(session, RemoteAnswerMessage.lostPlace, "its pane or its host changed") }
        let reply: Data
        do {
            // pid and comm let the helper re-read its process table at press
            // time and refuse if that pid is gone, is another agent, or is
            // not the one that takes what is typed into this pane.
            reply = try await requester(target.connection).requestIfRunning("keys", [
                "pane": Self.value(of: target.pane),
                "keys": .array(command.keys.map(JSONValue.string)),
                "expect": command.expectJSON,
                "pid": .int(target.process.pid),
                "comm": .string(target.process.comm),
            ], timeout: .seconds(30))
        } catch SSHChannelError.notRunning {
            throw refusal(session, RemoteAnswerMessage.lostPlace, "no helper runs on its host")
        } catch {
            log(session, "keys failed: \(error)")
            return .lost(RemoteAnswerMessage.lostReply)
        }
        switch RemoteAnswerPlan.keysOutcome(from: reply) {
        case .sent:
            return .sent
        case .refused(let reason):
            throw refusal(session, RemoteAnswerMessage.changed, "keys: \(reason)")
        case .uncertain(let reason):
            log(session, "keys: \(reason)")
            return .unconfirmed(RemoteAnswerMessage.keysCut)
        }
    }

    private static func value(of pane: RemotePane) -> JSONValue {
        .object(["socket": .string(pane.socket), "id": .string(pane.id)])
    }

    /// `why` is for the row, and `detail` for the log.
    private func refusal(_ session: AgentSession, _ why: String, _ detail: String) -> NothingSent {
        log(session, detail + ", nothing sent")
        return NothingSent(outcome: .refused(why))
    }

    private func log(_ session: AgentSession, _ what: String) {
        remoteAnswerLog.notice("answer: \(session.tool.rawValue, privacy: .public) on \(session.host ?? "?", privacy: .public): \(what, privacy: .public)")
    }

    /// Tools whose request is told from files the mirror may hold only an
    /// old copy of, so a row is answered only while the newest poll read
    /// them (RemoteStateVouch).
    nonisolated static func needsVouch(_ tool: AgentTool) -> Bool {
        tool == .codex || tool == .antigravity || tool == .grokBuild
    }

    /// Asks the host's monitor for a poll now and waits until one that sent
    /// its request after this call has synced the tool's rows. False when
    /// none does in time (a failing or disabled host), and then nothing is
    /// pressed.
    static func awaitFreshPoll(
        _ connection: RemoteHostConnection, tool: AgentTool, timeout: Duration = .seconds(30)
    ) async -> Bool {
        let mark = connection.snapshotsRequested
        connection.wantPoll()
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline, !Task.isCancelled {
            if connection.syncedThrough(tool) > mark { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// The process that has a session, and the connection that reaches it.
    private typealias SessionProcess = (process: RemoteProcessRecord, connection: RemoteHostConnection)

    /// A row's process on its host, or nil when none is known well enough to
    /// send it anything.
    ///
    /// Only while the host is reachable, its helper is known to be the
    /// bundled one (an old helper ignores the press-time pid and comm
    /// check), and a snapshot has landed since the last gap. All are
    /// checked before any request, so a click on a dark host's row never
    /// starts ssh, and a pane map from before a gap never aims a key.
    ///
    /// A Kimi or BearCode row's pid is only the newest process in its
    /// directory, which can be another session's, so an approval for one
    /// (`forAnswer`) goes only to the process its own prompt came from
    /// (RemoteProcessBinding), still running with the start time it had
    /// then, and as the owner of the row's home. Unbound, it gets no keys
    /// at all. A reply, which answers no
    /// prompt, uses that process when there is one and otherwise the
    /// directory's, as on this Mac (TerminalFocuser.tty(forSession:)).
    ///
    /// Every row, of every tool, must have been read by the newest poll
    /// (`rowOwner`), and its process must be run by the owner of the home
    /// it was read from. A row carried from a home that poll did not look
    /// at keeps a pid checked against an older process table, and the pid
    /// may since have gone to another user's agent sitting at a prompt.
    ///
    /// The process must also be the row's own tool, by the name the helper
    /// resolved for it, which is also the name the helper re-checks at
    /// press time, so a pid that now names another agent takes nothing. A
    /// Claude or Grok row's pid is read from a record of the tool's own,
    /// which outlives the process, so it is used only when the helper
    /// shipped the process's start time: then discovery, reading the same
    /// snapshot, held it to the record (RemoteProcessFacts.isAgent).
    private func process(for session: AgentSession, forAnswer: Bool = false) -> SessionProcess? {
        guard let hostName = session.host,
              store.remoteReachability[hostName] == .reachable,
              let connection = connection(forHostName: hostName),
              connection.helperIsCurrent,
              let snapshot = connection.lastSnapshot,
              let owner = rowOwner(connection, session.id)
        else { return nil }
        let processes = snapshot.processes
        let process: RemoteProcessRecord?
        if RemoteProcessBinding.applies(to: session.tool),
           RemoteProcessBinding.bound(session.id) != nil || forAnswer {
            // Bound but gone or replaced is never a reason to fall back to
            // the directory's process: that is how a dead row reached a
            // live session's prompt.
            process = RemoteProcessBinding.record(
                for: session.id, hostID: connection.host.id, tool: session.tool,
                in: processes, homes: snapshot.homes)
        } else {
            guard let pid = session.pid else { return nil }
            process = processes.first { $0.pid == Int(pid) && $0.isRun(by: owner) }
            // One server has every session of a Codex home, and an answer
            // through it names its own. Any other pid that rows share cannot
            // say whose it is.
            guard process?.isServer == true || !sharesPid(session) else { return nil }
        }
        guard let process, process.isRun(by: owner),
              ProbeResult.tool(forProcess: process.comm) == session.tool,
              !Self.pidFromOwnRecord(session.tool) || process.startedAt != nil
        else { return nil }
        return (process, connection)
    }

    private typealias PaneTarget = (
        process: RemoteProcessRecord, pane: RemotePane, connection: RemoteHostConnection)

    /// The process and pane a session's keys or reply go to and the
    /// connection that reaches them, or nil when nothing can be typed there.
    ///
    /// The pane is the one its own process runs in, matched by pid in the
    /// snapshot last applied in full, and that process must be the only
    /// agent in it (RemoteSnapshot.agentsSharingAPane). Two can share one, an
    /// agent suspended with another started after it, or a codex started
    /// inside a claude, and what is typed there goes to whichever is reading.
    /// The answer meant for one approved what the other was asking, and a
    /// reply was submitted in the other's composer.
    private func paneTarget(for session: AgentSession, forAnswer: Bool = false) -> PaneTarget? {
        guard let (process, connection) = process(for: session, forAnswer: forAnswer), let pane = process.pane,
              !connection.agentsSharingAPane.contains(process.pid)
        else { return nil }
        return (process, pane, connection)
    }

    /// Why a reply to this row has no pane to go to.
    private func whyNoPane(_ session: AgentSession, on host: String) -> String {
        guard let (process, connection) = process(for: session) else {
            return sharesPid(session) ? ReplyMessage.sharedPid(host) : ReplyMessage.noPane(host)
        }
        if process.isServer { return ReplyMessage.inServer(host) }
        return connection.agentsSharingAPane.contains(process.pid) ? ReplyMessage.sharedPane(host) : ReplyMessage.noPane(host)
    }

    /// Tools whose session names its process by pid in a record of its
    /// own, which a reused pid can satisfy (RemoteProcessFacts.isAgent).
    nonisolated static func pidFromOwnRecord(_ tool: AgentTool) -> Bool {
        tool == .claudeCode || tool == .grokBuild
    }

    /// Whether another row of the same host and tool carries this row's
    /// pid. Kimi, BearCode and OpenCode rows take theirs from the newest
    /// process in their directory, so two sessions in one repo both point
    /// at the newer one's pane, and keys meant for one would answer, or a
    /// reply would land in, the other. Neither can be told apart, so
    /// neither is typed into.
    private func sharesPid(_ session: AgentSession) -> Bool {
        guard let pid = session.pid else { return false }
        return store.sessions.contains {
            $0.id != session.id && $0.host == session.host && $0.tool == session.tool && $0.pid == pid
        }
    }

    /// What answers a prompt of this row: Codex's own server, where that has
    /// the session, or an agent in a pane of its own. Nil when nothing does.
    private func answerTarget(for session: AgentSession) -> SessionProcess? {
        if let target = keystrokeTarget(for: session) { return (target.process, target.connection) }
        guard let target = process(for: session, forAnswer: true), target.process.isServer,
              takesAnswers(session, on: target.connection)
        else { return nil }
        return target
    }

    /// `paneTarget`, for an approval that the prompt there could prove.
    private func keystrokeTarget(for session: AgentSession) -> PaneTarget? {
        guard let target = paneTarget(for: session, forAnswer: true), !target.process.isServer,
              takesAnswers(session, on: target.connection), mayBeShownWhole(session)
        else { return nil }
        return target
    }

    /// Whether the row's request is one that some screen may draw whole. Keys
    /// go only into a prompt that provably draws it, so for any other the row
    /// would offer what every click is refused. It points to the terminal
    /// from the start instead.
    private func mayBeShownWhole(_ session: AgentSession) -> Bool {
        guard case .waitingApproval(let prompt) = session.status else { return true }
        switch session.tool {
        case .codex: return CodexPromptScreen.drawsWhole(prompt.text)
        case .kimiCode, .bearCode: return KimiRequests.answerable(session.id).map { $0.drawn?.fitsPanel == true } ?? true
        default: return prompt.terminalReason == nil
        }
    }

    /// Whether the row may be answered from here at all: not when approvals
    /// are off for this tool on this host, or its keystroke switch is off,
    /// or, for Codex, Grok and Antigravity, the newest poll did not read the
    /// row's state files.
    private func takesAnswers(_ session: AgentSession, on connection: RemoteHostConnection) -> Bool {
        // Read from the registry, not the connection's copy, so switching
        // approvals off in Settings applies at once without a restart.
        let off = registry.host(id: connection.host.id)?.approvalsOff ?? connection.host.approvalsOff
        guard !off.contains(session.tool) else { return false }
        // A Codex, Grok or Antigravity row drawn from a mirror copy the
        // newest poll did not read (its file omitted, too large, left out
        // here, or left for a later snapshot) may show a request the session
        // has since moved past. It points to the terminal until a snapshot
        // ships that file again.
        guard !Self.needsVouch(session.tool) || connection.vouchedSessions.contains(session.id) else { return false }
        let toggles = keystrokeToggles()
        switch session.tool {
        case .grokBuild: return toggles.grok
        case .antigravity: return toggles.antigravity
        default: return true
        }
    }
}
