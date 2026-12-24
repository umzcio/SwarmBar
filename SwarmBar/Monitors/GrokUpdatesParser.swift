import Foundation

/// Maps the tail of a Grok Build session's updates.jsonl to a
/// SessionStatus. Lines are JSON-RPC style envelopes whose
/// params.update.sessionUpdate carries ACP-flavored events:
/// user/agent/thought message chunks, tool_call / tool_call_update, and
/// hook_execution markers (event_name "stop" ends a turn). A trailing
/// ask_user_question tool call is the agent explicitly waiting on the
/// user and surfaces its first question as the prompt.
enum GrokUpdatesParser {
    /// `isOver` says that the pass this belongs to has no time left, and then
    /// nothing was found.
    nonisolated static func parse(tail: String, isOver: () -> Bool = { false }) -> SessionStatus? {
        var sawStop = false
        for raw in lines(of: tail).reversed() {
            guard !isOver() else { return nil }
            guard let line = StrictJSONObject.parsed(raw) as? [String: Any],
                  let params = line["params"] as? [String: Any]
            else { continue }
            let update = (params["update"] as? [String: Any]) ?? params
            guard let kind = update["sessionUpdate"] as? String else { continue }

            switch kind {
            case "hook_execution":
                if (update["event_name"] as? String) == "stop" { sawStop = true }

            case "tool_call":
                if sawStop { return .waitingInput(prompt: "") }
                let title = update["title"] as? String ?? "tool"
                if title == "ask_user_question" {
                    return .waitingInput(prompt: question(from: update) ?? "")
                }
                return .runningTool(activity: "Running \(title)")

            case "tool_call_update":
                return sawStop ? .waitingInput(prompt: "") : .working(activity: "Working…")

            case "agent_message_chunk":
                if sawStop {
                    let text = chunkText(update)
                    return .finishedTurn(
                        fullText: text ?? "",
                        preview: text.map(firstLine) ?? ""
                    )
                }
                return .working(activity: "Responding…")

            case "agent_thought_chunk", "user_message_chunk":
                return sawStop ? .waitingInput(prompt: "") : .working(activity: "Thinking…")

            default:
                continue
            }
        }
        return sawStop ? .waitingInput(prompt: "") : nil
    }

