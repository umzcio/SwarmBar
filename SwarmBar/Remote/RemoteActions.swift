import Foundation
import os

/// How a remote row's Approve and Deny can reach its prompt, if at all.
enum RemoteAnswerability: Equatable {
    /// A relayed hook request is held here, so the decision goes back as
    /// its reply. Claude Code and OpenCode only.
    case held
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
}

extension SSHChannel: RemoteRequesting {}

private let remoteAnswerLog = Logger(subsystem: "app.swarmbar.SwarmBar", category: "remote")

/// What a remote reply tells the composer when it did not submit. Every
/// message from the moment a paste may have landed says the text may be
/// in the composer, so nobody presses Send again and pastes it twice.
private enum ReplyMessage {
    static func noPane(_ host: String) -> String {
        "This session isn't in tmux on \(host), so reply in its terminal."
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

extension RemoteMonitorSupervisor: RemoteActing {
    func answerability(for session: AgentSession) -> RemoteAnswerability {
        switch session.tool {
        case .claudeCode, .openCode:
            // Only a held request can take a decision, and a hold can end
            // at any moment (answered elsewhere, timed out, its helper
            // gone), so this is asked afresh every time.
            return hookServer?.isHolding(sessionID: session.id) == true ? .held : .terminalOnly
        case .codex, .kimiCode, .bearCode, .grokBuild, .antigravity:
            return keystrokeTarget(for: session) == nil ? .terminalOnly : .keystrokes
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
            remoteAnswerLog.notice("reply: \(session.tool.rawValue, privacy: .public) on \(host, privacy: .public) has no pane, nothing sent")
            return .failed(sharesPid(session) ? ReplyMessage.sharedPid(host) : ReplyMessage.noPane(host))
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
        func capture() async -> String? {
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
        // A row can be a poll behind its pane, which may already show a
        // question or a permission gate.
        guard !TerminalFocuser.showsSelector(before) else {
            remoteAnswerLog.notice("reply: \(host, privacy: .public) shows a selector, nothing sent")
            return .failed(ReplyMessage.selectorShown(host))
        }
        let seen = RemoteAnswerPlan.occurrences(of: probe, in: before)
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
        guard RemoteAnswerPlan.occurrences(of: probe, in: after) > seen else {
            return .failed(ReplyMessage.notVisible(host))
        }
        guard !TerminalFocuser.showsSelector(after, typed: pasted) else {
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
            case .notSent(let reason):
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

    /// `answer`, awaitable, and saying whether keys were sent. Whenever it
    /// sends nothing the row is left exactly as it was, still asking, so
    /// the user answers at the terminal rather than trusting a row that
    /// moved on for keys that never landed.
    @discardableResult
    func performAnswer(_ session: AgentSession, allow: Bool) async -> Bool {
        let host = session.host ?? "?"
        // Claude Code and OpenCode are never typed at, pane or not: their
        // only answer is the held one, which the store has already tried.
        guard answerability(for: session) == .keystrokes,
              let target = keystrokeTarget(for: session)
        else {
            remoteAnswerLog.notice("answer: \(session.tool.rawValue, privacy: .public) on \(host, privacy: .public) has no keystroke channel, nothing sent")
            return false
        }
        // A second click while the first is in flight would read the same
        // screen and could press into whatever the first answer left behind.
        guard answering.insert(session.id).inserted else {
            remoteAnswerLog.notice("answer: already answering on \(host, privacy: .public), nothing sent")
            return false
        }
        defer { answering.remove(session.id) }

        let toggles = keystrokeToggles()
        let route = ApprovalRouter.route(
            tool: session.tool, allow: allow,
            in: .init(
                grokKeystrokes: toggles.grok, antigravityKeystrokes: toggles.antigravity,
                // A remote row is never a mock, whatever its path.
                hasProjectPath: true))
        let requester = requester(target.connection)
        let pane: JSONValue = .object([
            "socket": .string(target.pane.socket), "id": .string(target.pane.id),
        ])

        var screen: String?
        if RemoteAnswerPlan.needsScreen(route) {
            do {
                screen = RemoteAnswerPlan.screen(
                    fromCapture: try await requester.request("capture", ["pane": pane], timeout: .seconds(30)))
            } catch {
                remoteAnswerLog.notice("answer: capture on \(host, privacy: .public) failed, nothing sent: \(String(describing: error), privacy: .public)")
                return false
            }
        }
        let choose = allow ? TuiPromptLayout.approveOnceOption(in:) : TuiPromptLayout.rejectOption(in:)
        // A Kimi-family digit is bound to the request the row showed, as on
        // this Mac (SessionStore.answerNumberedPrompt): it must be the one
        // request the session's relayed hooks say is waiting, and the
        // captured pane must draw it as the panel at its bottom. A pane
        // drawing another call presses nothing.
        var kimi: (shown: ApprovalPrompt, request: KimiRequestLedger.Request?)?
        if case .waitingApproval(let shown) = session.status {
            kimi = (shown, KimiRequests.answerable(session.id))
        }
        guard var command = RemoteAnswerPlan.command(
            route: route, screen: screen, choose: choose, tool: session.tool, kimi: kimi)
        else {
            remoteAnswerLog.notice("answer: no readable prompt for \(session.tool.rawValue, privacy: .public) on \(host, privacy: .public), nothing sent")
            return false
        }
        // Codex's hotkey and Antigravity's gate say nothing about which call
        // they answer: `y` reads nothing, and agy's selector reads the same
        // on every gate. The row can be a poll behind, and one snapshot can
        // pair the database from before a call settled with a pane showing
        // the next call's gate. So the keys wait for rows built from a
        // snapshot taken after the click (and after the capture above),
        // which must still show this very request, as the local path
        // re-reads the rollout or the conversation database at press time.
        // A poll counts only if it read that request's own files: one that
        // omitted them redraws the old row from the mirror's old copy, and
        // the keystrokeTarget check below refuses a row no poll vouched for.
        if Self.needsStateAfterClick(session.tool) {
            guard await freshState(target.connection, session.tool),
                  store.sessions.contains(where: { $0.id == session.id })
            else {
                remoteAnswerLog.notice("answer: no state read after the click on \(host, privacy: .public), nothing sent")
                return false
            }
        }
        if session.tool == .grokBuild {
            // Every Grok gate draws the same options with the cursor in the
            // same place, so the screen cannot say which call it is for.
            // The press is bound to the request the row showed, through
            // Grok's own record of it (GrokAnswerCheck.remoteBinding).
            let mirror = target.connection.mirror, hostID = target.connection.host.id
            let homes = target.connection.lastSnapshot?.homes.map(\.path) ?? [], id = session.id
            let binding = await Task.detached {
                GrokAnswerCheck.remoteBinding(sessionID: id, hostID: hostID, homes: homes, mirror: mirror)
            }.value
            guard case .waitingApproval(let shown) = session.status, let binding,
                  GrokAnswerCheck.mayAnswer(shown: shown, pending: binding.prompt)
            else {
                remoteAnswerLog.notice("answer: Grok on \(host, privacy: .public) is not asking what the row showed, nothing sent")
                return false
            }
            command.events = binding.events
        }
        // The capture was a round trip. A snapshot that landed meanwhile
        // may show the request answered, or another in its place, and the
        // keys must not answer that one.
        guard store.isStillAsking(session) else {
            remoteAnswerLog.notice("answer: the request on \(host, privacy: .public) changed while reading the prompt, nothing sent")
            return false
        }
        // The capture was a round trip, and the host may have gone dark or
        // its helper restarted meanwhile. Sending now would start ssh again
        // and aim by a pane map from before the gap.
        guard let current = keystrokeTarget(for: session),
              current.pane == target.pane, current.process.pid == target.process.pid
        else {
            remoteAnswerLog.notice("answer: \(host, privacy: .public) changed while reading the prompt, nothing sent")
            return false
        }

        let reply: Data
        do {
            // pid and comm let the helper re-read its process table at press
            // time and refuse if that pid is gone, is another agent, or no
            // longer sits in this pane.
            reply = try await requester.request("keys", [
                "pane": pane,
                "keys": .array(command.keys.map(JSONValue.string)),
                "expect": command.expectJSON,
                "pid": .int(target.process.pid),
                "comm": .string(target.process.comm),
            ], timeout: .seconds(30))
        } catch {
            remoteAnswerLog.notice("answer: keys on \(host, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return false
        }
        switch RemoteAnswerPlan.keysOutcome(from: reply) {
        case .sent:
            store.noteRemoteAnswerSent(session, allow: allow)
            return true
        case .notSent(let reason):
            remoteAnswerLog.notice("answer: keys on \(host, privacy: .public) not sent: \(reason, privacy: .public)")
            return false
        }
    }

    /// Tools whose keys are tied to no particular request, so a remote
    /// answer needs the host's state read after the click.
    nonisolated static func needsStateAfterClick(_ tool: AgentTool) -> Bool {
        tool == .codex || tool == .antigravity
    }

    /// Tools whose request is told from files the mirror may hold only an
    /// old copy of, so a row takes keys only while the newest poll read them
    /// (RemoteStateVouch). Grok's needs no state read after the click as
    /// well: the helper holds the press to what its events said then.
    nonisolated static func needsVouch(_ tool: AgentTool) -> Bool {
        needsStateAfterClick(tool) || tool == .grokBuild
    }

    /// Asks the host's monitor for a poll now and waits until one that sent
    /// its request after this call has synced the tool's rows. False when
    /// none does in time (a failing, paused or disabled host), and then
    /// nothing is pressed.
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

    private typealias PaneTarget = (
        process: RemoteProcessRecord, pane: RemotePane, connection: RemoteHostConnection)

    /// The process and pane a session's keys or reply go to and the
    /// connection that reaches them, or nil when nothing can be typed there.
    ///
    /// The pane is the one its own process runs in, matched by pid in the
    /// snapshot last applied in full. Two agents can share a pane (a codex
    /// started inside a claude), which is fine: the keys are chosen and
    /// confirmed against what that pane shows.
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
    private func paneTarget(for session: AgentSession, forAnswer: Bool = false) -> PaneTarget? {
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
            guard let pid = session.pid, !sharesPid(session) else { return nil }
            process = processes.first { $0.pid == Int(pid) && $0.isRun(by: owner) }
        }
        guard let process, process.isRun(by: owner), let pane = process.pane,
              ProbeResult.tool(forProcess: process.comm) == session.tool,
              !Self.pidFromOwnRecord(session.tool) || process.startedAt != nil
        else { return nil }
        return (process, pane, connection)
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

    /// `paneTarget`, for an approval: also nil when approvals are off for
    /// this tool on this host, its keystroke switch is off, or, for Codex,
    /// Grok and Antigravity, the newest poll did not read the row's state
    /// files.
    private func keystrokeTarget(for session: AgentSession) -> PaneTarget? {
        guard let target = paneTarget(for: session, forAnswer: true) else { return nil }
        let connection = target.connection
        // Read from the registry, not the connection's copy, so switching
        // approvals off in Settings applies at once without a restart.
        let off = registry.host(id: connection.host.id)?.approvalsOff ?? connection.host.approvalsOff
        guard !off.contains(session.tool) else { return nil }
        // A Codex, Grok or Antigravity row drawn from a mirror copy the
        // newest poll did not read (its file omitted, too large, left out
        // here, or left for a later snapshot) may show a request the session
        // has since moved past, and its keys name no request. It points to
        // the terminal until a snapshot ships that file again.
        if Self.needsVouch(session.tool),
           !connection.vouchedSessions.contains(session.id) {
            return nil
        }
        let toggles = keystrokeToggles()
        switch session.tool {
        case .grokBuild where !toggles.grok: return nil
        case .antigravity where !toggles.antigravity: return nil
        default: return target
        }
    }
}
