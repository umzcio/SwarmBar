import Foundation
import Testing
@testable import SwarmBar

/// A host, the helper's rule for what it ships, and the mirror, run against
/// one another over random histories from fixed seeds: homes that come and
/// go and fold together, files that grow, shrink and share names, snapshots
/// that leave things out, and budgets far too small for them. The helper
/// goes on from what it believes it shipped, so one record handled wrongly
/// shows only polls later, in an order nobody would think to write down.
///
/// After every snapshot, whatever was left out and why:
/// - a file the snapshot vouches for is the host's, byte for byte,
/// - an answer read from the mirror is told the same of each file,
/// - no home that is read holds a byte of another's,
/// - the mirror is inside its budget,
/// - and a small home that did nothing odd has all of its files.
@Suite("Remote mirror against a model host")
struct RemoteMirrorModelTests {
    /// The four budgets take turns, the last with room for everything.
    private static let budgets = [
        RemoteMirror.Budget(allocatedBytes: 700 * 1024, entries: 110, homeBytes: 300 * 1024, homeEntries: 40),
        RemoteMirror.Budget(allocatedBytes: 2000 * 1024, entries: 75, homeBytes: 900 * 1024, homeEntries: 18),
        RemoteMirror.Budget(allocatedBytes: 400 * 1024, entries: 400),
        RemoteMirror.Budget(allocatedBytes: 64 << 20, entries: 4000),
    ]

    /// Out of the first hundred and sixty, those that catch the mirror
    /// getting one thing wrong: forgetting what it left out (2, 12) or took
    /// out itself (103), sweeping by spelling (12), taking a home's files
    /// for its twin's (126, 154), planning a home again that did not have to
    /// give way (152), and appending past a file's end (41, 100, 152).
    @Test("the mirror agrees with the host wherever it is vouched for",
          arguments: [2, 12, 41, 100, 103, 126, 152, 154])
    func mirrorAgreesWithTheHost(seed: Int) throws {
        let budget = Self.budgets[seed % Self.budgets.count]
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("mirror-model-\(UUID().uuidString)"),
            budget: budget)
        defer { try? mirror.reset() }
        var host = ModelHost(seed: UInt64(seed))
        for poll in 0..<14 {
            host.moveOn()
            // Now and then the helper restarts, and the mirror with it.
            if host.chance(0.03) {
                host.shipped = [:]
                try mirror.reset()
            }
            let snapshot = host.snapshot()
            try mirror.apply(snapshot)
            let index = RemoteStateVouch.index(snapshot, mirror: mirror)
            let told = mirror.betweenSnapshots { $0 }
            #expect(told.listed == index.listed && told.omitted == index.omitted, "poll \(poll)")
            let read = snapshot.homes.filter { !mirror.sharedHomes(in: snapshot).contains($0.path) }
            for home in read {
                let directory = try #require(mirror.home(home.path))
                for name in ModelHost.names {
                    let path = home.path + "/" + name
                    let copy = try? Data(contentsOf: directory.appendingPathComponent(name))
                    if index.listed.contains(path), snapshot.files.contains(where: { $0.path.utf8.elementsEqual(path.utf8) }) {
                        #expect(copy == host.files[Array(path.utf8)]?.data, "poll \(poll): \(path) is not the host's")
                    } else if let copy, !copy.isEmpty {
                        #expect(copy.starts(with: ModelHost.mark(home.path)), "poll \(poll): \(path) is not its own home's")
                    }
                }
            }
            for name in ModelHost.quietNames {
                #expect(index.listed.contains(ModelHost.quiet + "/" + name), "poll \(poll): the quiet home lost \(name)")
            }
            let usage = mirror.usage()
            #expect(usage.bytes <= budget.allocatedBytes && usage.entries <= budget.entries, "poll \(poll): \(usage)")
        }
    }
}

/// The host and the helper of the model. Paths are kept as bytes, as the
/// host keeps them: two homes here differ only in how an accent is composed.
private struct ModelHost {
    static let quiet = "/home/v"
    static let homes = [quiet, "/home/ann", "/home/Ann", "/home/ann/b", "/home/w", "/home/caf\u{E9}", "/home/cafe\u{301}", "/Home/z"]
    static let quietNames = [".claude/projects/p/s0.jsonl", ".claude/sessions/1.json"]
    static let names = quietNames + [
        ".claude/projects/P/s1.jsonl", ".claude/projects/p/s2.jsonl", ".codex/sessions/x.jsonl",
        ".codex/sessions/X.jsonl", ".codex/sessions/d/y.jsonl", ".codex/sessions/caf\u{E9}.jsonl",
        ".codex/sessions/cafe\u{301}.jsonl",
    ]

    struct File: Equatable { var data: Data, mtime: Double }