    /// The request a pending permission prompt is about, in full, for the
    /// approval row.
    ///
    /// events.jsonl says that a prompt is open and for which tool. Which of
    /// the tool's calls it is about is told here: by id where the events give
    /// one, and otherwise by the message of the model's it came in. Grok
    /// writes each tool's start down there and each call here, in the same
    /// order, and with a call when its message began to arrive. So once as
    /// many calls of the message are here as tools were started for it, the
    /// newest is the one. Fewer, and the one asked about has yet to be
    /// written, which takes Grok some tenths of a second: the call before it,
    /// answered and still without a result, passed for it in between. The
    /// time of a call itself does not tell them apart. It is taken some
    /// milliseconds after the tool was started, and by then the next can have
    /// been started too.
    ///
    /// A Grok that writes no such times leaves the only unfinished call of the
    /// tool. Not simply the newest: a call made after the gated one (a
    /// read_file queued beside a gated run_command) would put a benign
    /// request beside an Approve that answers the gated one. And "the only
    /// one" is a claim about every call the turn has made, while `tail` may
    /// be a suffix of the file. A gated call whose own record ends before the
    /// suffix starts is simply not in it, and a later call of the same tool
    /// would then pass for the only one. So the text must be shown to hold
    /// every call that could be waiting: either it was read from the file's
    /// start (`fromStart`), or it holds a turn boundary (the stop hook), and
    /// then only the calls after the last boundary are candidates, since a
    /// call from a turn that has ended is not the one a prompt in this turn
    /// is about. With no unique match the row says so and offers the terminal
    /// instead of Approve.
    ///
    /// What the call would do is what the last record of it says. A
    /// PreToolUse hook can rewrite a call: Grok then asks about, and runs,
    /// what the hook made of it, and the row showed, as exact, the command
    /// from before. Grok writes the new one down as an update of the call,
    /// but unless a Notification hook runs as well, only once there is a
    /// result. While it asks there is just the word that a hook ran, not
    /// whether it changed anything. So without that update what is asked is
    /// not known, though most hooks change nothing.
    ///
    /// Nor may a line be passed over in silence. One this could not read (a
    /// call nested too deep, a hole in a host's mirror, a line still being
    /// written) can be the very call being asked about, and a harmless call
    /// to the same tool beside it then passed for the only one. After the
    /// call it can be what a hook made of it.
    nonisolated static func pendingToolCall(
        tail: String, tool: String, callID: String?, fromStart: Bool, message: GrokPrompt.Message? = nil,
        isOver: () -> Bool = { false }
    ) -> WaitingCall {
        // `at` is when the message a call came in began to arrive, one time
        // for all of its calls. `isHooked` is whether a hook ran on it and
        // nothing says what it is now.
        var calls: [(title: String, at: Int64?, rawInput: NSDictionary?, isHooked: Bool)] = []
        // The newest call of each id.
        var indexes: [String: Int] = [:]
        var finished = Set<Int>()
        // How many calls came before the last turn boundary, once one is seen.
        var turnStart: Int?
        // How many came before the last line of the turn that could not be
        // read.
        var missed: Int?
        for raw in lines(of: tail) {
            guard !isOver() else {
                return .unreadable("SwarmBar could not read this \(tool) call in time. Review it in the terminal.")
            }
            guard let line = StrictJSONObject.parsed(raw) as? [String: Any] else {
                missed = calls.count
                continue
            }
            guard let params = line["params"] as? [String: Any] else { continue }
            let update = (params["update"] as? [String: Any]) ?? params
            let id = update["toolCallId"] as? String
            switch update["sessionUpdate"] as? String {
            case "tool_call":
                if let id { indexes[id] = calls.count }
                // Left as parsed: a Swift dictionary can lose one of two
                // names (StrictJSONObject.arguments).
                calls.append((
                    update["title"] as? String ?? "tool",
                    ((params["_meta"] as? [String: Any])?["streamStartMs"] as? NSNumber)?.int64Value,
                    update["rawInput"] as? NSDictionary, false))
            case "tool_call_update":
                guard let index = id.flatMap({ indexes[$0] }) else { continue }
                if let rawInput = update["rawInput"], !(rawInput is NSNull) {
                    calls[index].rawInput = rawInput as? NSDictionary
                    calls[index].isHooked = false
                }
                if let status = update["status"] as? String, ["completed", "failed", "cancelled"].contains(status) {
                    finished.insert(index)
                }
            case "hook_execution":
                switch update["event_name"] as? String {
                case "stop":
                    turnStart = calls.count
                    missed = nil
                case "pre_tool_use":
                    // It runs between the call and its prompt, so it is the
                    // newest call's.
                    if let newest = calls.indices.last { calls[newest].isHooked = true }
                default:
                    break
                }
            default:
                continue
            }
        }
        let tooFarBack = WaitingCall.unreadable(
            "SwarmBar could not read far enough back to tell which \(tool) call Grok is asking about. Review it in the terminal.")
        let reachesBack = fromStart || turnStart != nil
        // The one call it can be, if there is one, and whether what was
        // missed may be it, or a later word of it.
        let found: Int?, isInDoubt: Bool
        if let callID {
            found = indexes[callID]
            isInDoubt = found.map { (missed ?? 0) > $0 } ?? (missed != nil)
        } else if let message, calls.last.map({ $0.at != nil }) ?? true {
            // The calls of the message are the last there are.
            let count = calls.reversed().prefix { ($0.at ?? .min) >= message.at }.count
            let first = calls.count - count, newest = calls.count - 1
            // A line that was missed may be a call of the message that is
            // not here, and after the newest one a later word of that.
            isInDoubt = missed.map { $0 >= (count < message.tools ? first : calls.count) } ?? false
            if count < message.tools, !isInDoubt {
                guard reachesBack || first > 0 else { return tooFarBack }
                return .unreadable(
                    "Grok has not recorded what this \(tool) call would do. Review it in the terminal.")
            }
            found = count > 0 && count == message.tools && calls[newest].title == tool
                && !finished.contains(newest) ? newest : nil
        } else {
            guard reachesBack, calls.last?.at == nil else { return tooFarBack }
            let first = fromStart ? 0 : turnStart ?? 0
            let candidates = calls.indices.filter { $0 >= first && calls[$0].title == tool && !finished.contains($0) }
            found = candidates.count == 1 ? candidates[0] : nil
            isInDoubt = missed != nil
        }
        guard let found, !isInDoubt else {
            return .unreadable(
                "SwarmBar cannot \(isInDoubt ? "read" : "tell") which \(tool) call Grok is asking about. Review it in the terminal.")
        }
        let call = calls[found]
        guard !call.isHooked else {
            return .unreadable(
                "A hook ran on this \(tool) call before Grok asked, and may have changed it. Review it in the terminal.")
        }
        guard let rawInput = call.rawInput else {
            return .unreadable(
                "Grok has not recorded what this \(tool) call would do. Review it in the terminal.")
        }
        // Asked first, since writing a number it reads as infinite (-1e400)
        // raises an exception that nothing in Swift can catch.
        guard var input = StrictJSONObject.arguments(rawInput), JSONSerialization.isValidJSONObject(rawInput),
              let written = try? JSONSerialization.data(
                withJSONObject: rawInput, options: [.sortedKeys, .withoutEscapingSlashes])
        else {
            return .unreadable(
                "SwarmBar cannot read what this \(tool) call would do. Review it in the terminal.")
        }
        let asked = WaitingCall.Asked.grok(tool: call.title, arguments: String(decoding: written, as: UTF8.self))
        // The bare command line is Grok's shell tool's alone, named by the
        // call: a string `command` on any other tool once became the whole
        // first line with the tool's name dropped, so a write or an MCP
        // call carrying one read as a shell command. Taken out of the
        // arguments only once it is known to be a string. removeValue runs
        // before the cast, so removing first dropped an argv array or an
        // object from a prompt still offered as exact; anything else stays
        // an argument and is described as JSON.
        if call.title == Self.shellTool, let command = input["command"] as? String {
            input.removeValue(forKey: "command")
            // The whole command, every line of it, with anything else the
            // call carries (its working directory, say) after it.
            let rest = ApprovalPrompt.describeArguments(input)
            return WaitingCall(prompt: ApprovalPrompt(rest.isEmpty ? command : command + "\n" + rest), asked: asked)
        }
        return WaitingCall(
            prompt: ApprovalPrompt(ApprovalPrompt.describe(
                tool: call.title, arguments: input, acting: ActingArguments.grok)),
            asked: asked)
    }

    /// Split by byte, never by Character: a letter under a megabyte of
    /// combining marks is one Character, and comparing it with a line break
    /// costs what `StrictJSONObject.parsed` keeps a line from costing.
    private nonisolated static func lines(of tail: String) -> [Substring] {
        tail.utf8.split(separator: UInt8(ascii: "\n")).map { Substring($0) }
    }

    /// Grok's shell tool, as its calls name it.
    nonisolated static let shellTool = "run_terminal_command"

    private nonisolated static func question(from update: [String: Any]) -> String? {
        guard let rawInput = update["rawInput"] as? [String: Any],
              let questions = rawInput["questions"] as? [[String: Any]],
              let first = questions.first?["question"] as? String
        else { return nil }
        return firstLine(first)
    }

    private nonisolated static func chunkText(_ update: [String: Any]) -> String? {
        guard let content = update["content"] as? [String: Any] else { return nil }
        return content["text"] as? String
    }

    private nonisolated static func firstLine(_ text: String) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count <= 90 ? trimmed : String(trimmed.prefix(90)) + "…"
    }
}
