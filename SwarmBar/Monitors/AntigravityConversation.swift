import Foundation
import SQLite3

/// Reads a live conversation's own database, `conversations/<id>.db`, for
/// the one thing its transcript cannot report: a question waiting on the
/// user right now.
///
/// The transcript writes a line when a step FINISHES, so a prompt sitting
/// on screen has no line at all. It is only in the `steps` table, and the
/// row sampled live while agy asked "Do you approve writing a file
/// containing 'hello'?" looked like this:
///
///     idx  step_type  status  metadata
///     3    15         3       (the planner response, already written out)
///     4    138        9       ask_question, {"questions":[...]}
///
/// The `permissions` blob column is NOT how a prompt is recorded. It was
/// NULL on the pending step, as it has been on every step ever sampled.
/// It looked like the obvious place and it is not the place.
///
/// The status is. Its numbers are agy's own, read out of the schema that
/// the 1.6.1 binary carries: 9 is WAITING, and agy too takes that and
/// nothing else for a step that asks somebody, though it answers some of
/// those itself (`ownAnswerTime`). Any number but 3 once counted as a call
/// that might be waiting, with the terminal to say whether it was. So a call
/// that had failed, or one cleared out of a long conversation, kept its
/// session at "Running tool" for good, and beside a call that did wait it
/// made two.
enum AntigravityConversation {
    /// WAITING, for a person.
    nonisolated static let waitingStatus = 9
    /// PENDING, RUNNING, GENERATING and QUEUED.
    nonisolated static let goingStatuses = [1, 2, 8, 11]
    /// DONE, INVALID, CLEARED, CANCELED, ERROR, HALTED and INTERRUPTED.
    nonisolated static let overStatuses = [3, 4, 5, 6, 7, 10, 12]

    /// How long a step has to have waited before it asks a person.
    ///
    /// agy has every call that needs permission wait, and then answers some by
    /// itself: file writes in one of its modes, everything in another. A look
    /// that fell in between raised an alert for something nobody was asked.
    /// Of some four hundred waits in real databases agy ended four in five,
    /// each within twenty milliseconds, and nobody ended one within a second.
    nonisolated static let ownAnswerTime: TimeInterval = 0.5

    /// Past this a step's metadata is not read at all: the step counts as a
    /// call SwarmBar cannot read, and the row offers the terminal. A file
    /// write carries the file in its arguments, so this is several times
    /// what a model writes in one call, but a remote host can ship far more
    /// than any real step holds, and a click waits while it is read: up to
    /// some two tenths of a second for this much.
    nonisolated static let maxMetadataBytes = 2 << 20
    /// The same for its payload, which holds the metadata again among the
    /// rest of the step.
    nonisolated static let maxPayloadBytes = 2 * maxMetadataBytes

    /// Why a request is not offered for approval.
    nonisolated static let unreadableReason =
        "SwarmBar cannot read what Antigravity is asking to do. Review it in the terminal."
    nonisolated static let severalReason =
        "Antigravity may have more than one call waiting, and SwarmBar cannot tell which one it is asking about. Review it in the terminal."
    nonisolated static let mismatchReason =
        "SwarmBar cannot tell whether Antigravity is asking about this call alone. Review it in the terminal."
    nonisolated static let subagentReason =
        "This conversation has started a subagent, which may be asking too, and SwarmBar cannot tell which request is on screen. Review it in the terminal."
    nonisolated static let sharedReason =
        "Antigravity holds another conversation open in the same process, and SwarmBar cannot tell which one is on screen. Review it in the terminal."

    /// What the steps of a conversation that are not over say it is doing.
    enum State: Sendable, Equatable {
        /// It asks somebody this.
        case asking(Pending)
        /// It asks nobody, and is at work on a call described so.
        case running(String)
    }

