import Foundation
import SQLite3
import Testing
@testable import SwarmBar

// A byte budget and a clock looked at between values say nothing of what one
// value can cost to handle once it is read. Swift compares and hashes text
// in normal form, which takes the square of a run of combining marks, and
// JSONSerialization keeps an object's keys in a table its author can fill
// with keys that all hash alike. Half a megabyte of the one, or a whole one
// of the other, took from five seconds to half a minute, in ordinary tables
// and files of an ordinary size.
//
// Each case here puts one such value beside honest state and reads both on
// the budget a pass really has. The honest state has to be there at the end,
// and the reading has to be over in a fraction of a second: as processor
// time, which a busy machine does not stretch.

/// Combining marks of two classes in turn, which normalising has to sort.
private func marks(_ bytes: Int) -> String {
    String(repeating: "\u{0301}\u{0316}", count: bytes / 4)
}

/// About `bytes` of members of a JSON object, each under a key of its own
/// and every key with one hash. Foundation's is a polynomial in 257, so a
/// character one lower and the next 257 higher leave it as it was.
private func collidingMembers(_ bytes: Int) -> String {
    var json = ""
    json.reserveCapacity(bytes + 32)
    for number in 0..<(bytes / 20) {
        json += "\""
        for digit in [number % 200, number / 200 % 200, number / 40_000] {
            json.unicodeScalars.append(Unicode.Scalar(UInt32(0x0700 - digit))!)
            json.unicodeScalars.append(Unicode.Scalar(UInt32(0x0101 + 257 * digit))!)
        }
        json += "\":0,"
    }
    return json
}

