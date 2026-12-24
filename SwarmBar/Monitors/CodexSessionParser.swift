import Foundation

/// Maps the tail of a Codex CLI rollout JSONL to a SessionStatus. Lines are
/// {timestamp, type, payload}: event_msg carries lifecycle events
/// (task_started, task_complete, turn_aborted), response_item carries
/// function_call / custom_tool_call and their output pairs.
///
/// Permission prompts: a call whose input asks for escalated sandbox
/// permissions ("sandbox_permissions":"require_escalated", or the legacy
/// "with_escalated_permissions":true) makes the TUI prompt before running,
/// so a trailing escalated call with no matching output line means the
/// prompt is on screen. The rollout itself records the resolution: approve
/// runs the command and appends its output; deny (esc, ExecApproval
/// decision Abort) appends a rejection output.
enum CodexSessionParser {
    static let staleAfter: TimeInterval = 30 * 60

    /// `fromStart` says `tail` was read from the rollout's real start. A
    /// suffix (the usual 64 KB tail) can name an approvable prompt only
    /// when it holds the current turn's start; see `pendingRequest`.
    ///
    /// `asks` says that Codex itself has the session down as waiting on an
    /// approval, or will be asked before anything is answered. Then a call
    /// that carries no word of a prompt can be the one it is about.
    static func parseDetails(
        tail: String, now: Date = .now, reviewer: String? = nil, fromStart: Bool = false, asks: Bool = false
    ) -> ParsedStatus? {
        switch pendingRequest(tail: tail, reviewer: reviewer, fromStart: fromStart, asks: asks) {
        case .waiting(let prompt, let id, let call):
            return ParsedStatus(status: .waitingApproval(command: prompt),
                cwd: nil, attentionEventID: "call:\(id)", codexCall: call)
        case .turnNotRead(let id):
            return ParsedStatus(
                status: .waitingApproval(command: .unreadable(
                    "SwarmBar could not read far enough back to tell which command Codex is asking about. Review it in the terminal.")),
                cwd: nil, attentionEventID: "call:\(id)")
        case .none:
            break
        }
        for raw in CodexRecord.lines(of: tail).reversed() {
            guard let line = CodexRecord.parse(raw),
                  let type = line["type"] as? String,
                  let payload = line["payload"] as? [String: Any]
            else { continue }
            // Worked out only for the record that gives the status. Reading
            // the time a record was written takes ten times as long as the
            // record, and a window can hold thousands that say nothing.
            var stale: Bool {
                let age = (line["timestamp"] as? String)
                    .flatMap { ClaudeSessionParser.date($0) }
                    .map { now.timeIntervalSince($0) }
                return (age ?? 0) > staleAfter
            }

            func result(_ status: SessionStatus) -> ParsedStatus {
                ParsedStatus(status: status, cwd: nil,
                    attentionEventID: status.needsAttention
                        ? "turn:" + ((payload["turn_id"] as? String)
                            ?? StableID.uuid(for: String(raw)).uuidString)
                        : nil)
            }

            switch type {
            case "event_msg":
                switch payload["type"] as? String {
                case "task_complete":
                    guard let message = payload["last_agent_message"] as? String else {
                        return result(.done(summary: "Task complete"))
                    }
                    let status = SessionStatus.finishedTurn(fullText: message, preview: String(message.prefix(90)))
                    return result(stale && status.needsAttention ? .idle : status)
                case "turn_aborted":
                    return result(.idle)
                case "task_started", "user_message":
                    return result(stale ? .idle : .working(activity: "Working…"))
                default:
                    continue
                }
            case "response_item":
                switch payload["type"] as? String {
                case "function_call", "custom_tool_call":
                    let name = payload["name"] as? String ?? "tool"
                    var open = result(stale ? .idle : .runningTool(activity: "Running \(name)"))
                    open.isCallOpen = true
                    return open
                case "function_call_output", "custom_tool_call_output":
                    return result(stale ? .idle : .working(activity: "Working through tool results…"))
                default:
                    continue
                }
            default:
                continue
            }
        }
        return nil
    }