    /// A step that waits for a person. Two very different things arrive here.
    ///
    /// One is agy's `ask_question` tool, whose arguments carry the question
    /// and its options.
    ///
    /// The other is an ordinary tool call held at a permission gate, whose
    /// arguments say nothing about that: only the step's status tells it
    /// from the same tool merely running.
    struct Pending: Sendable, Equatable {
        /// Present only for `ask_question`.
        let question: String?
        let options: [String]
        /// What the agent wants to do, from the tool call's own summary.
        /// The model writes it, so it is context, never the request.
        let summary: String
        /// What Approve would allow: the question itself for
        /// `ask_question`, and for a gated tool call its name and real
        /// arguments, or a plain statement that they could not be read.
        let prompt: ApprovalPrompt
        /// What the gate or the question on screen must draw, or nil for a
        /// call that could not be read, and for a question that choosing one
        /// option does not answer.
        var asked: AgyPromptScreen.Request? = nil

        /// `prompt` with buttons only where an answer could reach what is
        /// `asked`, as for any other record's (`WaitingCall`).
        init(
            question: String?, options: [String], summary: String, prompt: ApprovalPrompt,
            asked: AgyPromptScreen.Request? = nil
        ) {
            self.question = question
            self.options = options
            self.summary = summary
            self.prompt = WaitingCall(prompt: prompt, asked: asked.map(WaitingCall.Asked.antigravity)).prompt
            self.asked = asked
        }

        /// Approve and deny get the orange approval row with its own
        /// buttons; anything else is a question the user answers in words,
        /// which is the blue waiting row. A tool that asks "which of these
        /// three files did you mean" must not be presented as if a wrong
        /// tap could approve a command.
        ///
        /// Only an option as short as those two is compared with them (see
        /// BoundedRead.name): the model writes the options.
        var isApproval: Bool {
            let lowered = Set(options.compactMap { BoundedRead.name($0, maxBytes: 16)?.lowercased() })
            return asked != nil && lowered.contains("approve") && lowered.contains("deny")
        }

        /// Whether Approve and Deny answer it: the row shows all of it, and
        /// what is on screen can be held to it.
        var takesAnswer: Bool { prompt.offersApprove && asked != nil && (question == nil || isApproval) }

        /// What the row shows.
        var label: String { question ?? summary }

        /// The same step where no answer to it can be trusted to reach it.
        func withheld(_ reason: String) -> Pending {
            Pending(question: nil, options: [], summary: summary, prompt: .unreadable(reason, context: summary))
        }
    }

    nonisolated static func conversationPath(home: URL, conversationID: String) -> URL {
        home
            .appendingPathComponent("conversations")
            .appendingPathComponent(conversationID + ".db")
    }

    /// What the conversation waits for a person to answer, or nil when it
    /// waits for nobody. Nil is also what an unreadable database gives, which
    /// is correct: no evidence of a prompt must never become a prompt.
    ///
    /// One read on a small budget of its own, for a click that is waiting
    /// on it. One that runs out of time is nil too, and answers nothing.
    nonisolated static func pending(dbPath: String) -> Pending? {
        let look = look(dbPath: dbPath, budget: SQLiteSnapshot.Budget(seconds: SQLiteSnapshot.pressTimeBudget))
        guard case .asking(let pending)? = look.value ?? nil else { return nil }
        return pending
    }

    /// What it is doing, on the budget of a pass, or what came of trying to
    /// tell: a database given up for what it costs says nothing about what is
    /// waiting. Nil inside it when no step says.
    ///
    /// `now` is the time of the look, by the clock of the machine that wrote
    /// the database. With it a wait that has only begun asks nobody yet.
    /// Without, whatever waits counts, as it does for a click on a row that
    /// asked already.
    nonisolated static func look(
        dbPath: String, budget: SQLiteSnapshot.Budget, now: Date? = nil
    ) -> SQLiteSnapshot.Outcome<State?> {
        guard FileManager.default.fileExists(atPath: dbPath) else { return .value(nil) }
        return SQLiteSnapshot.outcome(dbPath: dbPath, tables: ["steps"], budget: budget) { state(in: $0, budget, now: now) }
    }

    /// One step that is not over: what of it was read, nil for what is not
    /// there, and whether there was too much of either to read.
    private struct OpenStep {
        let index: Int64
        let metadata: Data?, payload: Data?
        let isMetadataCut: Bool, isPayloadCut: Bool
    }

