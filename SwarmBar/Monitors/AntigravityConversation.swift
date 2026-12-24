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
/// Two things there are worth stating plainly, because both are the
/// opposite of a reasonable guess.
///
/// The `permissions` blob column is NOT how a prompt is recorded. It was
/// NULL on the pending step, as it has been on every step ever sampled.
/// It looked like the obvious place and it is not the place.
///
/// And the status is what marks a prompt as live: every completed step
/// says 3, and the pending one said 9. Since 3 is the only value ever seen
/// on a settled step, this treats "not 3" as unsettled rather than
/// ascribing a meaning to 9 it has not earned from one sample.
enum AntigravityConversation {
    /// The only status value ever observed on a settled step.
    nonisolated static let doneStatus: Int64 = 3

    /// Past this a step's metadata is not read at all: the step counts as a
    /// call SwarmBar cannot read, and the row offers the terminal. A file
    /// write carries the file in its arguments, so this is several times
    /// what a model writes in one call, but a remote host can ship far more
    /// than any real step holds, and a click waits while it is read: up to
    /// some two tenths of a second for this much.
    nonisolated static let maxMetadataBytes = 2 << 20

    /// A step that has not settled. Two very different things arrive here.
    ///
    /// One is agy's `ask_question` tool, whose arguments carry the question
    /// and its options, so the database alone proves a person is being
    /// asked something.
    ///
    /// The other is an ordinary tool call held at a permission gate, and
    /// the database says NOTHING about that. Sampled live while agy waited
    /// on "Allow creation of this file?", the row was a plain
    /// `write_to_file` call with an unsettled status: no permissions blob,
    /// no task details, nothing to separate it from the same tool merely
    /// running. Only the terminal knows, which is why the caller
    /// corroborates this kind against the screen.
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
        /// call that could not be read.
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
            return lowered.contains("approve") && lowered.contains("deny")
        }

        /// What the row shows.
        var label: String { question ?? summary }
    }

    nonisolated static func conversationPath(home: URL, conversationID: String) -> URL {
        home
            .appendingPathComponent("conversations")
            .appendingPathComponent(conversationID + ".db")
    }

    /// The newest unsettled step, or nil when every step has settled. Nil
    /// is also what an unreadable database gives, which is correct: no
    /// evidence of a prompt must never become a prompt.
    ///
    /// One read on a small budget of its own, for a click that is waiting
    /// on it. One that runs out of time is nil too, and answers nothing.
    nonisolated static func pending(dbPath: String) -> Pending? {
        look(dbPath: dbPath, budget: SQLiteSnapshot.Budget(seconds: SQLiteSnapshot.pressTimeBudget)).value ?? nil
    }

    /// The same on the budget of a pass, saying what came of it: a database
    /// given up for what it costs says nothing about what is waiting.
    nonisolated static func look(
        dbPath: String, budget: SQLiteSnapshot.Budget
    ) -> SQLiteSnapshot.Outcome<Pending?> {
        guard FileManager.default.fileExists(atPath: dbPath) else { return .value(nil) }
        return SQLiteSnapshot.outcome(dbPath: dbPath, tables: ["steps"], budget: budget) { db -> Pending?? in
            // Put in order here, not by SQLite, which copies every row
            // whole to sort it wherever no index already has.
            let sql = "SELECT idx, metadata FROM steps WHERE status <> \(doneStatus)"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                // No such table, in a database only just made, is no
                // pending step. Anything else is distinct from that: the
                // outer optional stays nil so SQLiteSnapshot retries
                // against a copy.
                return sqlite3_errcode(db) == SQLITE_ERROR ? .some(nil) : nil
            }
            defer { sqlite3_finalize(statement) }
            var steps: [(index: Int64, metadata: Data)] = []
            var isWhole = true
            var cursor = SQLiteSnapshot.Cursor(budget)
            while SQLiteSnapshot.nextRow(statement, &cursor) {
                guard cursor.bytes <= maxMetadataBytes else {
                    isWhole = false
                    break
                }
                let metadata = sqlite3_column_blob(statement, 1).map {
                    Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 1)))
                }
                steps.append((sqlite3_column_int64(statement, 0), metadata ?? Data()))
            }
            // The steps that were read say nothing of the ones that were
            // not, so neither a failed step nor a cap may pass for the end
            // of the table: one call then reads as the only one waiting.
            // Nor are they worth parsing once the budget is gone.
            guard !cursor.hasFailed, !budget.isOver else { return nil }
            let newestFirst = steps.sorted { $0.index > $1.index }.map(\.metadata)
            let found = pending(inMetadata: newestFirst)
            guard isWhole, !cursor.isCut else { return .some(unreadableCall(summary: found?.summary)) }
            return .some(found)
        }
    }

    /// What a run of unsettled steps, newest first, says is waiting.
    ///
    /// The newest one alone once decided, and agy can hold more than one
    /// call unsettled at a time: one planner response carries several tool
    /// calls. The gate on screen then belongs to whichever call agy is
    /// asking about, which nothing in the database names, so a row showing
    /// the newest call could put Approve on a different one. When more than
    /// one unsettled step carries a tool call, the row says it cannot tell
    /// which call is being asked about and offers the terminal.
    ///
    /// A step that may hold a call SwarmBar cannot see counts toward that
    /// too. An argument object with no frame around it names no tool, and
    /// the summary keys that otherwise mark it as a call are the model's to
    /// leave off, so a step holding an argument object with neither once
    /// counted as no call, and the readable call beside it passed for the
    /// only one. Alone, such a step still proves nothing is being asked, as
    /// before.
    nonisolated static func pending(inMetadata blobs: [Data]) -> Pending? {
        var calls: [Pending] = []
        var unseen = 0
        for blob in blobs {
            if let call = pending(inMetadata: blob) {
                calls.append(call)
            } else if mayHoldArguments(String(decoding: blob, as: UTF8.self)) {
                unseen += 1
            }
        }
        guard let newest = calls.first else { return nil }
        guard calls.count == 1, unseen == 0 else {
            return Pending(
                question: nil, options: [], summary: newest.summary,
                prompt: .unreadable(
                    "Antigravity has more than one call waiting, and SwarmBar cannot tell which one it is asking about. Review it in the terminal.",
                    context: newest.summary))
        }
        return newest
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
    nonisolated static func pending(inMetadata blob: Data) -> Pending? {
        guard blob.count <= maxMetadataBytes else { return unreadableCall(summary: nil) }
        return pending(inBytes: [UInt8](blob))
    }

    /// Whether the text holds anything that could open a call's argument
    /// object: a `{` followed, after any whitespace, by a key's quote or
    /// by the object's own `}`. Only text with no such opening is positive
    /// evidence that a step holds no call. The quote or brace after it
    /// keeps a stray `{` byte in the protobuf around it from counting.
    nonisolated static func mayHoldArguments(_ text: String) -> Bool {
        var afterBrace = false
        for scalar in text.unicodeScalars {
            if afterBrace {
                if scalar == "\"" || scalar == "}" { return true }
                if scalar.properties.isWhitespace { continue }
            }
            afterBrace = scalar == "{"
        }
        return false
    }

    /// A step that may hold a tool call SwarmBar cannot read. It counts as
    /// a call waiting, so it can never be the one beside a call that can be
    /// read, and it is never offered for approval.
    private nonisolated static func unreadableCall(summary: String?) -> Pending {
        let summary = summary ?? "Tool call"
        return Pending(
            question: nil, options: [], summary: summary,
            prompt: .unreadable(
                "SwarmBar cannot read what Antigravity is asking to do. Review it in the terminal.",
                context: summary))
    }

    /// The same, for metadata already in a String. Only ASCII survives the
    /// trip intact, which is all an unframed argument object needs.
    nonisolated static func pending(inText text: String) -> Pending? {
        guard text.utf8.count <= maxMetadataBytes else { return unreadableCall(summary: nil) }
        return pending(inBytes: Array(text.utf8))
    }

    private nonisolated static func pending(inBytes bytes: [UInt8]) -> Pending? {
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
        // An ask_question call: the question and its options are right
        // there, so no corroboration is needed. Only when the step's one
        // framed call NAMES that tool: going by a `questions` key alone let
        // a model add one to a gated run_command's arguments, and the row
        // then showed a harmless question while Approve answered the gate
        // for the command.
        if call.tool == "ask_question",
           let questions = call.arguments["questions"] as? [[String: Any]],
           let first = questions.first,
           let prompt = first["question"] as? String, !prompt.isEmpty {
            return Pending(
                question: prompt,
                options: (first["options"] as? [String]) ?? [],
                summary: (call.arguments["toolSummary"] as? String) ?? prompt,
                prompt: ApprovalPrompt(prompt),
                asked: .question(text: prompt, options: (first["options"] as? [String]) ?? [])
            )
        }
        // A framed call counts whether or not the model wrote summary keys
        // into it. With no frame, only an argument object carrying them
        // says a call is here at all.
        guard let summary else { return nil }
        return Pending(
            question: nil, options: [], summary: summary,
            prompt: gatedPrompt(call, summary: summary), asked: .other(call.tool ?? ""))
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
        guard !arguments.isEmpty else {
            return .unreadable(
                "SwarmBar cannot read what Antigravity is asking to do. Review it in the terminal.",
                context: summary)
        }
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
/// same on every gate. So the press goes ahead only when the conversation's
/// newest unsettled step, read again now, is the very call the row showed,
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
        let canAnswer = pending.prompt.offersApprove && (pending.question == nil || pending.isApproval)
        return WaitingCall(
            prompt: pending.prompt, asked: canAnswer ? pending.asked.map(WaitingCall.Asked.antigravity) : nil)
    }

    /// The newest unsettled step of the live conversation behind a row on
    /// this Mac, read from its database now.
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
        AntigravityReader.liveConversations(home: home, processes: processes).keys.lazy
            .map { (id: $0, localID: StableID.uuid(for: $0)) }
            .first { isRow($0.localID) }
            .map { found in
                (found.localID, AntigravityConversation.pending(
                    dbPath: AntigravityConversation.conversationPath(home: home, conversationID: found.id).path))
            }
    }
}