    /// `tail` read as a whole rollout, from its start.
    static func parse(tail: String, now: Date = .now) -> SessionStatus? {
        parseDetails(tail: tail, now: now, fromStart: true)?.status
    }

    /// The request of the one escalated call still waiting in the current
    /// turn, meaning its permission prompt is on screen, with `tail` read
    /// as a whole rollout, from its start.
    static func pendingApproval(tail: String) -> ApprovalPrompt? {
        guard case .waitingApproval(let prompt) = parseDetails(tail: tail, fromStart: true)?.status
        else { return nil }
        return prompt
    }

    /// Whether `tail` has an escalation waiting but does not reach back to
    /// the current turn's start, so a longer read could settle which call
    /// is being asked about.
    static func needsEarlierText(
        tail: String, reviewer: String? = nil, fromStart: Bool, asks: Bool = false
    ) -> Bool {
        if case .turnNotRead = pendingRequest(tail: tail, reviewer: reviewer, fromStart: fromStart, asks: asks) {
            return true
        }
        return false
    }

    /// The reviewer the newest turn_context in this text names, if any.
    /// Codex writes one per turn, with `approvals_reviewer` set by
    /// /permissions: `user` asks the person, `auto_review` has Codex's own
    /// reviewer approve or reject every escalation without asking anyone.
    static func reviewer(inTurnContext raw: Substring) -> String? {
        guard let line = CodexRecord.parse(raw),
              line["type"] as? String == "turn_context",
              let payload = line["payload"] as? [String: Any]
        else { return nil }
        return payload["approvals_reviewer"] as? String
    }

    /// The one call waiting, in its own words, for what answers it
    /// (WaitingCall). The row's text adds a line of its own to the command.
    struct Call: Equatable, Sendable {
        var command: String
        /// The folder it runs in, as Codex spells it, or nil when the text
        /// read does not say.
        var folder: String?
        /// Nil in code mode, where Codex names the command itself.
        var callID: String?
    }