/// `work`, which must not take a second of this thread's processor time.
/// Every one of these takes some hundredths, and used to take from two
/// seconds up.
private func atOnce<T>(within seconds: TimeInterval = 1, _ work: () throws -> T) rethrows -> T {
    let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let result = try work()
    let took = TimeInterval(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000_000
    #expect(took < seconds)
    return result
}

@MainActor
struct HostileValueTests {
    private let now = Date.now
    private let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("hostile-\(UUID().uuidString)")

    private func write(_ text: String, to path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func database(_ path: String, _ sql: String, texts: [(sql: String, text: String)] = []) throws -> String {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
        for (sql, text) in texts {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
            sqlite3_bind_text(statement, 1, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            #expect(sqlite3_step(statement) == SQLITE_DONE)
            sqlite3_finalize(statement)
        }
        return url.path
    }

    // MARK: - OpenCode

    /// One value of an OpenCode database, beside an honest session.
    @Test(arguments: [
        "id", "id without a directory", "directory", "version 2 id", "outcome",
        "part type", "part key", "part keys", "part text", "message type", "message keys",
    ])
    func openCode(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let ms = Int(now.timeIntervalSince1970 * 1000), long = marks(400_000)
        let session = "INSERT INTO session VALUES"
        let version2 = "INSERT INTO session_v2(id, directory, time_created, time_updated, time_busy, time_idle, idle_outcome) VALUES"
        let rows: [String: (sql: String, text: String)] = [
            "id": ("\(session) (?, '/tmp/x', 't', 1, \(ms), NULL)", long),
            "id without a directory": ("\(session) (?, NULL, 't', 1, \(ms), NULL)", long),
            "directory": ("\(session) ('x', '/' || ?, 't', 1, \(ms), NULL)", long),
            "version 2 id": ("\(version2) (?, '/tmp/x', 1, \(ms), 1, 2, 'succeeded')", long),
            "outcome": ("\(version2) ('x', '/tmp/x', 1, \(ms), 1, 2, ?)", long),
            "part type": ("INSERT INTO part VALUES ('p9', 'mx', ?)", "{\"type\":\"\(long)\"}"),
            "part key": ("INSERT INTO part VALUES ('p9', 'mx', ?)", "{\"\(long)\":0,\"type\":\"text\"}"),
            "part keys": ("INSERT INTO part VALUES ('p9', 'mx', ?)", "{\(collidingMembers(900_000))\"type\":\"text\"}"),
            "part text": ("INSERT INTO part VALUES ('p9', 'mx', ?)", "{\"type\":\"text\",\"text\":\"\(long)\"}"),
            "message type": ("INSERT INTO session_message VALUES ('x', 'assistant', 1, ?)", "{\"content\":[{\"type\":\"\(long)\"}]}"),
            "message keys": ("INSERT INTO session_message VALUES ('x', 'assistant', 1, ?)", "{\"content\":[{\(collidingMembers(2_000_000))\"type\":\"text\"}]}"),
        ]
        let hostile = try #require(rows[value])
        let path = try database("opencode.db", """
            CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT);
            CREATE TABLE message(id TEXT, session_id TEXT, time_created INTEGER);
            CREATE TABLE part(id TEXT, message_id TEXT, data TEXT);
            CREATE TABLE session_v2(id TEXT, directory TEXT, parent_id TEXT, time_created INTEGER, time_updated INTEGER,
              time_archived INTEGER, time_busy INTEGER, time_idle INTEGER, idle_outcome TEXT, time_suspended INTEGER);
            CREATE TABLE session_message(session_id TEXT, type TEXT, seq INTEGER, data TEXT);
            INSERT INTO session VALUES ('honest', '/tmp/honest', 't', 1, \(ms - 1000), NULL);
            INSERT INTO message VALUES ('m1', 'honest', 1), ('mx', 'x', 1);
            INSERT INTO part VALUES ('p1', 'm1', '{"type":"step-start"}');
            """ + (value.hasPrefix("part") ? "\(session) ('x', '/tmp/x', 't', 1, \(ms), NULL);" : "")
            + (value.hasPrefix("message") ? "\(version2) ('x', '/tmp/x', 1, \(ms), 1, 2, 'succeeded');" : ""),
            texts: [hostile])
        let sessions = try #require(atOnce {
            OpenCodeReader.read(dbPath: path, liveDirectories: nil, now: now, budget: SQLiteSnapshot.Budget()).value
        })
        #expect(sessions.first { $0.projectName == "honest" }?.status == .working(activity: "Working…"))
        // One with no plausible name or directory is no session. Any other
        // is, whatever else is in it.
        #expect(sessions.count == (value.contains("id") || value == "directory" ? 1 : 2))
    }

    // MARK: - Antigravity

    /// One value of the table of conversations that are over, beside an
    /// honest one.
    @Test(arguments: ["id", "status", "time", "workspace", "workspace keys", "title"])
    func antigravitySummaries(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let iso = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)), long = marks(400_000)
        func row(_ column: String) -> String {
            let values = [
                "conversation_id": "'x'", "title": "''", "preview": "''", "workspace_uris": "'[]'", "status": "''",
                "not_fully_idle": "0", "killed": "0", "parent_conversation_id": "''", "last_modified_time": "'\(iso)'",
            ].merging([column: "?"]) { $1 }
            return "INSERT INTO conversation_summaries(\(values.keys.joined(separator: ","))) VALUES (\(values.values.joined(separator: ",")))"
        }
        let rows: [String: (sql: String, text: String)] = [
            "id": (row("conversation_id"), long),
            "status": (row("status"), long),
            "time": (row("last_modified_time"), iso + long),
            "workspace": (row("workspace_uris"), "[\"file:///\(long)\"]"),
            "workspace keys": (row("workspace_uris"), "[{\(collidingMembers(900_000))\"z\":0}]"),
            "title": (row("title"), long),
        ]
        let path = AntigravityReader.databasePath(home: AntigravityReader.defaultHome(userHome: home))
        _ = try database(".gemini/antigravity-cli/conversation_summaries.db", """
            CREATE TABLE conversation_summaries(conversation_id text, title text, preview text, workspace_uris text,
              status text, not_fully_idle numeric, killed numeric, parent_conversation_id text, last_modified_time datetime);
            """, texts: [try #require(rows[value]), (row("conversation_id"), "honest")])
        #expect(FileManager.default.fileExists(atPath: path))
        let context = DiscoveryContext(
            home: home, processes: RemoteProcessFacts(processes: [], failed: false, mirror: RemoteMirror(root: home)),
            locate: { URL(fileURLWithPath: $0) })
        let sessions = atOnce { AntigravityMonitor.discover(now: now, context: context) }
        #expect(sessions.contains { $0.id == StableID.uuid(for: "honest") })
        #expect(sessions.count == (["id", "time"].contains(value) ? 1 : 2))
        #expect(sessions.allSatisfy { $0.title == nil && $0.projectPath == nil })
    }

    /// One line of history.jsonl, beside the line of a live conversation.
    @Test(arguments: ["id", "key", "keys", "workspace"])
    func antigravityHistory(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let long = marks(400_000)
        let lines = [
            "id": "{\"conversationId\":\"\(long)\",\"workspace\":\"/tmp/x\"}",
            "key": "{\"\(long)\":0,\"conversationId\":\"x\",\"workspace\":\"/tmp/x\"}",
            "keys": "{\(collidingMembers(900_000))\"conversationId\":\"x\",\"workspace\":\"/tmp/x\"}",
            "workspace": "{\"conversationId\":\"c1\",\"workspace\":\"/\(long)\"}",
        ]
        let honest = "{\"conversationId\":\"c1\",\"workspace\":\"/tmp/honest\",\"display\":\"go\",\"timestamp\":\(Int(now.timeIntervalSince1970 * 1000))}"
        let text = [honest, try #require(lines[value])].joined(separator: "\n")
        let entries = atOnce { AntigravityReader.history(atPath: "", tail: text) }
        #expect(entries["c1"]?.workspace == "/tmp/honest")
    }

    /// One line of a live conversation's transcript, before the newest.
    @Test(arguments: ["type", "source", "key", "keys", "action", "name", "content"])
    func antigravityTranscript(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let long = marks(400_000)
        func planner(_ calls: String, _ content: String = "") -> String {
            "{\"step_index\":8,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"content\":\"\(content)\",\"tool_calls\":[\(calls)]}"
        }
        let lines = [
            "type": "{\"step_index\":9,\"source\":\"MODEL\",\"type\":\"\(long)\"}",
            "source": "{\"step_index\":9,\"source\":\"\(long)\",\"type\":\"SOMETHING\"}",
            "key": "{\"\(long)\":0,\"step_index\":9,\"source\":\"MODEL\",\"type\":\"X\"}",
            "keys": "{\(collidingMembers(900_000))\"step_index\":9,\"source\":\"MODEL\",\"type\":\"X\"}",
            "action": planner("{\"name\":\"x\",\"args\":{\"toolAction\":\"\(long)\"}}"),
            "name": planner("{\"name\":\"\(long)\"}"),
            "content": planner("", long),
        ]
        let text = try #require(lines[value])
        let sessions = atOnce {
            AntigravityMonitor.discover(
                home: home, live: ["c1": 7], transcript: { _ in text }, cwd: { _ in "/tmp/p" }, now: now)
        }
        #expect(sessions.map(\.processAlive) == [true])
        #expect(sessions.first?.status != .working(activity: DiscoveryContext.notLookedAt))
    }

    /// What a conversation's own database holds, read while a click waits.
    /// A call that cannot be read in time is never one that may be pressed.
    @Test(arguments: ["key", "keys", "options", "empty objects"])
    func antigravityCall(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let long = marks(200_000)
        let metadata = switch value {
        case "key": agyCall("run_command", "{\"CommandLine\":\"ls\",\"\(long)\":0}")
        case "keys": agyCall("run_command", "{\(collidingMembers(900_000))\"CommandLine\":\"ls\"}")
        case "empty objects": agyCall("run_command", "{\"CommandLine\":\"ls\"}", tail: Array(String(repeating: "{}", count: 1_000_000).utf8))
        default: agyCall("ask_question", "{\"questions\":[{\"question\":\"Go?\",\"options\":[\"\(long)\",\"Approve\",\"Deny\"]}]}")
        }
        let path = try database("c1.db", "CREATE TABLE steps(idx INTEGER PRIMARY KEY, status INTEGER, metadata BLOB);")
        var db: OpaquePointer?, statement: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        #expect(sqlite3_prepare_v2(db, "INSERT INTO steps(status, metadata) VALUES (9, ?)", -1, &statement, nil) == SQLITE_OK)
        metadata.withUnsafeBytes { bytes in
            _ = sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil)
            #expect(sqlite3_step(statement) == SQLITE_DONE)
        }
        sqlite3_finalize(statement)
        sqlite3_close(db)
        let (pending, isApproval) = atOnce {
            let pending = AntigravityConversation.pending(dbPath: path)
            return (pending, pending?.isApproval)
        }
        let call = try #require(pending)
        switch value {
        case "empty objects":
            // Nothing beside the call, which is read as ever.
            #expect(call.prompt == ApprovalPrompt("run_command ls"))
        case "options":
            // The question may be read past an option that long, or not be
            // read at all, and then it is not offered for approval.
            #expect(isApproval == true || !call.prompt.offersApprove)
        default:
            #expect(!call.prompt.offersApprove)
        }
    }

    /// The same of what a waiting step says it asks, in its payload. Whoever
    /// owns the home writes that as well, up to twice as much of it.
    @Test(arguments: ["action", "action of a server's tool", "target", "server's tool", "question", "option"])
    func antigravityRequest(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let long = marks(400_000)
        let command = AgyStep(tool: "run_command", arguments: #"{"CommandLine":"ls"}"#)
        let tool = AgyStep(tool: "mcp_a_b", arguments: #"{"x":1}"#)
        let question = AgyStep(
            tool: "ask_question", arguments: #"{"questions":[{"question":"Go?","options":["Approve","Deny"]}]}"#)
        // Each opens with the first letter of what it is compared with. Text
        // that differs there, or only goes on for longer, costs nothing.
        let step = switch value {
        case "action": command.asking(AgyProto.permission("c" + long, "ls"))
        case "action of a server's tool": tool.asking(AgyProto.permission("c" + long, "a/b"))
        case "target": command.asking(AgyProto.permission("command", "l" + long))
        case "server's tool": tool.asking(AgyProto.permission("mcp", "a" + long))
        case "question": question.asking(AgyProto.questions([("G" + long, ["Approve", "Deny"], false)]))
        default: question.asking(AgyProto.questions([("Go?", ["A" + long, "Deny"], false)]))
        }
        let database = home.appendingPathComponent("c1.db")
        try AgyConversation(steps: [step]).write(to: database)
        let pending = try #require(atOnce { AntigravityConversation.pending(dbPath: database.path) })
        #expect(pending.prompt.fidelity == .unreadable(reason: AntigravityConversation.mismatchReason))
    }

    // MARK: - The Kimi family

    /// One value of a Kimi or BearCode home, beside an honest session.
    @Test(arguments: [
        "id", "directory", "index work directory", "index key", "index keys", "short index lines",
        "state work directory", "state key", "state keys", "wire type", "wire key", "wire keys", "wire text", "wire event",
    ])
    func kimi(value: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let iso = ISO8601DateFormatter().string(from: now), long = marks(400_000)
        func index(_ id: String, _ directory: String, _ workDir: String = "/tmp/x", extra: String = "") -> String {
            "{\(extra)\"sessionId\":\"\(id)\",\"sessionDir\":\"\(directory)\",\"workDir\":\"\(workDir)\"}\n"
        }
        var lines = index("x", "/x")
        var state = "{\"workDir\":\"/tmp/x\",\"updatedAt\":\"\(iso)\"}"
        var wire = "{\"type\":\"usage.record\"}\n"
        switch value {
        case "id": lines = index(long, "/x")
        case "directory": lines = index("x", "/" + long)
        case "index work directory": lines = index("x", "/x", "/" + long)
        case "index key": lines = index("x", "/x", extra: "\"\(long)\":0,")
        case "index keys": lines = index("x", "/x", extra: collidingMembers(900_000))
        case "short index lines": lines = String(repeating: "1\n", count: 1_900_000)
        case "state work directory": state = "{\"workDir\":\"/\(long)\",\"updatedAt\":\"\(iso)\"}"
        case "state key": state = "{\"\(long)\":0,\"workDir\":\"/tmp/x\",\"updatedAt\":\"\(iso)\"}"
        case "state keys": state = "{\(collidingMembers(900_000))\"workDir\":\"/tmp/x\",\"updatedAt\":\"\(iso)\"}"
        case "wire type": wire = "{\"type\":\"\(long)\"}\n"
        case "wire key": wire = "{\"\(long)\":0,\"type\":\"usage.record\"}\n"
        case "wire keys": wire = "{\(collidingMembers(900_000))\"type\":\"usage.record\"}\n"
        case "wire text":
            wire = "{\"type\":\"context.append_loop_event\",\"event\":{\"type\":\"content.part\",\"part\":{\"text\":\"\(long)\"}}}\n"
        default:
            wire = "{\"type\":\"context.append_loop_event\",\"event\":{\"type\":\"tool.call\",\"name\":\"\(long)\"}}\n"
        }
        try write(state, to: "x/state.json")
        try write(wire, to: "x/agents/main/wire.jsonl")
        try write("{\"workDir\":\"/tmp/honest\",\"updatedAt\":\"\(iso)\"}", to: "honest/state.json")
        try write("{\"type\":\"llm.request\"}\n", to: "honest/agents/main/wire.jsonl")
        // The newest line is the hostile one, and is read first.
        try write(index("honest", "/honest", "/tmp/honest") + lines, to: "session_index.jsonl")

        let sessions = atOnce {
            KimiMonitor.discover(
                root: home, liveCounts: ["/tmp/honest": 1, "/tmp/x": 1], now: now,
                locate: { path in
                    // Looking for one no Mac could open costs as much.
                    #expect(path.utf8.count <= Int(PATH_MAX))
                    return URL(fileURLWithPath: home.path + path)
                })
        }
        #expect(sessions.first { $0.projectName == "honest" }?.status == .working(activity: "Thinking…"))
    }

    /// All of it at once: an index as long as any read of it, every id in it
    /// naming one directory, whose state file and wire log are as long as
    /// are read and as slow as they can be made. Honest sessions named
    /// before and after them are there, on the time a pass really has.
    @Test func aFullIndexNamingOneHostileDirectory() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let iso = ISO8601DateFormatter().string(from: now)
        func index(_ id: String, _ directory: String) -> String {
            "{\"sessionId\":\"\(id)\",\"sessionDir\":\"/\(directory)\",\"workDir\":\"/tmp/\(directory)\"}\n"
        }
        for name in ["first", "last"] {
            try write("{\"workDir\":\"/tmp/\(name)\",\"updatedAt\":\"\(iso)\"}", to: "\(name)/state.json")
            try write("{\"type\":\"llm.request\"}\n", to: "\(name)/agents/main/wire.jsonl")
        }
        try write("{\(collidingMembers(KimiMonitor.maxStateBytes - 200))\"workDir\":\"/tmp/x\"}", to: "x/state.json")
        try write(String(repeating: "{}\n", count: ClaudeCodeMonitor.tailBytes) + "{\(collidingMembers(ClaudeCodeMonitor.maxTailBytes - 200_000))\"type\":\"turn.cancel\"}\n",
                  to: "x/agents/main/wire.jsonl")
        var lines = index("first", "first"), count = 0
        while lines.utf8.count < ClaudeCodeMonitor.maxTailBytes - 200 {
            lines += index("s\(count)", "x")
            count += 1
        }
        try write(lines + index("last", "last"), to: "session_index.jsonl")

        let sessions = atOnce(within: 3) {
            KimiMonitor.discover(root: home, now: now, locate: { URL(fileURLWithPath: home.path + $0) })
        }
        #expect(count > 40_000)
        #expect(sessions.count == 3)
        #expect(sessions.filter { $0.status == .working(activity: "Thinking…") }.count == 2)
        #expect(sessions.contains { $0.projectName == "x" })
    }

    /// A wire log is read from its end only as far as it takes to tell the
    /// status, and a line that is no record is passed over unparsed: the
    /// ends of a hundred logs of two-byte lines took more than three seconds.
    @Test func wireLogsOfShortLinesCostLittle() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let iso = ISO8601DateFormatter().string(from: now), count = 100
        let wire = String(repeating: "1\n", count: 32 << 10)
        var index = ""
        for number in 0..<count {
            try write("{\"workDir\":\"/tmp/p\",\"updatedAt\":\"\(iso)\"}", to: "s\(number)/state.json")
            try write(wire, to: "s\(number)/agents/main/wire.jsonl")
            index += "{\"sessionId\":\"s\(number)\",\"sessionDir\":\"/s\(number)\",\"workDir\":\"/tmp/p\"}\n"
        }
        try write(index, to: "session_index.jsonl")
        let sessions = atOnce {
            KimiMonitor.discover(
                root: home, liveCounts: ["/tmp/p": 1], now: now, locate: { URL(fileURLWithPath: home.path + $0) })
        }
        #expect(sessions.count == count)
        #expect(sessions.filter { $0.status == .working(activity: "Working…") }.count == 1)
    }

    // MARK: - Nesting

    /// JSONSerialization recurses, and gives up only past 512 levels, which
    /// is some forty more than fit the stack of a task: less than three
    /// kilobytes of nested objects in any of these places ended the app. Read
    /// here on a task, where discovery reads them, so a parser that is given
    /// them ends the tests as well.
    @Test func nestingNeverReachesTheParser() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let levels = 500, ms = Int(now.timeIntervalSince1970 * 1000)
        let object = String(repeating: "{\"a\":", count: levels) + "1" + String(repeating: "}", count: levels)
        let openCode = try database("opencode.db", """
            CREATE TABLE session(id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, parent_id TEXT);
            CREATE TABLE message(id TEXT, session_id TEXT, time_created INTEGER);
            CREATE TABLE part(id TEXT, message_id TEXT, data TEXT);
            CREATE TABLE session_v2(id TEXT, directory TEXT, parent_id TEXT, time_created INTEGER, time_updated INTEGER,
              time_archived INTEGER, time_busy INTEGER, time_idle INTEGER, idle_outcome TEXT, time_suspended INTEGER);
            CREATE TABLE session_message(session_id TEXT, type TEXT, seq INTEGER, data TEXT);
            INSERT INTO session VALUES ('one', '/tmp/one', 't', 1, \(ms), NULL);
            INSERT INTO message VALUES ('m1', 'one', 1);
            INSERT INTO session_v2(id, directory, time_created, time_updated, time_busy, time_idle, idle_outcome)
              VALUES ('two', '/tmp/two', 1, \(ms), 1, 2, 'succeeded');
            """, texts: [
                ("INSERT INTO part VALUES ('p1', 'm1', ?)", object),
                ("INSERT INTO session_message VALUES ('two', 'assistant', 1, ?)", "{\"content\":[\(object)]}"),
            ])
        let iso = ISO8601DateFormatter().string(from: now)
        try write("{\"workDir\":\"/tmp/p\",\"updatedAt\":\"\(iso)\",\"x\":\(object)}", to: "s/state.json")
        try write("{\"type\":\"usage.record\"}\n{\"type\":\"turn.cancel\",\"x\":\(object)}\n", to: "s/agents/main/wire.jsonl")
        let index = "{\"sessionId\":\"s\",\"sessionDir\":\"/s\",\"workDir\":\"/tmp/p\"}\n"
        try write(index + "{\"sessionId\":\"s\",\"x\":\(object)}\n", to: "session_index.jsonl")
        let step = "{\"step_index\":2,\"source\":\"MODEL\",\"type\":\"X\",\"tool_calls\":[\(object)]}"

        let root = home, now = now
        let read = await Task.detached {
            (openCode: OpenCodeReader.read(
                dbPath: openCode, liveDirectories: nil, now: now, budget: SQLiteSnapshot.Budget()).value?.count,
             kimi: KimiMonitor.discover(root: root, now: now, locate: { URL(fileURLWithPath: root.path + $0) }).count,
             workspace: AntigravityReader.workspacePath(fromURIs: "[\(object)]"),
             history: AntigravityReader.history(atPath: "", tail: "{\"conversationId\":\"c\",\"workspace\":\"/a\",\"x\":\(object)}").count,
             steps: AntigravityTranscript.steps(in: step).count,
             call: AntigravityConversation.pending(inMetadata: agyCall("run_command", object))?.prompt.offersApprove)
        }.value
        #expect(read.openCode == 2)
        #expect(read.kimi == 1)
        #expect(read.workspace == nil)
        #expect(read.history == 0 && read.steps == 0)
        #expect(read.call == false)
    }
}
