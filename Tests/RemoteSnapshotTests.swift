import Foundation
import Testing
@testable import SwarmBar

@Suite("Remote snapshot decoding")
struct RemoteSnapshotTests {
    private func fixture() throws -> RemoteSnapshot {
        let url = try #require(Bundle(for: BundleMarker.self)
            .url(forResource: "remote-snapshot-v3", withExtension: "json"))
        return try RemoteSnapshot.decode(Data(contentsOf: url))
    }

    private func file(_ snapshot: RemoteSnapshot, endingWith suffix: String) throws -> RemoteFileRecord {
        try #require(snapshot.files.first { $0.path.hasSuffix(suffix) })
    }

    @Test("decodes the protocol 3 envelope")
    func decodesEnvelope() throws {
        let snapshot = try fixture()
        #expect(snapshot.ok)
        #expect(snapshot.protocolVersion == 3)
        #expect(snapshot.stream == "0123456789abcdef")
        #expect(snapshot.hostname == "devbox")
        #expect(snapshot.system == "Linux")
        #expect(snapshot.homes == [RemoteHome(path: "/home/u", user: "u"), RemoteHome(path: "/root", user: "root")])
        #expect(snapshot.files.count == 4)
        #expect(snapshot.dirs.count == 10)
        #expect(snapshot.omitted.map(\.reason) == ["no complete record yet"])
        #expect(snapshot.warnings == ["cannot read open files of pid 4300"])
        #expect(!snapshot.processesFailed)
    }

    @Test("chunks decode to their offsets and exact bytes, the tail starting on a newline")
    func chunksDecode() throws {
        let transcript = try file(try fixture(), endingWith: "11111111-1111-1111-1111-111111111111.jsonl")
        #expect(transcript.reset)
        #expect(transcript.created == nil)
        #expect(transcript.chunks.map(\.offset) == [0, 200_000])
        let head = String(decoding: transcript.chunks[0].data, as: UTF8.self)
        #expect(head.hasPrefix(#"{"type":"user""#))
        #expect(head.hasSuffix("\n"))
        let tail = transcript.chunks[1].data
        #expect(tail.first == UInt8(ascii: "\n"))
        // The half-written last line ships too; the mirror must hold the
        // file's true bytes through its true size.
        #expect(tail.last != UInt8(ascii: "\n"))
        #expect(transcript.size == 200_000 + tail.count)
    }

    @Test("a growth chunk keeps its offset and the file keeps its creation time")
    func growthChunk() throws {
        let rollout = try file(try fixture(), endingWith: "22222222-2222-2222-2222-222222222222.jsonl")
        #expect(!rollout.reset)
        #expect(rollout.created == 1_792_654_800.75)
        #expect(rollout.chunks.map(\.offset) == [4096])
    }

    @Test("an unchanged file is still listed, with no chunks")
    func unchangedFileIsListed() throws {
        let index = try file(try fixture(), endingWith: "/.kimi-code/session_index.jsonl")
        #expect(index.chunks.isEmpty)
        #expect(!index.reset)
        #expect(index.size == 512)
    }

    @Test("dirs carry their times")
    func dirsDecode() throws {
        let snapshot = try fixture()
        let dir = try #require(snapshot.dirs.first { $0.path == "/root/.codex/sessions/2026/10/22" })
        #expect(dir.mtime == 1_792_654_800.75)
        #expect(dir.created == nil)
    }

    @Test("processes carry their pane, held files and resolved name")
    func processesDecode() throws {
        let processes = try fixture().processes
        #expect(processes.map(\.comm) == ["claude", "codex", "bearcode", "agy"])

        let claude = processes[0]
        #expect(claude.ppid == 4000)
        #expect(claude.tty == "pts/1")
        #expect(claude.args == "claude --resume")
        #expect(claude.pane == RemotePane(socket: "/tmp/tmux-1000/default", id: "%3"))
        #expect(claude.open.count == 1)
        #expect(!claude.openFailed)

        let codex = processes[1]
        #expect(codex.tty == "")
        #expect(codex.pane == nil)

        // Held files that could not be read are unknown, not empty.
        #expect(processes[2].openFailed)
        #expect(processes[2].open.isEmpty)
    }

    @Test("a failed ps decodes as failed, never as no agents")
    func processesFailedDecodes() throws {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Darwin","now":0,
         "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":["ps exited 1"],
         "processes":[],"processes_failed":true}
        """
        let snapshot = try RemoteSnapshot.decode(Data(json.utf8))
        #expect(snapshot.processesFailed)
        #expect(snapshot.processes.isEmpty)
    }

    @Test("users whose processes were left out decode, and an older helper names none")
    func processesOverDecodes() throws {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":[],
         "processes":[],"processes_failed":false,"processes_over":["u"]}
        """
        #expect(try RemoteSnapshot.decode(Data(json.utf8)).processesOver == ["u"])
        let older = json.replacingOccurrences(of: #","processes_over":["u"]"#, with: "")
        #expect(try RemoteSnapshot.decode(Data(older.utf8)).processesOver == nil)
    }

    @Test("a chunk that is not valid base64 fails the decode rather than writing garbage")
    func badBase64Throws() {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"dirs":[],"omitted":[],"warnings":[],"processes":[],"processes_failed":false,
         "files":[{"path":"/home/u/x","size":3,"mtime":0,"created":null,"reset":true,
                   "chunks":[[0,"!!not base64!!"]]}]}
        """
        #expect(throws: (any Error).self) { try RemoteSnapshot.decode(Data(json.utf8)) }
    }

    @Test("a file with a negative size fails the decode")
    func negativeSizeThrows() {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"dirs":[],"omitted":[],"warnings":[],"processes":[],"processes_failed":false,
         "files":[{"path":"/home/u/x","size":-1,"mtime":0,"created":null,"reset":true,"chunks":[]}]}
        """
        #expect(throws: (any Error).self) { try RemoteSnapshot.decode(Data(json.utf8)) }
    }

    /// A process id is a pid_t on both ends. Anything else is not a
    /// process, and handed on it would trap the first narrowing to pid_t.
    @Test("a process whose pid or ppid cannot be a pid_t fails the decode",
          arguments: [
              (4_294_967_297, 1), (2_147_483_648, 1), (0, 1), (-5, 1),
              (4101, 4_294_967_297), (4101, -1),
          ])
    func outOfRangePidThrows(pid: Int, ppid: Int) {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":[],"processes_failed":false,
         "processes":[{"pid":\(pid),"ppid":\(ppid),"user":"u","comm":"kimi-code","args":"kimi-code",
                       "cwd":"/home/u/p","tty":"pts/1","open":[]}]}
        """
        #expect(throws: (any Error).self) { try RemoteSnapshot.decode(Data(json.utf8)) }
    }

    @Test("the largest pid and a zero ppid decode")
    func boundaryPidsDecode() throws {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":[],"processes_failed":false,
         "processes":[{"pid":2147483647,"ppid":0,"user":"u","comm":"kimi-code","args":"kimi-code",
                       "cwd":"/home/u/p","tty":"pts/1","open":[]}]}
        """
        let snapshot = try RemoteSnapshot.decode(Data(json.utf8))
        #expect(snapshot.processes.first?.pid == 2_147_483_647)
    }

    private func processes(_ fields: String...) throws -> [RemoteProcessRecord] {
        let records = fields.enumerated().map { index, more in
            """
            {"pid":\(700 + index),"ppid":610,"user":"u","comm":"codex","args":"codex","cwd":"/home/u/p","tty":"",
             "pane":null,"open":[]\(more)}
            """
        }
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":[],"processes_failed":false,
         "processes":[\(records.joined(separator: ","))]}
        """
        return try RemoteSnapshot.decode(Data(json.utf8)).processes
    }

    /// Only a helper that can answer through the server says that one is
    /// there, and only `true` says it. Anything else costs the row its
    /// buttons and never the snapshot.
    @Test("a process is a Codex server, and names the agent above it, only where the helper says so")
    func serverAndAgentAboveDecode() throws {
        let records = try processes(
            #","server":true,"agent_above":610"#, "", #","server":false,"agent_above":null"#,
            #","server":"true","agent_above":"610""#, #","server":1,"agent_above":true"#, #","server":null"#)
        #expect(records.map(\.isServer) == [true, false, false, false, false, false])
        #expect(records.map(\.agentAbove) == [610, nil, nil, nil, nil, nil])
    }

    /// agy's terminal once said whether a call was at its gate, and a helper
    /// still sends what it shows for that. agy's own database knows, and what
    /// a screen shows the model can write, so nothing here depends on it.
    @Test("what a helper captured of a terminal makes no difference to its process")
    func aCapturedScreenIsNotRead() throws {
        let plain = try processes("")
        for screen in [#""Allow this?\n> 1. Yes, allow\n  2. No, deny\n\n  ↑/↓ Navigate · enter Select""#, #""""#, "null", "7"] {
            #expect(try processes(#","screen":\#(screen)"#) == plain, "\(screen)")
        }
    }

    private static let pane = RemotePane(socket: "/tmp/tmux-1000/default", id: "%3")

    private func process(
        _ pid: Int, _ comm: String, above: Int? = nil, pane: RemotePane? = pane
    ) -> RemoteProcessRecord {
        RemoteProcessRecord(
            pid: pid, ppid: 610, user: "u", comm: comm, args: comm, cwd: "/home/u/p", tty: "pts/1", pane: pane,
            open: [], openFailed: false, agentAbove: above)
    }

    /// One agent suspended behind another, and one started by another, take
    /// each other's keys. A launcher, or a worker of the agent's own, goes
    /// by its tool's name too, and those are one agent.
    @Test("agents that share a pane are told apart from an agent and its own processes")
    func agentsSharingAPane() {
        let other = RemotePane(socket: "/tmp/tmux-1000/default", id: "%4")
        let elsewhere = RemotePane(socket: "/tmp/tmux-1000/work", id: "%3")
        let cases: [([RemoteProcessRecord], Set<Int>)] = [
            ([process(700, "codex")], []),
            // Behind one another, of one tool or two.
            ([process(700, "codex"), process(710, "claude")], [700, 710]),
            ([process(700, "codex"), process(710, "codex")], [700, 710]),
            // Started by one another.
            ([process(700, "claude"), process(710, "codex", above: 700)], [700, 710]),
            // An agent of the same name with another between them.
            ([process(700, "claude"), process(710, "codex", above: 700), process(720, "claude", above: 710)],
             [700, 710, 720]),
            // A launcher, and workers beside each other and under each other.
            ([process(700, "codex"), process(710, "codex", above: 700)], []),
            ([process(700, "opencode"), process(710, "opencode", above: 700), process(711, "opencode", above: 700),
              process(712, "opencode", above: 711)], []),
            // A server has no pane here, and other panes are other panes.
            ([process(700, "codex"), process(710, "codex", above: 700, pane: nil), process(720, "claude", pane: nil)], []),
            ([process(700, "codex"), process(710, "claude", pane: other), process(720, "grok", pane: elsewhere)], []),
            ([process(700, "codex"), process(710, "claude", pane: other), process(720, "grok", pane: other)], [710, 720]),
            // One above it that is in another pane, or in no record.
            ([process(700, "codex", pane: other), process(710, "codex", above: 700), process(720, "codex", above: 700)],
             [710, 720]),
            ([process(710, "codex", above: 700), process(720, "codex", above: 700)], [710, 720]),
        ]
        for (index, (processes, shared)) in cases.enumerated() {
            #expect(RemoteSnapshot.agentsSharingAPane(processes) == shared, "case \(index)")
            #expect(RemoteSnapshot.agentsSharingAPane(processes.reversed()) == shared, "case \(index), other way round")
        }
    }

    /// Any account may start as many agents as the helper lists and have
    /// them name each other, in a circle even.
    @Test("a host full of agents in one pane costs a poll next to nothing")
    func manyAgentsInOnePane() {
        let chain = (1...2048).map { process($0, "codex", above: $0 - 1) }
        let circle = (1...2048).map { process($0, "codex", above: $0 % 2048 + 1) }
        var shared: Set<Int> = []
        let seconds = processorSeconds {
            for processes in [chain, circle] { shared.formUnion(RemoteSnapshot.agentsSharingAPane(processes)) }
        }
        #expect(seconds < 0.5)
        #expect(shared.count == 2048)
    }

    @Test("a chunk with a negative offset fails the decode")
    func negativeOffsetThrows() {
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"dirs":[],"omitted":[],"warnings":[],"processes":[],"processes_failed":false,
         "files":[{"path":"/home/u/x","size":3,"mtime":0,"created":null,"reset":true,
                   "chunks":[[-1,"YWJj"]]}]}
        """
        #expect(throws: (any Error).self) { try RemoteSnapshot.decode(Data(json.utf8)) }
    }

    @Test("a lone surrogate escape fails the whole decode, which is why the helper never sends one")
    func loneSurrogateFailsTheDecode() throws {
        func json(_ cwd: String) -> String {
            """
            {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
             "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":[],"processes_failed":false,
             "processes":[{"pid":1,"ppid":0,"user":"u","comm":"claude","args":"claude",
                           "cwd":"\(cwd)","tty":"","pane":null,"open":[]}]}
            """
        }
        #expect(throws: (any Error).self) { try RemoteSnapshot.decode(Data(json(#"/home/u/\udcff"#).utf8)) }
        // What the helper sends instead: the replacement character.
        let snapshot = try RemoteSnapshot.decode(Data(json(#"/home/u/\ufffd"#).utf8))
        #expect(snapshot.processes.first?.cwd == "/home/u/\u{FFFD}")
    }

    // MARK: What was left out

    private func snapshot(omitted: String, files: String = "", limits: RemoteSnapshot.Limits = .standard) throws -> RemoteSnapshot {
        try RemoteSnapshot.decode(Data("""
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,"homes":[],
         "files":[\(files)],"dirs":[],"omitted":[\(omitted)],"warnings":[],"processes":[],"processes_failed":false}
        """.utf8), limits: limits)
    }

    /// The helper names the home for a SwarmBar that knows no better, which
    /// then keeps and doubts all of it.
    @Test("a home looked at in part is left out by the directories that were not")
    func omissionIsWhereItSaysItIs() throws {
        let some = #"{"path":"/home/a","reason":"out of time","only":["/home/a/.claude","/home/a/.grok"]}"#
        let snapshot = try snapshot(omitted: some + #",{"path":"/home/b","reason":"unreadable"}"#)
        #expect(snapshot.omitted == [
            RemoteOmission(path: "/home/a/.claude", reason: "out of time"),
            RemoteOmission(path: "/home/a/.grok", reason: "out of time"),
            RemoteOmission(path: "/home/b", reason: "unreadable"),
        ])
        // Each is a record, so one omission cannot stand for any number.
        #expect(throws: (any Error).self) { try self.snapshot(omitted: some, limits: .init(lineBytes: 4096, records: 1, chunkBytes: 8)) }
    }

    @Test("a file says what it goes on from only where the helper does")
    func recordSaysWhatItGoesOnFrom() throws {
        let record = #""path":"/home/u/x","size":1,"mtime":7,"created":null,"reset":false,"chunks":[]"#
        let files = try snapshot(omitted: "", files: "{\(record)},{\(record),\"since\":6.5}").files
        #expect(files.map(\.since) == [nil, 6.5])
        #expect(files.map(\.asListed.since) == [nil, 6.5])
    }

    // MARK: Whose home it is

    private func snapshot(ownedBy user: String) throws -> RemoteSnapshot {
        let name = String(decoding: try JSONEncoder().encode(user), as: UTF8.self)
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[{"path":"/home/a","user":\(name)},{"path":"/home/b","user":"b"}],
         "files":[],"dirs":[],"omitted":[],"warnings":[],"processes":[],"processes_failed":false}
        """
        return try RemoteSnapshot.decode(Data(json.utf8))
    }

    /// Tested by index, or every run would print the megabytes.
    static let implausibleOwners = [
        "", " ", "\u{A0}\u{2003}", "root\nroot", "root\u{2028}", "a\tb", "a\u{0}b", "a\u{1B}[2Kb", "\u{202E}toor",
        "a" + String(repeating: "\u{301}", count: 40), String(repeating: "x", count: RemoteHome.maxOwnerBytes + 1),
        String(repeating: "x", count: 4 << 20),
    ]

    @Test("an owner no account could have leaves that home, and only it, unnamed",
          arguments: implausibleOwners.indices)
    func implausibleOwnerIsUnnamed(index: Int) throws {
        let user = Self.implausibleOwners[index]
        let homes = try snapshot(ownedBy: user).homes
        #expect(homes[0].owner == nil)
        #expect(homes[0].ownerLabel == RemoteHome.unnamedOwner)
        // The helper's own spelling is kept for matching its processes.
        #expect(homes[0].user == user)
        #expect(homes[1].owner == "b")
    }

    @Test("an account name keeps its spelling, however a directory spells it", arguments: [
        "u", "_www", "svc-build$", "first.last", "EXAMPLE\\first.last", "first.last@ad.example.org",
        "j\u{FC}rgen", "ju\u{308}rgen", String(repeating: "x", count: RemoteHome.maxOwnerBytes),
    ])
    func plausibleOwnerIsKept(user: String) throws {
        let home = try snapshot(ownedBy: user).homes[0]
        #expect(home.owner.map { Array($0.utf8) } == Array(user.utf8))
        #expect(home.ownerLabel == user)
    }

    // MARK: Size limits

    private static let tiny = RemoteSnapshot.Limits(lineBytes: 4096, records: 4, chunkBytes: 8)

    private func isTooLarge(_ error: any Error) -> Bool {
        if case RemoteSnapshotError.tooLarge = error { return true }
        return false
    }

    @Test("a line over the ceiling is refused before anything decodes it")
    func oversizedLineIsRefusedUndecoded() {
        // Not JSON at all, so only a check made before decoding can name
        // the size as the reason.
        let line = Data(repeating: UInt8(ascii: "["), count: 4097)
        #expect(throws: (any Error).self) { try RemoteSnapshot.decode(line, limits: Self.tiny) }
        do {
            _ = try RemoteSnapshot.decode(line, limits: Self.tiny)
        } catch {
            #expect(isTooLarge(error))
        }
    }

    @Test("a snapshot with more records than the limit is refused")
    func tooManyRecordsIsRefused() {
        let dirs = (0..<5).map { #"{"path":"/home/u/d\#($0)","mtime":0,"created":null}"# }
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"files":[],"omitted":[],"warnings":[],"processes":[],"processes_failed":false,
         "dirs":[\(dirs.joined(separator: ","))]}
        """
        do {
            _ = try RemoteSnapshot.decode(Data(json.utf8), limits: Self.tiny)
            Issue.record("five records must not pass a limit of four")
        } catch {
            #expect(isTooLarge(error))
        }
    }

    /// find_015LjWyuGXrVarejvA6pkmsV: processes_over is the host's to size
    /// like every other array, and it stays in memory until the next
    /// snapshot, so it counts against the same limit.
    @Test("a snapshot whose processes_over alone is over the limit is refused")
    func tooManyUsersOverIsRefused() {
        let users = (0..<5).map { #""u\#($0)""# }
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"files":[],"dirs":[],"omitted":[],"warnings":[],"processes":[],
         "processes_failed":false,"processes_over":[\(users.joined(separator: ","))]}
        """
        do {
            _ = try RemoteSnapshot.decode(Data(json.utf8), limits: Self.tiny)
            Issue.record("five users over must not pass a limit of four records")
        } catch {
            #expect(isTooLarge(error))
        }
    }

    @Test("a snapshot whose chunks hold more bytes than the limit is refused")
    func tooManyChunkBytesIsRefused() {
        // "YWJjZGVmZ2hp" is nine bytes, one over the limit of eight.
        let json = """
        {"ok":true,"protocol":3,"stream":"s","hostname":"h","system":"Linux","now":0,
         "homes":[],"dirs":[],"omitted":[],"warnings":[],"processes":[],"processes_failed":false,
         "files":[{"path":"/home/u/x","size":9,"mtime":0,"created":null,"reset":true,
                   "chunks":[[0,"YWJjZGVmZ2hp"]]}]}
        """
        do {
            _ = try RemoteSnapshot.decode(Data(json.utf8), limits: Self.tiny)
            Issue.record("nine chunk bytes must not pass a limit of eight")
        } catch {
            #expect(isTooLarge(error))
        }
    }

    @Test("the standard limits leave room for an honest snapshot")
    func standardLimitsFitAnHonestSnapshot() throws {
        let limits = RemoteSnapshot.Limits.standard
        // Base64 inflates by four thirds, so the chunk budget must fit
        // inside the line ceiling, and both must hold a helper's 16 MB
        // whole-file ceiling several times over.
        #expect(limits.chunkBytes * 4 / 3 <= limits.lineBytes)
        #expect(limits.chunkBytes >= 8 * 16 * 1024 * 1024)
        _ = try fixture()
    }
}

/// Anchors `Bundle(for:)` to the test bundle so fixtures resolve.
private final class BundleMarker {}
