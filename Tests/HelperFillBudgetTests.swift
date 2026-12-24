import Foundation
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// What writing a snapshot into the mirror makes this Mac's file system fill
/// is estimated twice, by the helper before it ships a file and by the
/// mirror before it writes one, in python and in Swift. A snapshot the
/// helper allows and the mirror refuses is a whole host gone dark, so the
/// two are held to each other here.
struct HelperFillBudgetTests {
    /// HOME_FILL_BUDGET and ZERO_FILL_REACH in swarmbar-helper.py.
    private static let homeShare = 512 * 1024 * 1024

    @Test("a home of sparse transcripts ships within its share by the mirror's own sum, and all of it",
          .enabled(if: pythonAvailable))
    func helperKeepsToTheMirrorsEstimate() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("helper-fill-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home/u")
        let project = home.appendingPathComponent(".claude/projects/-home-u-demo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var planted = Set<String>()
        for index in 0..<80 {
            // A short first line, stamped as a real one is so that no more of
            // the head is read, a long hole and a short last line.
            let file = project.appendingPathComponent("s\(index).jsonl")
            try Data("{\"type\":\"user\",\"timestamp\":\"2026-10-01T10:00:00.000Z\"}\n".utf8).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 17 * 1024 * 1024)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\n{\"type\":\"assistant\"}\n".utf8))
            try handle.close()
            planted.insert(file.path)
        }

        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let channel = SSHChannel(launch: .local(
            python: "/usr/bin/python3", script: script.path, homes: [home.path]))
        var shipped: [String] = [], fills: [Int] = []
        do {
            for _ in 0..<3 {
                let snapshot = try await channel.snapshot()
                fills.append(snapshot.files.filter(\.reset).reduce(0) {
                    $0 + RemoteMirror.estimatedFill($1, from: 0)
                })
                shipped += snapshot.files.filter { !$0.chunks.isEmpty }.map(\.path)
                // Whatever did not ship was said to be left for later.
                let known = Set(snapshot.files.map(\.path) + snapshot.omitted.map(\.path))
                #expect(known == planted)
            }
        } catch {
            await channel.shutdown()
            throw error
        }
        await channel.shutdown()

        #expect(fills.allSatisfy { $0 <= Self.homeShare })
        // Each is a full reach of fill, so the first two use up the share.
        #expect(fills == [Self.homeShare, Self.homeShare, 16 * RemoteMirror.zeroFillReach])
        #expect(shipped.count == planted.count && Set(shipped) == planted)
    }
}