    private nonisolated static func state(
        in db: OpaquePointer, _ budget: SQLiteSnapshot.Budget, now: Date?
    ) -> State?? {
        // Which steps count is told without a look at what they hold, which
        // is read up to a size.
        func upTo(_ bytes: Int, _ column: String, if condition: String = "TRUE") -> String {
            "CASE WHEN \(condition) AND octet_length(\(column)) <= \(bytes) THEN \(column) END, octet_length(\(column)) > \(bytes)"
        }
        func list(_ statuses: [Int]) -> String { statuses.map(String.init).joined(separator: ", ") }
        let isWaiting = "status = \(waitingStatus)"
        // The newest is found here, not by SQLite, which copies every row
        // whole to sort it wherever no index already has.
        func sql(payload: String) -> String {
            """
            SELECT idx, CASE WHEN \(isWaiting) THEN 2 WHEN status IN (\(list(goingStatuses))) THEN 1 ELSE 0 END,
                   \(upTo(maxMetadataBytes, "metadata")), \(payload)
            FROM steps WHERE status IS NULL OR status NOT IN (\(list(overStatuses)))
            """
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        // Every database seen has a payload, and one without it says what an
        // empty one does. With no such table either, in a database only just
        // made, there is no step. Anything else is distinct from that: the
        // outer optional stays nil so SQLiteSnapshot retries against a copy.
        for payload in [upTo(maxPayloadBytes, "step_payload", if: isWaiting), "NULL, 0"] where statement == nil {
            guard sqlite3_prepare_v2(db, sql(payload: payload), -1, &statement, nil) == SQLITE_OK
                    || sqlite3_errcode(db) == SQLITE_ERROR
            else { return nil }
        }
        guard statement != nil else { return .some(nil) }

        func blob(_ column: Int32) -> Data? {
            sqlite3_column_blob(statement, column).map {
                Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column)))
            }
        }
        var asking: OpenStep?, other: OpenStep?
        var askingCount = 0, isUnsure = false
        var cursor = SQLiteSnapshot.Cursor(budget)
        while SQLiteSnapshot.nextRow(statement, &cursor) {
            let index = sqlite3_column_int64(statement, 0), kind = sqlite3_column_int(statement, 1)
            if kind == 2 { askingCount += 1 } else if kind == 0 { isUnsure = true }
            guard index >= (kind == 2 ? asking : other)?.index ?? .min else { continue }
            let step = OpenStep(
                index: index, metadata: blob(2), payload: blob(4),
                isMetadataCut: sqlite3_column_int(statement, 3) != 0, isPayloadCut: sqlite3_column_int(statement, 5) != 0)
            if kind == 2 { asking = step } else { other = step }
        }
        // The steps that were read say nothing of the ones that were not, so
        // neither a failed step nor a cap may pass for the end of the table:
        // one call then reads as the only one waiting. Nor are they worth
        // parsing once the budget is gone.
        guard !cursor.hasFailed, !budget.isOver else { return nil }
        guard let asking else {
            guard !cursor.isCut else {
                budget.giveUp()
                return nil
            }
            return .some(other.flatMap(call).map { .running($0.summary) })
        }
        let found = call(asking) ?? unreadableCall(summary: nil)
        if askingCount == 1, let now, hasOnlyBegun(asking, at: now) { return .some(.running(found.summary)) }
        // agy asks about one call at a time, and nothing says which of two
        // that wait. A step in a state nobody knows may be waiting too.
        guard askingCount == 1, !isUnsure, !cursor.isCut else {
            return .some(.asking(found.withheld(severalReason)))
        }
        guard found.takesAnswer, startedSubagent(db, budget) else { return .some(.asking(found)) }
        return .some(.asking(found.withheld(subagentReason)))
    }

    /// Whether a step that waits may be one agy is about to answer itself.
    ///
    /// A look takes a while, so a step can have begun to wait after the look
    /// did. A time further ahead than that is none to go by. By such a time,
    /// or by none, it asks.
    private nonisolated static func hasOnlyBegun(_ step: OpenStep, at now: Date) -> Bool {
        guard let since = step.metadata.flatMap(AntigravityRequest.lastChange) else { return false }
        return (-60..<ownAnswerTime).contains(now.timeIntervalSince(since))
    }

    /// What a step holds, or nil when that is no call.
    private nonisolated static func call(_ step: OpenStep) -> Pending? {
        guard !step.isMetadataCut else { return unreadableCall(summary: nil) }
        let found = step.metadata.flatMap { pending(inMetadata: $0, payload: step.payload) }
        return step.isPayloadCut && found?.takesAnswer == true ? found?.withheld(unreadableReason) : found
    }

    /// `pending`, as it stands beside the other conversations that are live,
    /// each with the process that holds it.
    ///
    /// A conversation's lock is held by the process it is open in, and one
    /// that holds two shows a person one of them, or neither: agy can share
    /// one server between its windows, and that has no terminal.
    nonisolated static func asked(_ pending: Pending, by id: String, among live: [String: Int]) -> Pending {
        let isShared = live.contains { $0.key != id && $0.value == live[id] }
        return isShared && pending.takesAnswer ? pending.withheld(sharedReason) : pending
    }

    /// The tools of agy's that start another agent.
    nonisolated static let subagentTools = ["invoke_subagent", "browser_subagent", "run_workflow", "swarm"]

    /// Whether the conversation has started a subagent, as far back as it
    /// goes, or may have.
    ///
    /// A subagent has no terminal of its own. Its prompt is drawn in this
    /// one's, takes the keys as soon as the conversation's own gate is gone,
    /// and opens with the option that allows it. What it waits for is in a
    /// database of its own that nothing here names, and that it has ended is
    /// written nowhere that is known. So having started one is enough.
    ///
    /// Told by the name in a call's frame (`argumentObjects`), which no text
    /// in its arguments can spell. The bytes of a step are looked through by
    /// SQLite, on the budget of the pass.
    private nonisolated static func startedSubagent(_ db: OpaquePointer, _ budget: SQLiteSnapshot.Budget) -> Bool {
        let isStart = subagentTools.map { name in
            let frame = ([0x12, UInt8(name.utf8.count)] + Array(name.utf8)).map { String(format: "%02x", $0) }.joined()
            return "instr(CAST(metadata AS BLOB), x'\(frame)') > 0"
        }.joined(separator: " OR ")
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        var cursor = SQLiteSnapshot.Cursor(budget)
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM steps WHERE \(isStart) LIMIT 1", -1, &statement, nil) == SQLITE_OK
        else { return true }
        return SQLiteSnapshot.nextRow(statement, &cursor) || cursor.isCut
    }

    /// The metadata column is a protobuf, and the tool call sits in it as
    /// three length-prefixed fields: the call id, the tool name, and the
    /// arguments as a plain JSON document,
    ///
    ///     0x0A <n> <call id>  0x12 <n> <tool name>  0x1A <varint n> {json}
    ///
    /// so the call can be lifted out whole rather than decoding a schema
    /// SwarmBar does not have. Read as bytes: a length past 127 is a two
    /// byte varint, and bytes from 0x80 up do not survive a trip through a
    /// String.
    ///
    /// A blob past `maxMetadataBytes` is not read: it may be a call, and
    /// one SwarmBar cannot read, so it counts as one and offers the
    /// terminal.
    ///
    /// `payload` is the step's own record of what it asks, which has to be
    /// about this call (AntigravityRequest).
    nonisolated static func pending(inMetadata blob: Data, payload: Data? = nil) -> Pending? {
        guard blob.count <= maxMetadataBytes else { return unreadableCall(summary: nil) }
        return pending(inBytes: [UInt8](blob), payload: payload)
    }

    /// A step that may hold a tool call SwarmBar cannot read. It counts as
    /// a call, and it is never offered for approval.
    private nonisolated static func unreadableCall(summary: String?) -> Pending {
        let summary = summary ?? "Tool call"
        return Pending(
            question: nil, options: [], summary: summary, prompt: .unreadable(unreadableReason, context: summary))
    }

    /// The same, for metadata already in a String. Only ASCII survives the
    /// trip intact, which is all an unframed argument object needs.
    nonisolated static func pending(inText text: String) -> Pending? {
        guard text.utf8.count <= maxMetadataBytes else { return unreadableCall(summary: nil) }
        return pending(inBytes: Array(text.utf8))
    }

    private nonisolated static func pending(inBytes bytes: [UInt8], payload: Data? = nil) -> Pending? {
        guard let calls = argumentObjects(in: bytes) else {
            // An argument object that would not parse: whatever it is, it
            // cannot be ruled out as a call.
            return unreadableCall(summary: nil)
        }
        guard let call = calls.first else { return nil }
        // The summary and action are context only, and come from the
        // call's own object, never from one nested in it.
        let written = ((call.arguments["toolSummary"] as? String)
            ?? (call.arguments["toolAction"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = (written?.isEmpty == false ? written : nil)
            ?? call.tool.map(AntigravityTranscript.humanize)
        guard calls.count == 1 else { return unreadableCall(summary: summary) }
        // A framed call counts whether or not the model wrote summary keys
        // into it. With no frame, only an argument object carrying them
        // says a call is here at all.
        guard let found = question(call) ?? summary.map({ summary in
            Pending(question: nil, options: [], summary: summary,
                    prompt: gatedPrompt(call, summary: summary), asked: AntigravityRequest.drawn(for: call))
        }) else { return nil }
        guard found.takesAnswer, let payload, let asked = found.asked,
              !AntigravityRequest.isAbout(call, drawn: asked, in: payload)
        else { return found }
        return found.withheld(mismatchReason)
    }

    /// The question of an ask_question call: it and its options are right
    /// there. Only when the step's one framed call NAMES that tool: going by
    /// a `questions` key alone let a model add one to a gated run_command's
    /// arguments, and the row then showed a harmless question while Approve
    /// answered the gate for the command.
    ///
    /// One call can ask several questions, one after the other, and a
    /// question can take several options. The row shows the first, and one
    /// key would answer whichever is on screen, or choose without sending. So
    /// only a question by itself that takes one option is answered here.
    private nonisolated static func question(_ call: Frame) -> Pending? {
        guard call.tool == "ask_question",
              let questions = call.arguments["questions"] as? [[String: Any]],
              let first = questions.first,
              let text = first["question"] as? String, !text.isEmpty
        else { return nil }
        let options = (first["options"] as? [String]) ?? []
        let isMulti = AntigravityRequest.argument("is_multi_select", in: first).map { $0 as? Bool ?? true } ?? false
        return Pending(
            question: text, options: options,
            summary: (call.arguments["toolSummary"] as? String) ?? text,
            prompt: ApprovalPrompt(text),
            asked: questions.count == 1 && !isMulti ? .question(text: text, options: options) : nil)
    }

    /// The gated call's own arguments, for the approval row. The summary
    /// beside them is the model's description of the call, and a model
    /// following injected text can describe `curl … | sh` as "Listing
    /// files", so it is only ever shown as context.
    ///
    /// The call is the step's one argument object, found by structure and
    /// never by the model-written summary keys: those can be left off the
    /// call and put on an object nested in its arguments beside decoy
    /// values, and the nested object was once shown as the request while
    /// Approve allowed the real one.
    private nonisolated static func gatedPrompt(_ call: Frame, summary: String) -> ApprovalPrompt {
        var arguments = call.arguments
        arguments.removeValue(forKey: "toolSummary")
        arguments.removeValue(forKey: "toolAction")
        guard !arguments.isEmpty else { return .unreadable(unreadableReason, context: summary) }
        return ApprovalPrompt(ApprovalPrompt.describe(
            tool: call.tool ?? "Tool call", arguments: arguments,
            acting: ActingArguments.antigravity, ignoringCase: true))
    }

    typealias Frame = (tool: String?, arguments: [String: Any])

    /// Every argument object in a step's metadata: a framed call, with the
    /// tool its frame names, or an object with no frame around it (tool
    /// nil). Nil when the metadata cannot be read, since what lies in an
    /// object that does not parse can be anything.
    ///
    /// One pass from the start, and every object found is skipped whole,
    /// so nothing inside one, in its strings above all, is ever looked at
    /// again. Frames were once recognised by their local shape, a length
    /// byte and a name just before a `{`, wherever that shape appeared,
    /// and text of that shape inside a string of an argument object the
    /// reader could not frame passed for the call: the parser handed its
    /// brace read the enclosing punctuation with the quotes inverted and
    /// returned an object, and the row showed the forged name while Approve
    /// answered agy's gate for the real call. A real frame needs the raw
    /// 0x12 and 0x1A bytes, which no JSON string holds unescaped, and a
    /// length that covers its JSON exactly.
    ///
    /// Outside a frame, a `{` followed (after whitespace) by a quote or by
    /// `}` opens an object, which must parse. An empty one is ignored:
    /// agy's own binary tails carry `{}`. A second object ends the scan,
    /// since two already make the call ambiguous; an opening that does not
    /// parse ends it too, which keeps the work linear. So does one that is
    /// not safe to parse (BoundedRead.isSafeToParse).
    nonisolated static func argumentObjects(in bytes: [UInt8]) -> [Frame]? {
        guard bytes.count <= maxMetadataBytes else { return nil }
        var found: [Frame] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "{") else {
                index += 1
                continue
            }
            if let header = frameHeader(in: bytes, before: index) {
                let end = index + header.length
                guard end <= bytes.count, BoundedRead.isSafeToParse(bytes[index..<end]),
                      let object = strictObject(bytes[index..<end])
                else { return nil }
                found.append((header.tool, object))
                if found.count > 1 { return found }
                index = end
                continue
            }
            var next = index + 1
            while next < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[next]) {
                next += 1
            }
            if next < bytes.count, bytes[next] == UInt8(ascii: "}") {
                // Empty, and told without parsing it: there can be a
                // million of them.
                index = next + 1
                continue
            }
            guard next < bytes.count, bytes[next] == UInt8(ascii: "\"") else {
                index += 1
                continue
            }
            guard let end = objectEnd(in: bytes, from: index), BoundedRead.isSafeToParse(bytes[index..<end]),
                  let object = strictObject(bytes[index..<end])
            else { return nil }
            found.append((nil, object))
            if found.count > 1 { return found }
            index = end
        }
        return found
    }

    /// The frame whose JSON opens at `open`: `0x12 <n> <name> 0x1A <varint
    /// length>` directly before it, with a name of printable ASCII (an MCP
    /// name carries dashes and dots). Nil when the bytes before the brace
    /// are not that header.
    private nonisolated static func frameHeader(
        in bytes: [UInt8], before open: Int
    ) -> (tool: String, length: Int)? {
        // The varint ends just before the brace: its last byte is below
        // 0x80 and any before it are continuation bytes, 0x80 and up.
        let last = open - 1
        guard last >= 0, bytes[last] < 0x80 else { return nil }
        var first = last
        while first > 0, bytes[first - 1] >= 0x80, last - first < 4 {
            first -= 1
        }
        let tag = first - 1
        guard tag >= 0, bytes[tag] == 0x1A else { return nil }
        var length = 0
        for (shift, byte) in bytes[first...last].enumerated() {
            length |= Int(byte & 0x7F) << (7 * shift)
        }
        // The name, a single-byte length before it and field 2's tag
        // before that.
        for count in 1...127 {
            let start = tag - count
            guard start >= 2, (0x21...0x7E).contains(bytes[start]) else { return nil }
            if bytes[start - 1] == UInt8(count), bytes[start - 2] == 0x12 {
                return (String(decoding: bytes[start..<tag], as: UTF8.self), length)
            }
        }
        return nil
    }

    /// Where the object opened at `open` closes, counting brackets outside
    /// strings. Byte by byte is exact for UTF-8: a quote, a backslash or a
    /// bracket byte is never part of a longer character. Whether the text
    /// between is really JSON is `strictObject`'s to decide.
    private nonisolated static func objectEnd(in bytes: [UInt8], from open: Int) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = open
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                depth += 1
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return nil
    }

    /// The bytes as exactly one JSON object, read with the key rules, or
    /// nil: invalid UTF-8, anything after the object, or a repeated key.
    ///
    /// Two spellings of a key that differ only in letter case are a repeat
    /// here, at every depth. agy keeps the arguments as the model wrote
    /// them and decodes them itself, in Go, whose decoder matches a field's
    /// name whatever its case and lets the last value win. A decoy
    /// `CommandLine` once stood as the command while the `commandline`
    /// beside it, the one agy may run, was listed below as if ignored.
    private nonisolated static func strictObject(_ slice: ArraySlice<UInt8>) -> [String: Any]? {
        guard let text = String(bytes: slice, encoding: .utf8),
              let parsed = StrictJSONObject.parse(in: text, from: text.startIndex, ignoringCase: true),
              parsed.end == text.unicodeScalars.endIndex
        else { return nil }
        return parsed.object
    }
}