    /// `workdir`, a call's own, in the folder of its turn, joined the way
    /// Codex does it: by text, with empty and `.` parts taken out and `..`
    /// taking the part before it along. No link is followed, and nothing of
    /// Foundation's is used, which strips /private: Codex compares and names
    /// folders by these very bytes.
    static func folder(_ workdir: String?, in cwd: String?) -> String? {
        let slash = UInt8(ascii: "/")
        let base = cwd.flatMap { $0.utf8.first == slash ? $0 : nil }
        guard let workdir, !workdir.isEmpty else { return base }
        var whole = Array(workdir.utf8)
        if whole.first != slash {
            guard let base else { return nil }
            whole = Array(base.utf8) + [slash] + whole
        }
        var parts: [ArraySlice<UInt8>] = []
        for part in whole.split(separator: slash) {
            if part.elementsEqual(".".utf8) { continue }
            if part.elementsEqual("..".utf8) { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + String(decoding: Array(parts.joined(separator: [slash])), as: UTF8.self)
    }

    private enum PendingState {
        case none
        /// The one request waiting, or a statement that there are several.
        case waiting(ApprovalPrompt, id: String, call: Call?)
        /// An escalation is waiting, but the text does not reach back to
        /// the turn's start, so an earlier call of the turn may be waiting
        /// too. `id` is the newest waiting call.
        case turnNotRead(id: String)
    }

    /// What one unanswered call asks for.
    private enum Request {
        /// Its arguments were read and do not ask for escalation. That
        /// proves no prompt SwarmBar can show, but not that Codex asks
        /// nothing: it prompts for unmarked calls too (any untrusted
        /// command under `untrusted`, a sandbox failure under
        /// `on-failure`, a patch outside the writable roots, a command its
        /// exec policy asks about). Alone it makes no row; beside an
        /// escalation it may be the prompt on screen.
        case nothing
        /// A prompt, exact or saying it cannot be read. An exact one comes
        /// with the call's own words.
        case prompt(ApprovalPrompt, command: String? = nil, workdir: String? = nil)
        /// Its arguments could not be read and its source does not spell
        /// out an escalation marker. That is no proof it asks for nothing:
        /// Codex reads code mode with a JavaScript engine, which can build
        /// the value at run time, and function arguments with a JSON reader
        /// that accepts what StrictJSONObject refuses (an escaped or
        /// repeated key), where the marker can be spelled with escapes.
        case unknown
    }

    /// `reviewer` is what the newest turn_context names when the tail
    /// holds none; a turn_context in the tail is newer and wins. Under
    /// `auto_review` an unanswered escalation is waiting on Codex's own
    /// reviewer, which settles it in seconds and never asks the person
    /// (a rejection goes back to the model), so it is no prompt. Any other
    /// or unknown reviewer is treated as the person, as before.
    ///
    /// Every escalation still unanswered in the current turn is a request,
    /// not just the newest call. One response can carry several calls, all
    /// written before the first is answered, and Codex prompts for them in
    /// order, so a row naming the newest put Approve beside a command other
    /// than the one the `y` answered. With more than one escalation
    /// waiting, the row says it cannot tell which is on screen. A call left
    /// unanswered by an earlier turn (interrupted) is over, so each
    /// turn_context or task_started starts the count again.
    ///
    /// Every other unanswered call of the turn counts as possibly waiting
    /// too, of any kind and whatever its arguments say, as does any record
    /// that does not parse: alone it makes no row, since nothing proves a
    /// prompt, but beside a readable escalation it means the one shown may
    /// not be the one on screen. Codex prompts for calls that carry no
    /// escalation marker, and a row that counted only marked calls put
    /// Approve beside a harmless escalation while the `y` answered an
    /// earlier, unshown call. The one call kind left out is an item that
    /// says it is finished and has no call to answer (a web search).
    ///
    /// "Exactly one waits" is a claim about every call of the turn, and
    /// `tail` is usually a suffix of the rollout. An escalated call whose
    /// record ends before the suffix starts is simply not in it, and a
    /// later one would pass for the only one. So a request is named only
    /// when the text holds the whole turn: it was read from the file's
    /// start (`fromStart`), or it holds the turn's own turn_context or
    /// task_started. A raw NUL is never in a rollout, only in a remote
    /// mirror's holes where the helper shipped nothing, so a line holding
    /// one undoes that proof until the next turn starts.
    ///
    /// An output does not always mean the call is over. A code-mode cell
    /// that yields is answered "Script running with cell ID N" while its
    /// program runs on, and a later call inside it can still put a prompt
    /// on screen with no record of its own. Such a cell counts as possibly
    /// waiting until a `wait` on it reports the script completed, failed or
    /// was terminated. A cell outlives the turn that started it (the model
    /// can wait on it a turn later), so turn boundaries do not reset it.
    /// One that yielded before the text read began is not seen here, so a
    /// request named from a suffix is exact only for its turn: CodexMonitor
    /// holds it to CodexCellLedger, which reads the whole file for cells,
    /// before the row offers Approve.
    ///
    /// Not where Codex says that it asks (`asks`). Then the calls that carry
    /// no marker are requests like the others.
    private static func pendingRequest(
        tail: String, reviewer: String? = nil, fromStart: Bool, asks: Bool
    ) -> PendingState {
        let scan = scan(tail, reviewer: reviewer, fromStart: fromStart)
        guard scan.reviewer != "auto_review" else { return .none }
        var waiting: [(prompt: ApprovalPrompt, id: String, call: Call?)] = []
        var unknown = scan.unparsed + scan.runningCells.count
        for call in scan.unanswered {
            let callId = call["call_id"] as? String
            guard ["custom_tool_call", "function_call"].contains(call["type"] as? String) else {
                unknown += 1
                continue
            }
            switch request(in: call, asks: asks) {
            case .nothing, .unknown:
                unknown += 1
            case .prompt(let prompt, let command, let workdir):
                // A call with no id can never be matched to its answer, so
                // it is never the one request shown.
                guard let callId else {
                    unknown += 1
                    continue
                }
                let isCodeMode = call["type"] as? String == "custom_tool_call"
                waiting.append((prompt, callId, command.map {
                    Call(command: $0, folder: folder(workdir, in: scan.turnCwd), callID: isCodeMode ? nil : callId)
                }))
            }
        }
        guard let newest = waiting.last else { return .none }
        guard scan.wholeTurn else { return .turnNotRead(id: newest.id) }
        guard waiting.count == 1, unknown == 0 else {
            return .waiting(.unreadable(
                "Codex has more than one command waiting, and SwarmBar cannot tell which one it is asking about. Review it in the terminal."),
                id: newest.id, call: nil)
        }
        return .waiting(newest.prompt, id: newest.id, call: newest.prompt.offersApprove ? newest.call : nil)
    }

    /// Whether another thread of a session, a subagent with its own
    /// rollout, may have a prompt on screen in the same Codex terminal, or
    /// nil when `tail` cannot tell because it does not reach back to the
    /// thread's current turn.
    ///
    /// It may when a call of its current turn has no output yet, a line of
    /// it does not parse, or a code-mode cell it started is still running,
    /// by the same rules as `pendingRequest`. It may not when that turn has
    /// ended (nothing of an ended turn is still waiting), or when the
    /// turn's own turn_context runs it under approval_policy `never` or the
    /// `auto_review` reviewer, which ask nobody. A running cell counts
    /// either way.
    static func mayBeAsking(tail: String, fromStart: Bool) -> Bool? {
        let scan = scan(tail, reviewer: nil, fromStart: fromStart)
        if !scan.runningCells.isEmpty { return true }
        if scan.turnEnded { return false }
        if scan.turnPolicy == "never" || scan.turnReviewer == "auto_review" { return false }
        if !scan.unanswered.isEmpty || scan.unparsed > 0 { return true }
        return scan.wholeTurn ? false : nil
    }

    /// What one pass over a rollout's text found about its current turn.
    private struct Scan {
        /// The current turn's calls with no output yet.
        var unanswered: [[String: Any]]
        /// Lines of the current turn that did not parse.
        var unparsed: Int
        /// Code-mode cells reported running and not since reported over.
        var runningCells: Set<String>
        /// Whether the text holds the current turn from its start.
        var wholeTurn: Bool
        /// The newest reviewer, starting from the caller's.
        var reviewer: String?
        /// The current turn's approval_policy and reviewer, from its own
        /// turn_context, or nil when the text does not hold it.
        var turnPolicy: String?
        var turnReviewer: String?
        /// The folder of the current turn, from the same record.
        var turnCwd: String?
        /// Whether the current turn ended (task_complete or turn_aborted)
        /// with nothing after it.
        var turnEnded: Bool
    }

    /// Code-mode cells reported running and not since reported over, read
    /// record by record in file order. One rule for the tail `scan` reads
    /// and for the whole-file pass of CodexCellLedger, so the two cannot
    /// disagree about which cells are running.
    struct CodeModeCells: Sendable {
        private(set) var running: Set<String> = []
        /// Each `wait` call's id and the cell it names, until its output.
        private(set) var waits: [String: String] = [:]

        /// How many ids are held, so a caller can bound it.
        var tracked: Int { running.count + waits.count }

        /// Applies one response_item payload. A yield output starts a cell;
        /// a `wait` names the cell its output reports on, and that output
        /// ends the cell only when it says the script is over. Anything
        /// else, including a status this does not know, leaves it running.
        mutating func apply(_ payload: [String: Any]) {
            guard let type = payload["type"] as? String,
                  let callId = payload["call_id"] as? String
            else { return }
            if type.hasSuffix("_call_output") {
                let text = CodexSessionParser.outputText(payload)
                let waited = waits.removeValue(forKey: callId)
                if let cell = CodexSessionParser.runningCell(in: text) {
                    running.insert(cell)
                } else if let waited, CodexSessionParser.reportsScriptOver(text) {
                    running.remove(waited)
                }
            } else if type == "function_call", payload["name"] as? String == "wait",
                      let cell = CodexSessionParser.waitedCell(payload) {
                waits[callId] = cell
            }
        }
    }

    private static func scan(_ tail: String, reviewer: String?, fromStart: Bool) -> Scan {
        var answered = Set<String>()
        var lines: [[String: Any]] = []
        var cells = CodeModeCells()
        var result = Scan(
            unanswered: [], unparsed: 0, runningCells: [], wholeTurn: fromStart,
            reviewer: reviewer, turnPolicy: nil, turnReviewer: nil, turnEnded: false)
        func turnStarts() {
            lines.removeAll()
            result.unparsed = 0
            result.wholeTurn = true
            result.turnEnded = false
        }
        for raw in CodexRecord.lines(of: tail) {
            if raw.utf8.contains(0) {
                result.wholeTurn = false
                result.unparsed += 1
                result.turnEnded = false
                continue
            }
            guard let line = CodexRecord.parse(raw) else {
                result.unparsed += 1
                result.turnEnded = false
                continue
            }
            guard let payload = line["payload"] as? [String: Any] else { continue }
            if line["type"] as? String == "turn_context" {
                // Only one naming its reviewer starts a turn, as it always
                // has here; task_started, written just before it, does too.
                if let named = payload["approvals_reviewer"] as? String {
                    result.reviewer = named
                    turnStarts()
                }
                result.turnPolicy = payload["approval_policy"] as? String
                result.turnReviewer = payload["approvals_reviewer"] as? String
                result.turnCwd = payload["cwd"] as? String
                continue
            }
            guard let type = payload["type"] as? String else { continue }
            switch line["type"] as? String {
            case "event_msg" where type == "task_started":
                turnStarts()
                result.turnPolicy = nil
                result.turnReviewer = nil
                result.turnCwd = nil
            case "event_msg" where type == "task_complete" || type == "turn_aborted":
                result.turnEnded = true
            case "response_item":
                cells.apply(payload)
                if type.hasSuffix("_call_output"), let callId = payload["call_id"] as? String {
                    answered.insert(callId)
                } else if type == "custom_tool_call" || type == "function_call" {
                    lines.append(payload)
                    result.turnEnded = false
                } else if type.hasSuffix("_call") {
                    // Another kind of call (local_shell_call, or one a later
                    // Codex adds), which SwarmBar cannot show. It may be
                    // the prompt on screen until it is answered, unless it
                    // has no call to answer and says it is finished.
                    if payload["call_id"] is String || payload["status"] as? String != "completed" {
                        lines.append(payload)
                        result.turnEnded = false
                    }
                }
            default:
                break
            }
        }
        result.runningCells = cells.running
        result.unanswered = lines.filter { call in
            guard let callId = call["call_id"] as? String else { return true }
            return !answered.contains(callId)
        }
        return result
    }

    /// An output's text: a string, or the first input_text item of a list.
    private static func outputText(_ payload: [String: Any]) -> String {
        if let text = payload["output"] as? String { return text }
        if let items = payload["output"] as? [[String: Any]], let first = items.first {
            return first["text"] as? String ?? ""
        }
        return ""
    }

    /// The cell an output says is still running, from Codex's own first
    /// line, "Script running with cell ID <id>".
    private static func runningCell(in text: String) -> String? {
        let marker = "Script running with cell ID "
        guard text.hasPrefix(marker) else { return nil }
        let cell = text.dropFirst(marker.count).prefix { !$0.isWhitespace }
        return cell.isEmpty ? nil : String(cell)
    }

    /// Whether a `wait` output says the script is over. Anything else,
    /// including a status this does not know, leaves the cell running.
    private static func reportsScriptOver(_ text: String) -> Bool {
        ["Script completed", "Script failed", "Script terminated", "Script error"]
            .contains { text.hasPrefix($0) }
    }

    /// The cell a code-mode `wait` call names.
    private static func waitedCell(_ payload: [String: Any]) -> String? {
        guard let input = payload["arguments"] as? String,
              let arguments = CodexRecord.parse(input[...])
        else { return nil }
        if let cell = arguments["cell_id"] as? String { return cell }
        if let cell = arguments["cell_id"] as? Int { return String(cell) }
        return nil
    }

    /// What one unanswered call asks for.
    private static func request(in latest: [String: Any], asks: Bool) -> Request {
        let input = (latest["input"] as? String) ?? (latest["arguments"] as? String) ?? ""

        // The call's arguments, read as data. A function_call's arguments
        // are JSON. A custom_tool_call ("code mode") is a JavaScript
        // program, and only the one shape whose single exec_command call
        // takes a literal object is read: anywhere else the command that
        // runs can differ from any literal in the source (a comment, an
        // earlier call, a variable), so no literal is shown as if it were.
        //
        // Code mode is the custom tool named exactly `exec`, whose every
        // call runs a fresh program against Codex's own `tools`. Another
        // freeform tool can keep state between calls (a JavaScript REPL
        // that rebound `tools` or `text` a call earlier), so the same text
        // there says nothing about what runs, and it is never read.
        let isFunctionCall = latest["type"] as? String == "function_call"
        let isCodeMode = latest["type"] as? String == "custom_tool_call"
            && latest["name"] as? String == "exec"
        let arguments: [String: Any]?
        if isFunctionCall {
            arguments = StrictJSONObject.parse(in: input, from: input.startIndex)
                .flatMap { parsed in
                    input.unicodeScalars[parsed.end...].allSatisfy(\.properties.isWhitespace)
                        ? parsed.object : nil
                }
        } else if isCodeMode {
            arguments = codeModeArguments(input)
        } else {
            arguments = nil
        }
        guard let arguments else {
            // Unreadable, but it may still be a prompt. Say so rather than
            // either inventing a command or hiding a prompt that is there.
            guard asks || mentionsEscalation(input) else { return .unknown }
            return .prompt(.unreadable(
                "SwarmBar cannot read the exact command Codex is asking to run. Review it in the terminal."))
        }
        guard asks || isEscalated(arguments) else { return .nothing }
        // Code mode is only ever read as its one exec_command call.
        let tool = isFunctionCall ? latest["name"] as? String : "exec_command"
        guard let tool, let command = command(in: arguments, tool: tool),
              showsEverything(arguments, tool: tool)
        else {
            return .prompt(.unreadable(
                "SwarmBar cannot read the exact command Codex is asking to run. Review it in the terminal."))
        }
        let workdir = arguments["workdir"] as? String
        return .prompt(
            ApprovalPrompt(command + (workdir.map { "\nworkdir: \($0)" } ?? "")), command: command, workdir: workdir)
    }

    /// Whether the row, which shows the command and `workdir`, accounts for
    /// every argument of the call. Each other argument must be one known
    /// not to change what runs, where, or with what authority, with a value
    /// that keeps it so.
    ///
    /// The row used to drop whatever it did not show and still call the
    /// request exact. exec_command's `shell` names the program the command
    /// is handed to, `login` which startup files it reads first,
    /// `environment_id` where it runs, and `tty: true` keeps it open for
    /// later input, so a harmless `cmd` could be approved while something
    /// else ran unsandboxed. An argument a later Codex adds is unknown here
    /// and treated the same way.
    ///
    /// `prefix_rule` only fills Codex's "don't ask again" choice, which the
    /// `y` hotkey (approve once) never picks, and `justification` is only
    /// the question Codex asks, so neither changes what is approved.
    private static func showsEverything(_ arguments: [String: Any], tool: String) -> Bool {
        let anyValue: (Any) -> Bool = { _ in true }
        func isJSONBool(_ value: Any) -> Bool {
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        var allowed: [String: (Any) -> Bool] = [
            "workdir": { $0 is String },
            "sandbox_permissions": { ["require_escalated", "use_default"].contains($0 as? String) },
            "with_escalated_permissions": isJSONBool,
            "justification": anyValue,
            "prefix_rule": anyValue,
        ]
        switch tool {
        case "exec_command":
            allowed["cmd"] = anyValue
            allowed["yield_time_ms"] = anyValue
            allowed["max_output_tokens"] = anyValue
            allowed["tty"] = { isJSONBool($0) && ($0 as? Bool) == false }
        case "shell_command", "shell":
            allowed["command"] = anyValue
            allowed["timeout_ms"] = anyValue
        default:
            return false
        }
        return arguments.allSatisfy { key, value in allowed[key]?(value) ?? false }
    }

    private static func mentionsEscalation(_ input: String) -> Bool {
        input.contains("require_escalated") || input.contains("with_escalated_permissions")
    }

    private static func isEscalated(_ arguments: [String: Any]) -> Bool {
        arguments["sandbox_permissions"] as? String == "require_escalated"
            || arguments["with_escalated_permissions"] as? Bool == true
    }

    /// The command the named tool runs: exec_command's `cmd`,
    /// shell_command's `command` string, or the legacy shell tool's argv,
    /// whose `bash -lc <script>` form is shown as the script itself.
    ///
    /// Chosen by the tool's name, never by which keys are present. Each
    /// tool ignores the others' fields, so a call to `shell` carrying a
    /// decoy `cmd` beside its real `command` would show the decoy while
    /// Approve ran the command. A call holding both fields, or a tool not
    /// named here, has no command SwarmBar can vouch for.
    private static func command(in arguments: [String: Any], tool: String) -> String? {
        guard (arguments["cmd"] == nil) != (arguments["command"] == nil) else { return nil }
        switch tool {
        case "exec_command":
            return arguments["cmd"] as? String
        case "shell_command":
            return arguments["command"] as? String
        case "shell":
            break
        default:
            return nil
        }
        guard let argv = arguments["command"] as? [String], !argv.isEmpty else { return nil }
        let shells: Set<String> = ["bash", "sh", "zsh", "/bin/bash", "/bin/sh", "/bin/zsh"]
        if argv.count == 3, shells.contains(argv[0]), ["-lc", "-c"].contains(argv[1]) {
            return argv[2]
        }
        return argv.map(displayQuoted).joined(separator: " ")
    }

    /// A word as a shell would need it written. Quoted by scalar through
    /// the shared `shellQuoted`: a quote fused with a combining mark is a
    /// Character that is not "'", so a Character replace left it bare, and
    /// the row then showed one argument as a quote, a `;` and a command.
    private static func displayQuoted(_ word: String) -> String {
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:,+@%")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return shellQuoted(word)
    }

    /// The arguments of a code-mode program that is exactly one of
    ///
    ///     [const|let|var <name> =] await tools.exec_command({ ... });
    ///     text(<name>.output);
    ///
    ///     text(await tools.exec_command({ ... }));
    ///
    /// with nothing else in it, or nil. The second is what Codex 0.167
    /// writes. The object may use bare keys as Codex does, read by
    /// StrictJSONObject.parseJavaScriptLiteral only where it means what the
    /// JSON shown means. Any other program, including one with a comment,
    /// a second call or a computed argument, is not read.
    static func codeModeArguments(_ program: String) -> [String: Any]? {
        let identifier = "[A-Za-z_$][A-Za-z0-9_$]*"
        let shapes = [
            (head: "^\\s*(?:(?:const|let|var)\\s+\(identifier)\\s*=\\s*)?await\\s+tools\\.exec_command\\(\\s*",
             textWrapped: false),
            (head: "^\\s*text\\(\\s*await\\s+tools\\.exec_command\\(\\s*",
             textWrapped: true),
        ]
        for shape in shapes {
            guard let headRange = program.range(of: shape.head, options: .regularExpression),
                  let parsed = StrictJSONObject.parseJavaScriptLiteral(in: program, from: headRange.upperBound)
            else { continue }
            guard isAcceptedTail(Array(program.unicodeScalars[parsed.end...]), textWrapped: shape.textWrapped)
            else { continue }
            return parsed.object
        }
        return nil
    }

    /// Whether what follows the call's object literal is exactly
    ///
    ///     ) [;] { text(<name>[.<name>]...) [;] }      (the assigned form)
    ///     ) ) [;]                                      (the text-wrapped form)
    ///
    /// with whitespace anywhere a `\s*` stood in the patterns these
    /// replace, and nothing else.
    ///
    /// Scanned by hand, each scalar looked at once. The text is model
    /// written, and the pattern for the first form ended its repeated group
    /// in two whitespace runs that could split the same spaces any number
    /// of ways, so a long run of `text(…)` statements followed by anything
    /// it refused backtracked exponentially, and the Codex monitor (or a
    /// remote host's whole discovery) never finished another pass.
    private static func isAcceptedTail(_ scalars: [Unicode.Scalar], textWrapped: Bool) -> Bool {
        var index = 0
        func skipSpace() {
            while index < scalars.count, scalars[index].properties.isWhitespace { index += 1 }
        }
        func eat(_ word: String) -> Bool {
            let expected = Array(word.unicodeScalars)
            guard index + expected.count <= scalars.count,
                  scalars[index..<index + expected.count].elementsEqual(expected)
            else { return false }
            index += expected.count
            return true
        }
        func identifier() -> Bool {
            func isStart(_ s: Unicode.Scalar) -> Bool {
                s.isASCII && (s.properties.isAlphabetic || s == "_" || s == "$")
            }
            guard index < scalars.count, isStart(scalars[index]) else { return false }
            index += 1
            while index < scalars.count, isStart(scalars[index]) || ("0"..."9").contains(scalars[index]) {
                index += 1
            }
            return true
        }
        // `;?` then whitespace, as the patterns had it.
        func optionalSemicolon() {
            _ = eat(";")
            skipSpace()
        }

        skipSpace()
        guard eat(")") else { return false }
        skipSpace()
        if textWrapped {
            guard eat(")") else { return false }
            skipSpace()
            optionalSemicolon()
            return index == scalars.count
        }
        optionalSemicolon()
        while index < scalars.count {
            guard eat("text(") else { return false }
            skipSpace()
            guard identifier() else { return false }
            while eat(".") {
                guard identifier() else { return false }
            }
            skipSpace()
            guard eat(")") else { return false }
            skipSpace()
            optionalSemicolon()
        }
        return true
    }

    /// The first line of a rollout file is session_meta with cwd and id,
    /// and what `isSubagent` reads.
    ///
    /// Only that line is read. A session_meta further on is another
    /// thread's, copied in with the history a fork starts from. And looking
    /// for one in every line of a head left what a head costs to whoever
    /// wrote it: one of two-byte lines took two hundred times what a real
    /// one does, for each such rollout at every poll it grew in.
    ///
    /// Split as bytes. The line runs to some 25 KB and is read for every
    /// rollout that changed, and as text finding its end took longer than
    /// everything else a head takes together.
    static func meta(head: String) -> (cwd: String?, sessionId: String?, isSubagent: Bool) {
        guard let first = head.utf8.split(separator: UInt8(ascii: "\n"), maxSplits: 1).first,
              let line = CodexRecord.parse(Substring(first)),
              line["type"] as? String == "session_meta",
              let payload = line["payload"] as? [String: Any]
        else { return (nil, nil, false) }
        return (payload["cwd"] as? String, payload["session_id"] as? String,
                payload["thread_source"] as? String == "subagent")
    }

    /// Whether this rollout belongs to a subagent rather than to the
    /// session a person is talking to.
    ///
    /// Codex gives every spawned subagent its own rollout file next to its
    /// parent's, so without this one Codex run fills the popover: of 172
    /// rollouts on the machine where this was found, 147 were subagents.
    ///
    /// Taken from Codex's own `thread_source`, which is `subagent` for a
    /// spawned thread and `user` for a real one. Rollouts written before
    /// multi-agent support have no marker at all, and those are kept: an
    /// absent field means "not known to be a subagent", and treating it as
    /// one would silently hide genuine sessions.
    static func isSubagent(head: String) -> Bool {
        meta(head: head).isSubagent
    }
}