    var files: [[UInt8]: File] = [:]
    /// What the helper believes the mirror has: the size and time of each
    /// file its last snapshot listed, and of no other.
    var shipped: [[UInt8]: (size: Int, mtime: Double)] = [:]
    private var present: [String] = [quiet]
    private var dice: Dice
    private var clock = 1_790_000_000.0
    private var lines = 0

    init(seed: UInt64) { dice = Dice(state: seed) }

    mutating func chance(_ odds: Double) -> Bool { Double.random(in: 0..<1, using: &dice) < odds }
    private mutating func size(_ range: Range<Int>) -> Int { Int.random(in: range, using: &dice) }

    /// What every line written in a home opens with.
    static func mark(_ home: String) -> Data { Data("\(Array(home.utf8))#".utf8) }

    private mutating func line(_ home: String, _ size: Int) -> Data {
        lines += 1
        let text = Self.mark(home) + Data("\(lines) ".utf8)
        return text + Data(repeating: UInt8(ascii: "x"), count: max(0, size - text.count - 1)) + Data("\n".utf8)
    }

    /// Ten seconds of the host's life.
    mutating func moveOn() {
        clock += 10
        for home in Self.homes where home != Self.quiet {
            let place = present.firstIndex { $0.utf8.elementsEqual(home.utf8) }
            if let place, chance(0.12) { present.remove(at: place) } else if place == nil, chance(0.25) { present.append(home) }
        }
        for home in Self.homes {
            for name in home == Self.quiet ? Self.quietNames : Self.names {
                let path = Array((home + "/" + name).utf8)
                guard var file = files[path] else {
                    if home == Self.quiet {
                        files[path] = File(data: line(home, 300), mtime: clock)
                    } else if chance(0.3) {
                        files[path] = File(data: line(home, size(200..<120_000)), mtime: clock)
                    }
                    continue
                }
                file.mtime = clock
                switch home == Self.quiet ? 3 + 6 * size(0..<2) : size(0..<12) {
                case 0: files[path] = nil
                // Rewritten no longer than it was: the helper takes a file
                // that got longer for one that was appended to.
                case 1: file.data = line(home, file.data.count); files[path] = file
                case 2: file.data = line(home, size(150..<max(151, file.data.count))); files[path] = file
                case 3...6:
                    guard home != Self.quiet || file.data.count < 6_000 else { break }
                    file.data += line(home, home == Self.quiet ? 200 : size(200..<40_000))
                    files[path] = file
                default: break
                }
            }
        }
    }

    /// One snapshot, by the helper's own rule (ship_decision): nothing for
    /// a file it shipped as it stands, only what was appended to one that
    /// grew, and the whole of any other.
    mutating func snapshot() -> RemoteSnapshot {
        let walked = present.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        // It reads the homes and their files one after the other, so a home
        // can be missing from the first and not the second.
        var listed = walked
        if chance(0.08), listed.count > 1 {
            let missing = size(0..<listed.count)
            if listed[missing] != Self.quiet { listed.remove(at: missing) }
        }
        var records: [RemoteFileRecord] = [], omitted: [RemoteOmission] = []
        var dirs: [[UInt8]: RemoteDirRecord] = [:], next: [[UInt8]: (size: Int, mtime: Double)] = [:]
        for home in walked {
            if home != Self.quiet, chance(0.05) {
                omitted.append(RemoteOmission(path: home, reason: "synthetic"))
                continue
            }
            for name in Self.names {
                let path = home + "/" + name, key = Array(path.utf8)
                guard let file = files[key] else { continue }
                if home != Self.quiet, chance(0.07) {
                    omitted.append(RemoteOmission(path: path, reason: "synthetic"))
                    continue
                }
                let size = file.data.count, before = shipped[key]
                var reset = false, chunks: [RemoteChunk] = []
                if let before, before.size < size {
                    chunks = [RemoteChunk(offset: before.size, data: Data(file.data.suffix(size - before.size)))]
                } else if before == nil || before! != (size, file.mtime) {
                    reset = true
                    chunks = [RemoteChunk(offset: 0, data: file.data)]
                }
                records.append(RemoteFileRecord(
                    path: path, size: size, mtime: file.mtime, created: nil, reset: reset, chunks: chunks))
                next[key] = (size, file.mtime)
                // An older helper, or a foreign one, may not list them.
                guard chance(0.8) else { continue }
                var parent = path
                while let slash = parent.utf8.lastIndex(of: UInt8(ascii: "/")) {
                    parent = String(parent[..<slash])
                    guard parent.utf8.count > home.utf8.count else { break }
                    dirs[Array(parent.utf8)] = RemoteDirRecord(path: parent, mtime: file.mtime, created: nil)
                }
            }
        }
        shipped = next
        return RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: clock,
            homes: listed.map { RemoteHome(path: $0, user: "u") }, files: records,
            dirs: dirs.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value), omitted: omitted,
            warnings: [], processes: [], processesFailed: false)
    }
}

/// SplitMix64, so a seed is the same history on every Mac.
private struct Dice: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