/// Whether an Antigravity Approve or Deny may be pressed into the screen
/// read at click time.
///
/// The row is a poll behind the terminal. In the seconds between, the call
/// it showed can settle and agy can gate the next one, and the press-time
/// script confirms only an option label and the marked line, which read the
/// same on every gate. So the press goes ahead only when what the
/// conversation waits for, read again now, is the very call the row showed,
/// and the screen ends in agy's own selector rather than a list the model
/// wrote. A call the row could not read is never the call it showed: two
/// such rows read alike whatever is behind them.
enum AntigravityAnswerCheck {
    nonisolated static func mayAnswer(
        shown: ApprovalPrompt, screen: String, pending: AntigravityConversation.Pending?
    ) -> Bool {
        guard shown.offersApprove, TuiPromptLayout.endsInAgyGate(screen),
              let pending, pending.prompt == shown
        else { return false }
        return pending.question == nil || pending.isApproval
    }

    /// The request of the live conversation behind a row on this Mac, read
    /// from its database now.
    nonisolated static func waiting(
        sessionID: UUID, home: URL = AntigravityReader.defaultHome(),
        processes: any ProcessFacts = LocalProcessFacts()
    ) -> WaitingCall? {
        livePending(sessionID: sessionID, home: home, processes: processes).map(waiting)
    }

