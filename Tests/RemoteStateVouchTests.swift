import Foundation
import Testing
@testable import SwarmBar

/// find_01L3jYVKS6aqRMRoN8x741hS: which Codex and Antigravity rows were
/// drawn from state files the snapshot read, rather than from a copy the
/// mirror kept because the snapshot omitted or refused them.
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
        #expect(codex(index(files: [file(Self.rollout)], omitted: [other])))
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
        for tool in [AgentTool.claudeCode, .kimiCode, .bearCode, .openCode, .grokBuild] {
            #expect(RemoteStateVouch.vouches(index(files: []), home: "/home/u", tool: tool, localID: UUID()))
        }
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
