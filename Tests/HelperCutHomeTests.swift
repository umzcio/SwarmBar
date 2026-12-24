import Foundation
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// A home the bundled helper does not get through, seen from this side. What
/// it says it did not look at is all this Mac is in doubt about, and once it
/// gets there again it goes on from what it sent before.
@Suite("A home the helper does not get through")
struct HelperCutHomeTests {
    private static let session = UUID(uuidString: CodexOpenRolloutTests.session)!
    private static let conversation = "c0ffee00-1111-4222-8333-444455556666"

    /// More paths that cannot be looked at than the helper tries in one home
    /// (MAX_FAILED_LOOKS_PER_HOME): links that lead to themselves. Named to
    /// come before anything else in `directory`.
    private func plant(_ name: (Int) -> String, in directory: URL) throws -> [URL] {
        try (0..<1100).map { index in
            let link = directory.appendingPathComponent(name(index))
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: link.lastPathComponent)
            return link
        }
    }

    @Test("a row whose own files were read keeps its buttons, and one cut off comes back where it was",
          .enabled(if: pythonAvailable))
    func aCutHomeIsInDoubtOnlyWhereItWasCut() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("cut-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home/u"), agy = home.appendingPathComponent(".gemini/antigravity-cli")
        let day = home.appendingPathComponent(".codex/sessions/2026/08/01"), presence = agy.appendingPathComponent("presence")
        for directory in [day, presence, agy.appendingPathComponent("conversations")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let rollout = day.appendingPathComponent(CodexOpenRolloutTests.name(CodexOpenRolloutTests.session))
        var text = Data((CodexOpenRolloutTests.parent.joined(separator: "\n") + "\n").utf8)
        try text.write(to: rollout)
        try Data().write(to: presence.appendingPathComponent("\(Self.conversation).lock"))
        try Data("SQLite format 3\0".utf8).write(to: agy.appendingPathComponent("conversations/\(Self.conversation).db"))

        let mirror = RemoteMirror(root: base.appendingPathComponent("mirror"))
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let channel = SSHChannel(launch: .local(python: "/usr/bin/python3", script: script.path, homes: [home.path]))
        func poll() async throws -> (snapshot: RemoteSnapshot, codex: Bool, agy: Bool) {
            let snapshot = try await channel.snapshot()
            #expect(try mirror.apply(snapshot).isEmpty)
            let read = RemoteStateVouch.index(snapshot, mirror: mirror)
            return (snapshot,
                    RemoteStateVouch.vouches(read, home: home.path, tool: .codex, localID: Self.session),
                    RemoteStateVouch.vouches(read, home: home.path, tool: .antigravity,
                                             localID: StableID.uuid(for: Self.conversation)))
        }
        do {
            var planted = try plant({ "0-\($0).lock" }, in: presence)
            var (snapshot, codex, conversation) = try await poll()
            #expect(snapshot.omitted.map(\.path) == [agy.path])
            #expect(codex && !conversation)

            // Cut in the Codex sessions instead, before the rollout, which
            // moves on meanwhile.
            for link in planted { try FileManager.default.removeItem(at: link) }
            planted = try plant({ "rollout-0-\($0).jsonl" }, in: day)
            (snapshot, codex, conversation) = try await poll()
            #expect(snapshot.omitted.contains { $0.path == home.appendingPathComponent(".codex").path })
            #expect(!snapshot.files.contains { $0.path == rollout.path } && !codex)
            let local = try #require(mirror.local(rollout.path)), sent = text.count
            #expect(try Data(contentsOf: local) == text)
            text += Data((CodexLines.ended + "\n").utf8)
            try text.write(to: rollout)

            for link in planted { try FileManager.default.removeItem(at: link) }
            (snapshot, codex, conversation) = try await poll()
            #expect(snapshot.omitted.isEmpty && codex && conversation)
            let record = try #require(snapshot.files.first { $0.path == rollout.path })
            #expect(!record.reset && record.since != nil && record.chunks.map(\.offset) == [sent])
            #expect(try Data(contentsOf: local) == text)
        } catch {
            await channel.shutdown()
            throw error
        }
        await channel.shutdown()
    }
}