    /// The same for a row of a host, from its mirror: files and processes of
    /// one snapshot, and only ones that snapshot read.
    nonisolated static func remoteWaiting(
        sessionID: UUID, hostID: UUID, homes: [String], mirror: RemoteMirror
    ) -> WaitingCall? {
        mirror.betweenSnapshots { read in
            for home in homes {
                guard let local = mirror.home(home), let processes = mirror.processes(ofHome: home),
                      let found = pending(in: AntigravityReader.defaultHome(userHome: local), processes: processes, of: {
                          RemoteIdentity.sessionID(hostID: hostID, home: home, localID: $0) == sessionID
                      })
                else { continue }
                guard RemoteStateVouch.vouches(read, home: home, tool: .antigravity, localID: found.localID)
                else { return nil }
                return found.pending.map(waiting)
            }
            return nil
        }
    }

    private nonisolated static func waiting(_ pending: AntigravityConversation.Pending) -> WaitingCall {
        WaitingCall(
            prompt: pending.prompt,
            asked: pending.takesAnswer ? pending.asked.map(WaitingCall.Asked.antigravity) : nil)
    }

    /// What the live conversation behind a row on this Mac waits for, read
    /// from its database now.
    nonisolated static func livePending(
        sessionID: UUID, home: URL = AntigravityReader.defaultHome(),
        processes: any ProcessFacts = LocalProcessFacts()
    ) -> AntigravityConversation.Pending? {
        pending(in: home, processes: processes) { $0 == sessionID }?.pending
    }

    /// The one live conversation under `home` whose row's local id is
    /// `isRow`'s, and what it has waiting.
    private nonisolated static func pending(
        in home: URL, processes: any ProcessFacts, of isRow: (UUID) -> Bool
    ) -> (localID: UUID, pending: AntigravityConversation.Pending?)? {
        let live = AntigravityReader.liveConversations(home: home, processes: processes)
        return live.keys.lazy
            .map { (id: $0, localID: StableID.uuid(for: $0)) }
            .first { isRow($0.localID) }
            .map { found in
                let pending = AntigravityConversation.pending(
                    dbPath: AntigravityConversation.conversationPath(home: home, conversationID: found.id).path)
                return (found.localID, pending.map { AntigravityConversation.asked($0, by: found.id, among: live) })
            }
    }
}
