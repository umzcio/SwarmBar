import Foundation
import Testing
@testable import SwarmBar

/// find_01L3jYVKS6aqRMRoN8x741hS: which Codex, Grok and Antigravity rows
/// were drawn from state files the snapshot read, rather than from a copy
/// the mirror kept because the snapshot omitted or refused them.
@Suite("Remote state vouching")
struct RemoteStateVouchTests {
    let hostID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    static let codexLocal = UUID(uuidString: "0198a6b9-1111-7abc-9def-0123456789ab")!
    static let rollout = "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-0198a6b9-1111-7abc-9def-0123456789ab.jsonl"
    static let conversation = "c0ffee00-1111-4222-8333-444455556666"
    static let agyRoot = "/home/u/.gemini/antigravity-cli/conversations/"

    private func file(_ path: String, chunks: [RemoteChunk] = [], size: Int = 10) -> RemoteFileRecord {
        RemoteFileRecord(path: path, size: size, mtime: 0, created: nil, reset: false, chunks: chunks)
    }

    private func snapshot(files: [RemoteFileRecord], omitted: [String]) -> RemoteSnapshot {
        RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: [RemoteHome(path: "/home/u", user: "u")], files: files, dirs: [],
            omitted: omitted.map { RemoteOmission(path: $0, reason: "over this snapshot's byte budget, ships later") },
            warnings: [], processes: [], processesFailed: false)
    }

    private func index(files: [RemoteFileRecord], omitted: [String] = []) -> RemoteStateVouch.Index {
        RemoteStateVouch.index(snapshot(files: files, omitted: omitted))
    }

    private func codex(_ index: RemoteStateVouch.Index, home: String = "/home/u") -> Bool {
        RemoteStateVouch.vouches(index, home: home, tool: .codex, localID: Self.codexLocal)
    }

    private func agy(_ index: RemoteStateVouch.Index) -> Bool {
        RemoteStateVouch.vouches(
            index, home: "/home/u", tool: .antigravity, localID: StableID.uuid(for: Self.conversation))
    }

    @Test func aRolloutShippedOrUnchangedVouches() {
        #expect(codex(index(files: [file(Self.rollout)])))
        #expect(codex(index(files: [file(Self.rollout)]), home: "/home/u/"))
        // Another session's omission says nothing about this one.
        let other = "/home/u/.codex/sessions/2026/08/01/rollout-x-\(UUID().uuidString.lowercased()).jsonl"
        #expect(RemoteStateVouch.vouches(
            index(files: [file(Self.rollout)], omitted: [other]), home: "/home/u", tool: .codex,
            localID: Self.codexLocal, sessionOfRollout: { _ in UUID().uuidString }))
    }

    /// A place in a home is whole when neither it, nor anything above it, nor
    /// what is right in it was left out. What lies further down is told of
    /// where it is.
    @Test func aPlaceWithSomethingLeftOutIsNotWhole() {
        let sessions = "/home/u/.grok/sessions/p"
        for omitted in ["\(sessions)/a/subagents/c", "\(sessions)/a/subagents/c/"] {
            let read = index(files: [], omitted: [omitted])
            func leavesOut(_ path: String, home: String = "/home/u") -> Bool {
                RemoteStateVouch.leavesOut(read, home: home, path: ".grok/sessions/p/" + path)
            }
            #expect(leavesOut("a/subagents") && leavesOut("a/subagents", home: "/home/u/"), "\(omitted)")
            #expect(leavesOut("a/subagents/c") && leavesOut("a/subagents/c/meta.json"), "\(omitted)")
            #expect(!leavesOut("a") && !leavesOut("a/events.jsonl") && !leavesOut("a/subagents/d"), "\(omitted)")
            #expect(!leavesOut("b/subagents") && !leavesOut("a/subagents", home: "/home/v"), "\(omitted)")
        }
        // A home nobody could look at has nothing that was seen.
        #expect(RemoteStateVouch.leavesOut(index(files: [], omitted: ["/home/u"]), home: "/home/u", path: ".grok/x"))
        #expect(!RemoteStateVouch.leavesOut(index(files: []), home: "/home/u", path: ".grok/x"))
    }

    /// find_01E3HntA97KXpganDJc2ng9W: a subagent's rollout is part of what
    /// a Codex row's Approve rests on, since it prompts in the same pane.
    /// One the snapshot did not read is an old copy that may say it is
    /// quiet while it asks, so the row is not vouched; nor is it when the
    /// omitted rollout's session cannot be named.
    @Test func anOmittedRolloutOfTheSameSessionDoesNotVouch() {
        let subagent = "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-01-00-\(UUID().uuidString.lowercased()).jsonl"
        let read = index(files: [file(Self.rollout)], omitted: [subagent])
        func vouches(_ session: String?) -> Bool {
            RemoteStateVouch.vouches(
                read, home: "/home/u", tool: .codex, localID: Self.codexLocal,
                sessionOfRollout: { $0 == subagent ? session : nil })
        }
        #expect(!vouches(Self.codexLocal.uuidString.lowercased()))
        #expect(!vouches(Self.codexLocal.uuidString.uppercased()))
        #expect(!vouches(nil))
        #expect(!vouches("not a session"))
        #expect(vouches(UUID().uuidString))
        // With nothing to name it, an omitted rollout counts.
        #expect(!codex(read))
        // A subagent rollout the snapshot did read is fresh, whoever it is.
        #expect(codex(index(files: [file(Self.rollout), file(subagent)])))
    }

    /// The same through discovery: the mirror's copy of an omitted subagent
    /// rollout names the row's session, so the row is not vouched.
    @Test func discoveryReadsAnOmittedRolloutsSessionFromTheMirror() throws {
        let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-vouch-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let local = try #require(UUID(uuidString: "0198a6b9-2222-7abc-9def-0123456789ab"))
        let dir = "/home/u/.codex/sessions/2026/08/01/"
        let path = dir + "rollout-2026-08-01T10-00-00-\(local.uuidString.lowercased()).jsonl"
        let childID = "0198a6b9-8888-7abc-9def-0123456789ab"
        let child = dir + "rollout-2026-08-01T10-01-00-\(childID).jsonl"
        let text = try fixture("codex-pending-approval")
        let childText = #"{"timestamp":"2026-08-01T10:00:00.000Z","type":"session_meta","payload":{"id":"\#(childID)","session_id":"\#(local.uuidString.lowercased())","cwd":"/tmp/demo","thread_source":"subagent"}}"#
            + "\n" + #"{"timestamp":"2026-08-01T10:04:00.000Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Done."}}"# + "\n"
        let strangerID = "0198a6b9-9999-7abc-9def-0123456789ab"
        let stranger = dir + "rollout-2026-08-01T10-02-00-\(strangerID).jsonl"
        let strangerText = childText.replacingOccurrences(of: local.uuidString.lowercased(), with: strangerID)
        for (remote, body) in [(path, text), (child, childText), (stranger, strangerText)] {
            let url = try #require(mirror.local(remote))
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        func pass(omitted: [String]) -> RemoteDiscovery.Result {
            RemoteDiscovery.discover(
                snapshot: snapshot(
                    files: [file(path, size: text.utf8.count), file(child, size: childText.utf8.count),
                            file(stranger, size: strangerText.utf8.count)]
                        .filter { !omitted.contains($0.path) },
                    omitted: omitted),
                mirror: mirror, hostID: hostID, hostName: "devbox", now: .now)
        }
        let id = RemoteIdentity.sessionID(hostID: hostID, home: "/home/u", localID: local)
        #expect(pass(omitted: []).vouched == [id])
        #expect(pass(omitted: [child]).vouched.isEmpty)
        // Another session's subagent, named by its mirror copy, does not matter.
        #expect(pass(omitted: [stranger]).vouched == [id])
    }

    private static func rollout(_ id: UUID) -> String {
        "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(id.uuidString.lowercased()).jsonl"
    }

    /// Whoever owns a home decides how many rows it has and how many
    /// rollouts are left out of a snapshot. Every row asked of every one of
    /// those whose session it is, so the two multiplied.
    @Test func aRolloutLeftOutIsAskedAboutOnce() {
        let rows = (0..<50).map { _ in UUID() }, left = (0..<40).map { _ in Self.rollout(UUID()) }
        let read = index(files: rows.map { file(Self.rollout($0)) }, omitted: left)
        var asked: [String: Int] = [:]
        func vouching(isOut: () -> Bool = { false }, _ session: @escaping (String) -> String?) -> (UUID) -> Bool {
            RemoteStateVouch.vouching(read, home: "/home/u", tool: .codex, sessionOfRollout: {
                asked[$0, default: 0] += 1
                return session($0)
            }, isOut: isOut)
        }
        let apart = vouching { _ in Self.codexLocal.uuidString }
        #expect(rows.allSatisfy(apart))
        #expect(!apart(Self.codexLocal), "it has no rollout here")
        #expect(asked == Dictionary(uniqueKeysWithValues: left.map { ($0, 1) }))
        let first = vouching { $0 == left[0] ? rows[0].uuidString : Self.codexLocal.uuidString }
        #expect(rows.map(first) == [false] + Array(repeating: true, count: 49))
        let unknown = vouching { $0 == left[39] ? nil : Self.codexLocal.uuidString }
        #expect(!rows.contains(where: unknown))
        // Nor is any row vouched for when there was no time to look at all
        // of it.
        for looks in [0, 60, 120] {
            var left = looks
            let short = vouching(isOut: { left -= 1; return left < 0 }) { _ in Self.codexLocal.uuidString }
            #expect(!rows.contains(where: short), "\(looks) looks")
        }
    }

    /// The same through a pass, as time. Five hundred rows beside two
    /// thousand rollouts left out held a host's poll for half a minute, and
    /// again at the next, with nothing on the host changed.
    @Test func rowsBesideManyRolloutsLeftOutAreVouchedForAtOnce() throws {
        let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-vouch-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let rows = (0..<200).map { StableID.uuid(for: "row-\($0)") }
        let left = (0..<1000).map { StableID.uuid(for: "left-\($0)") }
        let day = try #require(mirror.local(Self.rollout(rows[0]))).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        for id in rows + left {
            let url = try #require(mirror.local(Self.rollout(id)))
            try Data((CodexLines.meta(id: id.uuidString.lowercased(), session: id.uuidString.lowercased()) + "\n"
                + CodexLines.ended + "\n").utf8).write(to: url)
        }
        // Copies kept from long ago, as an omission keeps them.
        let old = Date.now.addingTimeInterval(-CodexMonitor.discoveryWindow - 60)
        for id in left {
            try FileManager.default.setAttributes(
                [.modificationDate: old], ofItemAtPath: try #require(mirror.local(Self.rollout(id))).path)
        }
        var vouched = 0
        let took = processorSeconds {
            vouched = RemoteDiscovery.discover(
                snapshot: snapshot(files: rows.map { file(Self.rollout($0)) }, omitted: left.map(Self.rollout)),
                mirror: mirror, hostID: hostID, hostName: "devbox", now: .now).vouched.count
        }
        #expect(vouched == rows.count)
        #expect(took < 4, "\(took) s")
    }

    @Test func aRolloutOmittedRefusedOrMissingDoesNot() {
        #expect(!codex(index(files: [], omitted: [Self.rollout])))
        #expect(!codex(index(files: [])))
        // The mirror refuses a record carrying more than one record may,
        // and keeps its old copy, exactly as for an omission.
        let heavy = RemoteChunk(offset: 0, data: Data(count: RemoteMirror.maxRecordBytes + 1))
        #expect(!codex(index(files: [file(Self.rollout, chunks: [heavy], size: heavy.data.count)])))
        // An omitted directory keeps its whole subtree, at or above the file.
        #expect(!codex(index(files: [file(Self.rollout)], omitted: ["/home/u/.codex"])))
        #expect(!codex(index(files: [file(Self.rollout)], omitted: ["/home/u"])))
        // One beneath the sessions root that names no session may hold an
        // old copy of this one's rollout.
        #expect(!codex(index(files: [file(Self.rollout)], omitted: ["/home/u/.codex/sessions/2026/07"])))
        // Two rollouts claiming one session cannot say which is asking.
        let twin = "/home/u/.codex/sessions/2026/08/02/rollout-2026-08-02T10-00-00-0198a6b9-1111-7abc-9def-0123456789ab.jsonl"
        #expect(!codex(index(files: [file(Self.rollout), file(twin)])))
    }

    @Test func aConversationNeedsItsDatabaseAndWAL() {
        let db = Self.agyRoot + Self.conversation + ".db", wal = db + "-wal"
        #expect(agy(index(files: [file(db)])))
        #expect(agy(index(files: [file(db), file(wal)])))
        #expect(!agy(index(files: [file(wal)])))
        #expect(!agy(index(files: [file(db)], omitted: [wal])))
        #expect(!agy(index(files: [file(wal)], omitted: [db])))
        // Another conversation's database left for later does not matter.
        #expect(agy(index(files: [file(db)], omitted: [Self.agyRoot + "other.db"])))
    }

    @Test func otherToolsAreBoundAnotherWay() {
        for tool in [AgentTool.claudeCode, .kimiCode, .bearCode, .openCode] {
            #expect(RemoteStateVouch.vouches(index(files: []), home: "/home/u", tool: tool, localID: UUID()))
        }
    }

    /// Grok's events say a prompt is open and its updates which call that
    /// is about, so a row told from new events and an older copy of the
    /// calls shows a command the prompt is not for.
    @Test func aGrokPromptNeedsEveryFileItIsToldFrom() {
        let session = "3a9b7c1d-2e4f-4a6b-8c0d-1e2f3a4b5c6d", projects = "/home/u/.grok/sessions/"
        let active = "/home/u/.grok/active_sessions.json"
        func files(_ project: String, _ name: String = session) -> [String] {
            ["summary.json", "events.jsonl", "updates.jsonl"].map { projects + project + "/" + name + "/" + $0 }
        }
        func vouches(_ listed: [String], omitted: [String] = [], home: String = "/home/u") -> Bool {
            RemoteStateVouch.vouches(
                index(files: listed.map { file($0) }, omitted: omitted), home: home, tool: .grokBuild,
                localID: UUID(uuidString: session)!)
        }
        let all = [active] + files("p")
        #expect(vouches(all) && vouches(all, home: "/home/u/"))
        for path in all {
            let rest = all.filter { $0 != path }
            #expect(!vouches(rest), "\(path) not listed")
            #expect(!vouches(rest, omitted: [path]), "\(path) omitted")
        }
        // A directory left out above them keeps what was there before.
        for above in ["/home/u", "/home/u/", "/home/u/.grok", projects + "p", projects + "p/" + session] {
            #expect(!vouches(all, omitted: [above]), "\(above) omitted")
        }
        // Another session's file, or one beside it, says nothing of this one.
        #expect(vouches(all, omitted: files("p", UUID().uuidString)))
        #expect(vouches(all, omitted: [projects + "p/" + session + "-2", "/home/u/.gro", "/home/v/.grok"]))
        // Two directories of its name cannot say which one is asking.
        #expect(!vouches(all + files("q")))
        #expect(!vouches(all, omitted: files("q")))
        #expect(!vouches([active] + files("p", "other")) && !vouches(all, home: "/home/v"))
    }

    /// The stream the finding describes: a pending escalation mirrored,
    /// then a snapshot that omits the rollout. Discovery draws the same
    /// asking row from the old copy, and only the first pass vouches for it.
    @Test func aRowRedrawnFromAnOmittedRolloutIsNotVouched() throws {
        let mirror = RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-vouch-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: mirror.root) }
        let local = try #require(UUID(uuidString: "0198a6b9-2222-7abc-9def-0123456789ab"))
        let path = "/home/u/.codex/sessions/2026/08/01/rollout-2026-08-01T10-00-00-\(local.uuidString.lowercased()).jsonl"
        let url = try #require(mirror.local(path))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = try fixture("codex-pending-approval")
        try text.write(to: url, atomically: true, encoding: .utf8)

        func pass(files: [RemoteFileRecord], omitted: [String]) -> RemoteDiscovery.Result {
            RemoteDiscovery.discover(
                snapshot: snapshot(files: files, omitted: omitted),
                mirror: mirror, hostID: hostID, hostName: "devbox", now: .now)
        }
        let id = RemoteIdentity.sessionID(hostID: hostID, home: "/home/u", localID: local)

        let shipped = pass(files: [file(path, size: text.utf8.count)], omitted: [])
        let row = try #require(shipped.sessions[.codex]?.first)
        guard case .waitingApproval = row.status else {
            Issue.record("the fixture should be asking, read \(row.status)")
            return
        }
        #expect(row.id == id)
        #expect(shipped.vouched == [id])

        let omitted = pass(files: [], omitted: [path])
        #expect(omitted.sessions[.codex]?.first?.status == row.status)
        #expect(omitted.vouched.isEmpty)
    }
}
