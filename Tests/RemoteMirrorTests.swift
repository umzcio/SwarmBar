import Foundation
import Synchronization
import Testing
@testable import SwarmBar

// Every test builds its mirror under the system temp directory. The real
// cache root is only ever computed, never created, so no test leaves a
// directory in ~/Library/Caches behind.

@Suite("Remote mirror")
struct RemoteMirrorTests {
    private func makeMirror() -> RemoteMirror {
        RemoteMirror(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-\(UUID().uuidString)"))
    }

    private func file(
        _ path: String, size: Int, mtime: Double = 1_792_000_000, created: Double? = nil,
        reset: Bool = true, chunks: [(Int, String)]
    ) -> RemoteFileRecord {
        RemoteFileRecord(
            path: path, size: size, mtime: mtime, created: created, reset: reset,
            chunks: chunks.map { RemoteChunk(offset: $0.0, data: Data($0.1.utf8)) })
    }

    private func snapshot(
        homes: [String] = ["/home/u"], files: [RemoteFileRecord],
        dirs: [RemoteDirRecord] = [], omitted: [RemoteOmission] = []
    ) -> RemoteSnapshot {
        RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: homes.map { RemoteHome(path: $0, user: "u") }, files: files, dirs: dirs,
            omitted: omitted, warnings: [], processes: [], processesFailed: false)
    }

    private func bytes(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    private func allocated(_ url: URL) throws -> Int {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return Int(info.st_blocks) * 512
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    // MARK: Chunks

    @Test("the launch discard moves the mirrors aside at once and deletes them later")
    func discardMovesAsideThenDeletes() async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-parent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("remote", isDirectory: true)
        let deep = root.appendingPathComponent("host/home/u/.claude/projects/p", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        for index in 0..<50 {
            try Data("x".utf8).write(to: deep.appendingPathComponent("\(index).jsonl"))
        }
        // A copy an earlier launch moved aside and never finished deleting.
        let leftover = parent.appendingPathComponent("remote.discarded-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)

        let deletion = RemoteMirror.discard(root)
        // Gone from its own name before the call returns, so the first poll
        // never sees the old bytes.
        #expect(!FileManager.default.fileExists(atPath: root.path))
        await deletion?.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test("the launch discard creates nothing when there is no mirror")
    func discardWithoutAMirrorCreatesNothing() async throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-parent-\(UUID().uuidString)", isDirectory: true)
        let root = parent.appendingPathComponent("remote", isDirectory: true)
        await RemoteMirror.discard(root)?.value
        #expect(!FileManager.default.fileExists(atPath: parent.path))
    }

    @Test("a chunk lands at its true offset in a sparse file, and tail(of:) reads its records")
    func chunkLandsAtTrueOffsetInSparseFile() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let first = #"{"n":1,"p":""# + String(repeating: "x", count: 76) + #""}"#
        let second = #"{"n":2}"#
        // The helper starts a tail chunk one byte early, on the newline that
        // ends the record before it. Without it the hole's zeros and the
        // first record would read as one partial line and be dropped.
        let body = "\n" + first + "\n" + second + "\n"
        #expect(body.utf8.count == 100)
        let path = "/home/u/.claude/projects/-home-u-demo/a.jsonl"
        try mirror.apply(snapshot(files: [file(path, size: 10_000_000, chunks: [(9_999_900, body)])]))

        let local = try #require(mirror.local(path))
        let size = try #require(try FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int)
        #expect(size == 10_000_000)
        #expect(try allocated(local) < 1_000_000)
        #expect(ClaudeCodeMonitor.tail(of: local) == first + "\n" + second + "\n")
    }

    @Test("a head chunk at offset zero reads back as the Codex head")
    func headChunkIsReadableAsCodexHead() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let head = #"{"type":"session_meta","payload":{"cwd":"/home/u/demo","session_id":"synthetic-1"}}"#
        let tail = "\n" + #"{"type":"event_msg","payload":{"type":"agent_message","message":"Synthetic."}}"# + "\n"
        let size = 5_000_000
        let path = "/root/.codex/sessions/2026/10/22/rollout-x.jsonl"
        try mirror.apply(snapshot(homes: ["/root"], files: [
            file(path, size: size, chunks: [(0, head + "\n"), (size - tail.utf8.count, tail)])
        ]))

        let text = CodexMonitor.headText(of: try #require(mirror.local(path)))
        #expect(text.split(separator: "\n").first.map(String.init) == head)
        let meta = CodexSessionParser.meta(head: text)
        #expect(meta.cwd == "/home/u/demo")
        #expect(meta.sessionId == "synthetic-1")
    }

    @Test("a growth chunk appends after what the mirror already holds")
    func appendKeepsEarlierChunk() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.claude/projects/-home-u-demo/b.jsonl"
        // Past the 64 KB first window, since a file the helper could ship
        // from offset zero never has a hole in front of it.
        let first = "\n" + #"{"n":1}"# + "\n"
        let oldSize = 100_000 + first.utf8.count
        try mirror.apply(snapshot(files: [file(path, size: oldSize, chunks: [(100_000, first)])]))

        let second = #"{"n":2}"# + "\n"
        try mirror.apply(snapshot(files: [
            file(path, size: oldSize + second.utf8.count, reset: false, chunks: [(oldSize, second)])
        ]))

        let local = try #require(mirror.local(path))
        #expect(ClaudeCodeMonitor.tail(of: local) == #"{"n":1}"# + "\n" + #"{"n":2}"# + "\n")
    }

    @Test("reset discards the bytes the mirror held before")
    func resetDiscardsOldBytes() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.grok/sessions/a/b/events.jsonl"
        let old = String(repeating: #"{"old":true}"# + "\n", count: 100)
        try mirror.apply(snapshot(files: [file(path, size: old.utf8.count, chunks: [(0, old)])]))

        let fresh = "\n" + #"{"new":true}"# + "\n"
        let size = 2000
        try mirror.apply(snapshot(files: [
            file(path, size: size, reset: true, chunks: [(size - fresh.utf8.count, fresh)])
        ]))

        let data = try bytes(try #require(mirror.local(path)))
        #expect(data.count == size)
        #expect(data.prefix(size - fresh.utf8.count).allSatisfy { $0 == 0 })
        #expect(data.suffix(fresh.utf8.count) == Data(fresh.utf8))
    }

    @Test("a file is truncated to the manifest's size, never left longer")
    func chunkPastSizeIsTruncated() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.grok/active_sessions.json"
        try mirror.apply(snapshot(files: [file(path, size: 3, chunks: [(0, "abcdef")])]))
        #expect(try bytes(try #require(mirror.local(path))) == Data("abc".utf8))
    }

    @Test("on a small file a head overlapping the tail writes the same bytes, in either order")
    func overlappingHeadAndTailAgree() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let head = #"{"type":"last-prompt"}"# + "\n" + #"{"type":"user","timestamp":"2026-10-02T08:30:00.000Z"}"# + "\n"
        let content = head + #"{"n":3}"# + "\n" + #"{"half"#
        for order in [[(0, head), (0, content)], [(0, content), (0, head)]] {
            let path = "/home/u/.claude/projects/-home-u-a/small-\(UUID().uuidString).jsonl"
            try mirror.apply(snapshot(files: [file(path, size: content.utf8.count, chunks: order)]))
            #expect(try bytes(try #require(mirror.local(path))) == Data(content.utf8))
        }
    }

    @Test("chunks listed out of order never have a hole punched over them")
    func outOfOrderChunksKeepTheirBytes() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let head = #"{"type":"session_meta","payload":{"cwd":"/home/u/demo"}}"# + "\n"
        let tail = "\n" + #"{"n":2}"# + "\n"
        let size = 5_000_000
        let path = "/root/.codex/sessions/2026/10/22/rollout-order.jsonl"
        try mirror.apply(snapshot(homes: ["/root"], files: [
            file(path, size: size, chunks: [(size - tail.utf8.count, tail), (0, head)])
        ]))
        let data = try bytes(try #require(mirror.local(path)))
        #expect(data.prefix(head.utf8.count) == Data(head.utf8))
        #expect(data.suffix(tail.utf8.count) == Data(tail.utf8))
    }

    @Test("a chunk whose end overflows is skipped with a warning rather than trapping")
    func overflowingChunkIsSkipped() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.grok/active_sessions.json"
        let warnings = try mirror.apply(snapshot(files: [RemoteFileRecord(
            path: path, size: 2, mtime: 0, created: nil, reset: true,
            chunks: [RemoteChunk(offset: Int.max - 1, data: Data("xyz".utf8)), RemoteChunk(offset: 0, data: Data("{}".utf8))])]))
        #expect(warnings.count == 1)
        #expect(try bytes(try #require(mirror.local(path))) == Data("{}".utf8))
    }

    @Test("an unchanged file keeps its bytes")
    func unchangedFileKeepsBytes() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.kimi-code/session_index.jsonl"
        let line = #"{"sessionId":"s"}"# + "\n"
        try mirror.apply(snapshot(files: [file(path, size: line.utf8.count, chunks: [(0, line)])]))
        try mirror.apply(snapshot(files: [file(path, size: line.utf8.count, reset: false, chunks: [])]))
        #expect(try bytes(try #require(mirror.local(path))) == Data(line.utf8))
    }

    // MARK: Manifest

    @Test("a file missing from the manifest is deleted, along with its emptied dir")
    func fileMissingFromManifestIsDeleted() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let kept = "/home/u/.claude/projects/-home-u-a/kept.jsonl"
        let gone = "/home/u/.claude/projects/-home-u-b/gone.jsonl"
        try mirror.apply(snapshot(files: [
            file(kept, size: 2, chunks: [(0, "{}")]),
            file(gone, size: 2, chunks: [(0, "{}")]),
        ]))
        let goneURL = try #require(mirror.local(gone))
        #expect(exists(goneURL))

        try mirror.apply(snapshot(files: [file(kept, size: 2, reset: false, chunks: [])]))
        #expect(exists(try #require(mirror.local(kept))))
        #expect(!exists(goneURL))
        #expect(!exists(goneURL.deletingLastPathComponent()))
        #expect(exists(try #require(mirror.local("/home/u/.claude/projects"))))
    }

    @Test("an omitted file is kept, since omitting says nothing about the session")
    func omittedFileIsKept() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.claude/projects/-home-u-a/big.jsonl"
        let line = #"{"n":1}"# + "\n"
        try mirror.apply(snapshot(files: [file(path, size: line.utf8.count, chunks: [(0, line)])]))
        try mirror.apply(snapshot(files: [], omitted: [
            RemoteOmission(path: path, reason: "no complete record within 4194304 bytes")
        ]))
        #expect(try bytes(try #require(mirror.local(path))) == Data(line.utf8))
    }

    @Test("a home the helper could not list is not swept")
    func omittedHomeIsNotSwept() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.claude/projects/-home-u-a/kept.jsonl"
        try mirror.apply(snapshot(files: [file(path, size: 2, chunks: [(0, "{}")])]))
        // An unlistable home yields no files at all; that is "could not
        // look", and the mirror must not read it as "nothing there".
        try mirror.apply(snapshot(files: [], omitted: [RemoteOmission(path: "/home/u", reason: "cannot list: Permission denied")]))
        #expect(try bytes(try #require(mirror.local(path))) == Data("{}".utf8))
    }

    @Test("records naming the remote root itself are skipped, so the mirror root is never replaced")
    func rootRecordsAreSkipped() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        try mirror.apply(snapshot(
            files: [file("/", size: 2, chunks: [(0, "{}")]), file("///", size: 2, chunks: [(0, "{}")])],
            dirs: [RemoteDirRecord(path: "//", mtime: 0, created: nil)]))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: mirror.root.path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        let attributes = try FileManager.default.attributesOfItem(atPath: mirror.root.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
    }

    @Test("a dir listed in dirs survives with no files in it")
    func listedDirSurvives() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let dir = "/home/u/.grok/sessions/a/b/subagents/child"
        try mirror.apply(snapshot(files: [], dirs: [RemoteDirRecord(path: dir, mtime: 1_792_000_000, created: nil)]))
        try mirror.apply(snapshot(files: [], dirs: [RemoteDirRecord(path: dir, mtime: 1_792_000_000, created: nil)]))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: try #require(mirror.local(dir)).path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }

    @Test("the sweep removes a symlink as an entry and never touches its target")
    func sweepNeverFollowsSymlinks() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let precious = outside.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: precious)

        try mirror.apply(snapshot(files: [file("/home/u/.claude/x.json", size: 2, chunks: [(0, "{}")])]))
        let home = try #require(mirror.local("/home/u"))
        let link = home.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        try mirror.apply(snapshot(files: [file("/home/u/.claude/x.json", size: 2, reset: false, chunks: [])]))
        #expect(!exists(link))
        #expect(try Data(contentsOf: precious) == Data("keep".utf8))
    }

    @Test("a symlink standing in for an ancestor is removed before any sweep or write passes through it")
    func ancestorSymlinkIsNeverFollowed() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-outside-\(UUID().uuidString)")
        let precious = outside.appendingPathComponent("u/precious.txt")
        try FileManager.default.createDirectory(
            at: precious.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: precious)
        defer { try? FileManager.default.removeItem(at: outside) }

        try FileManager.default.createDirectory(at: mirror.root, withIntermediateDirectories: true)
        let link = try #require(mirror.local("/home"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let path = "/home/u/.claude/x.json"
        try mirror.apply(snapshot(files: [file(path, size: 2, chunks: [(0, "{}")])]))
        #expect(try Data(contentsOf: precious) == Data("keep".utf8))
        #expect(!exists(outside.appendingPathComponent("u/.claude")))
        var info = stat()
        #expect(lstat(link.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR)
        #expect(try bytes(try #require(mirror.local(path))) == Data("{}".utf8))
    }

    @Test("a symlink standing where a manifest file belongs is replaced, not written through")
    func manifestPathSymlinkIsReplaced() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-target-\(UUID().uuidString)")
        try Data("keep".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        let path = "/home/u/.grok/active_sessions.json"
        try mirror.apply(snapshot(files: [file(path, size: 2, chunks: [(0, "{}")])]))
        let local = try #require(mirror.local(path))
        try FileManager.default.removeItem(at: local)
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: outside)

        try mirror.apply(snapshot(files: [file(path, size: 2, reset: true, chunks: [(0, "[]")])]))
        #expect(try Data(contentsOf: outside) == Data("keep".utf8))
        #expect(try bytes(local) == Data("[]".utf8))
    }

    // MARK: Times

    @Test("mtime and creation date are set from the manifest")
    func mtimeAndCreationAreSet() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.claude/projects/-home-u-a/t.jsonl"
        try mirror.apply(snapshot(files: [
            file(path, size: 2, mtime: 1_700_000_500.25, created: 1_700_000_000.5, chunks: [(0, "{}")])
        ]))
        let attributes = try FileManager.default.attributesOfItem(atPath: try #require(mirror.local(path)).path)
        let modified = try #require(attributes[.modificationDate] as? Date)
        let created = try #require(attributes[.creationDate] as? Date)
        #expect(abs(modified.timeIntervalSince1970 - 1_700_000_500.25) < 0.001)
        #expect(abs(created.timeIntervalSince1970 - 1_700_000_000.5) < 0.001)
    }

    /// The readers date sessions by these, and a far-future one would never
    /// age out of any window. Left alone, the file keeps the time it was
    /// written here.
    @Test("an implausible mtime or creation time from the manifest is not applied")
    func implausibleTimesAreNotApplied() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.kimi-code/sessions/wd/s/agents/main/wire.jsonl"
        try mirror.apply(snapshot(files: [
            file(path, size: 2, mtime: 1e300, created: 32_503_680_000, chunks: [(0, "{}")])
        ]))
        let attributes = try FileManager.default.attributesOfItem(atPath: try #require(mirror.local(path)).path)
        let modified = try #require(attributes[.modificationDate] as? Date)
        let created = try #require(attributes[.creationDate] as? Date)
        #expect(abs(modified.timeIntervalSinceNow) < 60)
        #expect(abs(created.timeIntervalSinceNow) < 60)
    }

    @Test("with no creation time, the first record's timestamp stands in")
    func creationFallsBackToFirstRecordTimestamp() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.claude/projects/-home-u-a/u.jsonl"
        let head = #"{"type":"user","timestamp":"2026-10-01T10:00:00.000Z"}"# + "\n"
        let tail = "\n" + #"{"type":"assistant","timestamp":"2026-10-01T11:00:00.000Z"}"# + "\n"
        let size = 300_000
        try mirror.apply(snapshot(files: [
            file(path, size: size, created: nil, chunks: [(0, head), (size - tail.utf8.count, tail)])
        ]))
        let attributes = try FileManager.default.attributesOfItem(atPath: try #require(mirror.local(path)).path)
        let created = try #require(attributes[.creationDate] as? Date)
        #expect(created == ClaudeSessionParser.date("2026-10-01T10:00:00.000Z"))
    }

    @Test("the creation fallback reads past a leading record with no timestamp")
    func creationFallbackSkipsLastPrompt() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        // The shape most real transcripts open with: a last-prompt record
        // that carries no timestamp, then the first record that does. The
        // helper ships the head through that second line.
        let path = "/home/u/.claude/projects/-home-u-a/w.jsonl"
        let head = #"{"type":"last-prompt","lastPrompt":"Synthetic."}"# + "\n"
            + #"{"type":"user","timestamp":"2026-10-02T08:30:00.000Z"}"# + "\n"
        let tail = "\n" + #"{"type":"assistant","timestamp":"2026-10-02T09:00:00.000Z"}"# + "\n"
        let size = 300_000
        try mirror.apply(snapshot(files: [
            file(path, size: size, created: nil, chunks: [(0, head), (size - tail.utf8.count, tail)])
        ]))
        let attributes = try FileManager.default.attributesOfItem(atPath: try #require(mirror.local(path)).path)
        #expect(attributes[.creationDate] as? Date == ClaudeSessionParser.date("2026-10-02T08:30:00.000Z"))
    }

    /// The file's owner chooses how a megabyte of head splits into lines,
    /// and it holds 350,000 empty objects, each of them decoded, for every
    /// such file. The timestamp is on one of the first few records, so only
    /// as many lines are looked at as the helper looks at.
    @Test("the creation fallback looks at a fixed number of lines")
    func creationFallbackLooksAtFewLines() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let stamped = #"{"type":"user","timestamp":"2026-10-02T08:30:00.000Z"}"# + "\n"
        func created(_ head: String) throws -> Date? {
            let path = "/home/u/.claude/projects/-home-u-a/\(UUID().uuidString).jsonl"
            try mirror.apply(snapshot(files: [file(path, size: head.utf8.count, created: nil, chunks: [(0, head)])]))
            return try FileManager.default.attributesOfItem(
                atPath: try #require(mirror.local(path)).path)[.creationDate] as? Date
        }
        let expected = ClaudeSessionParser.date("2026-10-02T08:30:00.000Z")
        // A blank line, or one that opens no object, is a line all the same.
        for filler in ["{}\n", "\n", "[1]\n"] {
            let before = "{}\n" + String(repeating: filler, count: RemoteMirror.maxHeadLines - 2)
            #expect(try created(before + stamped) == expected)
            #expect(try created(before + filler + stamped) != expected)
        }
    }

    @Test("dirs take the times the manifest gives them")
    func dirTimesAreSet() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let dir = "/home/u/.claude/projects/-home-u-a"
        try mirror.apply(snapshot(
            files: [file(dir + "/v.jsonl", size: 2, chunks: [(0, "{}")])],
            dirs: [RemoteDirRecord(path: dir, mtime: 1_700_000_000, created: nil)]))
        let attributes = try FileManager.default.attributesOfItem(atPath: try #require(mirror.local(dir)).path)
        let modified = try #require(attributes[.modificationDate] as? Date)
        #expect(abs(modified.timeIntervalSince1970 - 1_700_000_000) < 0.001)
    }

    // MARK: Paths

    @Test("paths map both ways, and anything outside the root maps to nil")
    func pathsMapBothWays() throws {
        let mirror = makeMirror()
        let path = "/root/.claude/x"
        let local = try #require(mirror.local(path))
        #expect(local.path.hasPrefix(mirror.root.path + "/"))
        #expect(mirror.remote(local) == path)
        #expect(mirror.remote(URL(fileURLWithPath: "/etc/hosts")) == nil)
        #expect(mirror.remote(mirror.root.appendingPathComponent("../elsewhere")) == nil)
    }

    @Test("a path climbing out with .. is rejected and never written")
    func dotDotIsRejected() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        #expect(mirror.local("/root/../../etc/x") == nil)
        #expect(mirror.local("relative/x") == nil)

        let escape = "escape-\(UUID().uuidString)"
        let hostile = "/../\(escape)/x"
        let target = mirror.root.deletingLastPathComponent().appendingPathComponent(escape)
        try mirror.apply(snapshot(
            files: [file(hostile, size: 2, chunks: [(0, "{}")])],
            dirs: [RemoteDirRecord(path: "/../\(escape)", mtime: 0, created: nil)]))
        #expect(!exists(target))
    }

    // A Swift String splits by grapheme cluster, and a combining mark (Extend,
    // ZWJ, SpacingMark) after a slash or a Prepend character before one fuses
    // with it, so a grapheme split sees "A\u{0600}/.." as one component while
    // the kernel, splitting on the byte, sees "A\u{0600}" and "..".
    static let fusedSlashPaths = [
        "/../\u{0301}x",                   // Extend after the slash
        "/A\u{0600}/../../\u{0301}B",      // Prepend before, Extend after
        "/../\u{200D}x",                   // ZWJ
        "/../\u{0903}x",                   // SpacingMark
        "/A\u{0600}/../x",                 // Prepend alone
        "/home/u\u{0600}/./x",             // a single dot, fused the same way
        "/home/./\u{0301}x",
    ]

    @Test("a dot component fused to a slash by a combining mark is still rejected",
          arguments: fusedSlashPaths)
    func fusedDotComponentIsRejected(_ path: String) {
        #expect(makeMirror().local(path) == nil)
    }

    @Test("a path climbing out through slashes fused with combining marks writes nothing outside")
    func fusedSlashCannotEscape() throws {
        // The mirror root sits two levels inside a directory this test owns,
        // so an escape of up to two levels lands somewhere it can look.
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-escape-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let mirror = RemoteMirror(root: sandbox.appendingPathComponent("a/root", isDirectory: true))
        try FileManager.default.createDirectory(at: mirror.root, withIntermediateDirectories: true)

        try mirror.apply(snapshot(
            homes: ["/home/u", "/../\u{0301}h"],
            files: [
                file("/../\u{0301}evil", size: 2, chunks: [(0, "{}")]),
                file("/A\u{0600}/../../\u{0301}B", size: 2, chunks: [(0, "{}")]),
                file("/A\u{0600}/../../\u{200D}C", size: 2, chunks: [(0, "{}")]),
            ],
            dirs: [
                RemoteDirRecord(path: "/A\u{0600}", mtime: 0, created: nil),
                RemoteDirRecord(path: "/../\u{0301}d", mtime: 0, created: nil),
            ]))

        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.path) == ["a"])
        #expect(try FileManager.default.contentsOfDirectory(
            atPath: sandbox.appendingPathComponent("a").path) == ["root"])
    }

    @Test("a component opening with a combining mark still has an ancestor symlink cleared")
    func combiningMarkAfterSlashStillClearsLinks() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }

        try FileManager.default.createDirectory(at: mirror.root, withIntermediateDirectories: true)
        let link = try #require(mirror.local("/\u{0301}h"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let path = "/\u{0301}h/u/x.json"
        try mirror.apply(snapshot(homes: ["/\u{0301}h/u"], files: [file(path, size: 2, chunks: [(0, "{}")])]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(try bytes(try #require(mirror.local(path))) == Data("{}".utf8))
    }

    @Test("a file under a component opening with a combining mark survives the next sweep")
    func combiningMarkAncestorIsKept() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/\u{0301}h/u/x.json"
        let homes = ["/\u{0301}h"]
        try mirror.apply(snapshot(homes: homes, files: [file(path, size: 2, chunks: [(0, "{}")])]))
        try mirror.apply(snapshot(homes: homes, files: [file(path, size: 2, reset: false, chunks: [])]))
        #expect(try bytes(try #require(mirror.local(path))) == Data("{}".utf8))
    }

    @Test("the cache root lives under the app's Caches directory, one per host")
    func rootForHost() {
        let id = UUID()
        let root = RemoteMirror.root(forHost: id)
        #expect(root.path.hasSuffix("/Library/Caches/app.swarmbar.SwarmBar/remote/\(id.uuidString)"))
    }

    @Test("the mirror root is created private to the user")
    func rootIsPrivate() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        try mirror.apply(snapshot(files: []))
        let attributes = try FileManager.default.attributesOfItem(atPath: mirror.root.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
    }

    @Test("reset removes everything the mirror holds")
    func resetRemovesTree() throws {
        let mirror = makeMirror()
        try mirror.apply(snapshot(files: [file("/home/u/.grok/active_sessions.json", size: 2, chunks: [(0, "{}")])]))
        try mirror.reset()
        #expect(!exists(mirror.root))
    }

    // MARK: Size

    @Test("a mirror file holding more than 8 MB keeps only its last 4 MB, at the same offsets")
    func oversizedMirrorFileIsTrimmed() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let line = String(repeating: "x", count: 99) + "\n"
        let half = Data(String(repeating: line, count: 50_000).utf8)
        let whole = half + half
        #expect(whole.count == 10_000_000)
        let path = "/home/u/.claude/projects/-home-u-a/huge.jsonl"
        // Growth is what makes a mirror big: a fresh ship and then appends.
        try mirror.apply(snapshot(files: [RemoteFileRecord(
            path: path, size: half.count, mtime: 1_792_000_000, created: nil, reset: true,
            chunks: [RemoteChunk(offset: 0, data: half)])]))
        try mirror.apply(snapshot(files: [RemoteFileRecord(
            path: path, size: whole.count, mtime: 1_792_000_001, created: nil, reset: false,
            chunks: [RemoteChunk(offset: half.count, data: half)])]))

        let local = try #require(mirror.local(path))
        let data = try bytes(local)
        let keep = RemoteMirror.trimKeepBytes
        #expect(data.count == whole.count)
        #expect(data.suffix(keep) == whole.suffix(keep))
        // The first line survives so a reader of the head (Codex's
        // session_meta, the creation fallback) still finds it.
        #expect(data.prefix(line.utf8.count) == Data(line.utf8))
        #expect(data[line.utf8.count..<(whole.count - keep)].allSatisfy { $0 == 0 })
        #expect(try allocated(local) <= RemoteMirror.trimThresholdBytes)

        let reference = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-ref-\(UUID().uuidString)")
        try whole.write(to: reference)
        defer { try? FileManager.default.removeItem(at: reference) }
        #expect(ClaudeCodeMonitor.tail(of: local) == ClaudeCodeMonitor.tail(of: reference))
    }

    @Test("a record over the per-file ceiling is an omission, and no file of that size is made")
    func oversizedRecordIsOmitted() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let huge = "/home/u/.kimi-code/session_index.jsonl"
        let farChunk = "/home/u/.grok/active_sessions.json"
        let warnings = try mirror.apply(snapshot(files: [
            file(huge, size: RemoteMirror.maxFileBytes + 1, chunks: [(0, "{}")]),
            file(farChunk, size: 2, chunks: [(RemoteMirror.maxFileBytes - 1, "{}"), (0, "[]")]),
        ]))
        #expect(!exists(try #require(mirror.local(huge))))
        // The chunk past the ceiling is skipped and never extends the file,
        // while the rest of the record still lands.
        #expect(try bytes(try #require(mirror.local(farChunk))) == Data("[]".utf8))
        #expect(warnings.count == 2)
    }

    @Test("an oversized record keeps what the mirror already held for that path")
    func oversizedRecordKeepsEarlierBytes() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.kimi-code/session_index.jsonl"
        try mirror.apply(snapshot(files: [file(path, size: 3, chunks: [(0, "{}\n")])]))
        try mirror.apply(snapshot(files: [
            file(path, size: RemoteMirror.maxFileBytes + 1, reset: false, chunks: [])
        ]))
        let local = try #require(mirror.local(path))
        #expect(try bytes(local) == Data("{}\n".utf8))
    }

    /// A name Linux allows (86 of U+0390 is 172 bytes) that this Mac spells
    /// decomposed, 258 characters, past APFS's 255.
    private static let undecomposable = String(repeating: "\u{390}", count: 86)

    @Test("a name this Mac cannot hold costs only its own records, never the snapshot")
    func unholdableNameCostsOnlyItsRecords() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let longDir = "/home/u/.claude/projects/\(Self.undecomposable)"
        let underIt = longDir + "/s.jsonl"
        let longFile = "/home/u/.claude/projects/p/\(Self.undecomposable).jsonl"
        let deep = "/home/u/.claude/projects/" + String(repeating: "abcdefghi/", count: 100) + "s.jsonl"
        let other = "/home/v/.claude/projects/p/s.jsonl"
        let warnings = try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v"],
            files: [
                file(underIt, size: 3, chunks: [(0, "{}\n")]),
                file(longFile, size: 3, chunks: [(0, "{}\n")]),
                file(deep, size: 3, chunks: [(0, "{}\n")]),
                file(other, size: 3, chunks: [(0, "{}\n")]),
            ],
            dirs: [RemoteDirRecord(path: longDir, mtime: 1_792_000_000, created: nil)]))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
        for path in [longDir, longFile, deep] {
            #expect(warnings.contains { $0.contains(DisplayText.line(path)) })
        }
        // The next snapshot carries on from the same stream.
        try mirror.apply(snapshot(homes: ["/home/u", "/home/v"], files: [
            file(other, size: 6, reset: false, chunks: [(3, "[]\n")]),
            file(longFile, size: 3, chunks: [(0, "{}\n")]),
        ]))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n[]\n".utf8))
    }

    /// The names are an account's to choose, thousands of them a snapshot,
    /// and each of these lines goes into the log.
    @Test("skipped records are quoted as bounded lines, the first few of a home by name")
    func skippedRecordsAreNamedBriefly() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let names = (0..<60).map { "/home/u/.codex/\u{202E}a\nb\($0)/" + String(repeating: "d/", count: 300) + "s.jsonl" }
        let other = "/home/v/.codex/" + String(repeating: "d/", count: 70) + "s.jsonl"
        let warnings = try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v"], files: (names + [other]).map { file($0, size: 1, chunks: [(0, "x")]) }))
        #expect(warnings.count == RemoteMirror.maxNamedSkips + 2)
        #expect(warnings.contains { $0.contains(other) })
        #expect(warnings.last == "skipped \(60 - RemoteMirror.maxNamedSkips) more records of /home/u")
        for warning in warnings {
            #expect(warning.unicodeScalars.count < 2 * DisplayText.maxScalars)
            #expect(!warning.unicodeScalars.contains("\n") && !warning.unicodeScalars.contains("\u{202E}"))
        }
    }

    @Test("only a refused name is one record's problem; a full disk still fails the snapshot")
    func nameRefusalIsTold() {
        let tooLong = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteInvalidFileName.rawValue,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))])
        #expect(RemoteMirror.isNameRefusal(tooLong))
        #expect(RemoteMirror.isNameRefusal(NSError(domain: NSPOSIXErrorDomain, code: Int(EILSEQ))))
        #expect(RemoteMirror.isNameRefusal(RemoteMirrorError.nameRefused("/home/u/x")))
        #expect(!RemoteMirror.isNameRefusal(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))))
        #expect(!RemoteMirror.isNameRefusal(CocoaError(.fileWriteOutOfSpace)))
        #expect(!RemoteMirror.isNameRefusal(RemoteMirrorError.cannotCreate("/home/u/x")))
    }

    @Test("a record this Mac cannot hold is not vouched for, like an omission")
    func unholdableNameIsNotVouched() {
        let mirror = makeMirror()
        let path = "/home/u/.codex/sessions/2026/08/01/rollout-\(Self.undecomposable).jsonl"
        let index = RemoteStateVouch.index(snapshot(files: [file(path, size: 3, chunks: [])]), mirror: mirror)
        #expect(index.omitted.contains(path))
        #expect(!index.listed.contains(path))
    }

    @Test("a file shipped whole is never trimmed, since a cut database is a corrupt one")
    func wholeFileIsNotTrimmed() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let whole = Data((0..<9_000_000).map { UInt8(truncatingIfNeeded: $0 % 251 + 1) })
        let path = "/home/u/.local/share/opencode/opencode.db"
        try mirror.apply(snapshot(files: [RemoteFileRecord(
            path: path, size: whole.count, mtime: 1_792_000_000, created: nil, reset: true,
            chunks: [RemoteChunk(offset: 0, data: whole)])]))
        #expect(try bytes(try #require(mirror.local(path))) == whole)
    }

    // MARK: What a host may make the mirror hold

    @Test("a record outside every listed home is refused and never written")
    func recordOutsideHomesIsRefused() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let outside = "/srv/fill/a.bin"
        let warnings = try mirror.apply(snapshot(
            files: [file(outside, size: 2, chunks: [(0, "{}")])],
            dirs: [RemoteDirRecord(path: "/srv/fill/d", mtime: 1_792_000_000, created: nil)],
            omitted: [RemoteOmission(path: "/srv/keepme", reason: "synthetic")]))
        #expect(!exists(try #require(mirror.local("/srv"))))
        #expect(warnings.contains { $0.contains(outside) })
    }

    /// A home dropped from the list, or a path an older build let in, is
    /// swept like anything else the snapshot no longer accounts for.
    @Test("a file outside every home the next snapshot lists is gone after it")
    func fileOutsideListedHomesIsSwept() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let elsewhere = "/home/v/.claude/projects/-home-v-a/t.jsonl"
        try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v"], files: [file(elsewhere, size: 2, chunks: [(0, "{}")])]))
        #expect(exists(try #require(mirror.local(elsewhere))))
        // A stray at the root, as a hostile host's earlier writes would be.
        try Data("x".utf8).write(to: mirror.root.appendingPathComponent("stray"))
        try mirror.apply(snapshot(homes: ["/home/u"], files: []))
        #expect(!exists(try #require(mirror.local("/home/v"))))
        #expect(!exists(mirror.root.appendingPathComponent("stray")))
        #expect(exists(mirror.root))
    }

    /// An omission keeps its subtree, so a host could otherwise keep adding
    /// files beneath one it omits every time.
    @Test("an omission outside every home keeps nothing")
    func omissionOutsideHomesKeepsNothing() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let old = "/home/v/x/old.bin"
        try mirror.apply(snapshot(homes: ["/home/u", "/home/v"], files: [file(old, size: 2, chunks: [(0, "{}")])]))
        try mirror.apply(snapshot(
            homes: ["/home/u"], files: [], omitted: [RemoteOmission(path: "/home/v/x", reason: "synthetic")]))
        #expect(!exists(try #require(mirror.local(old))))
    }

    @Test("a record carrying more than the helper ever ships in one is an omission")
    func recordOverTheHelperCeilingIsOmitted() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.local/share/opencode/opencode.db"
        let big = Data(count: RemoteMirror.maxRecordBytes + 1)
        let warnings = try mirror.apply(snapshot(files: [RemoteFileRecord(
            path: path, size: big.count, mtime: 1_792_000_000, created: nil, reset: true,
            chunks: [RemoteChunk(offset: 0, data: big)])]))
        #expect(!exists(try #require(mirror.local(path))))
        #expect(warnings.contains { $0.contains(path) })
    }

    /// A host keeps one stream and adds a little more every poll, beneath
    /// an omission it repeats so the sweep keeps the old files. Each
    /// snapshot on its own is small; the total is what is bounded. Past it
    /// the home is given no more, and the stream goes on for the others.
    @Test("no run of snapshots on one stream takes the mirror past its budget")
    func cumulativeBudgetHolds() throws {
        let budget = RemoteMirror.Budget(allocatedBytes: 256 * 1024, entries: 1000)
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)"),
            budget: budget)
        defer { try? mirror.reset() }
        let omission = RemoteOmission(path: "/home/u/fill", reason: "synthetic")
        var leftOut = 0, log = ""
        for poll in 0..<64 {
            // A head and a tail, each costing at least a block on disk.
            let chunks = [(0, "x"), (8192, "x")]
            let record = file("/home/u/fill/\(poll).bin", size: 2 * 8192, chunks: chunks)
            log += "v\(poll)\n"
            let other = file("/home/v/.kimi-code/session_index.jsonl", size: log.utf8.count, reset: poll == 0,
                             chunks: [(log.utf8.count - "v\(poll)\n".utf8.count, "v\(poll)\n")])
            let warnings = try mirror.apply(snapshot(
                homes: ["/home/u", "/home/v"], files: [record, other], omitted: [omission]))
            leftOut += warnings.isEmpty ? 0 : 1
            #expect(mirror.usage().bytes <= budget.allocatedBytes)
            #expect(try bytes(try #require(mirror.local(other.path))) == Data(log.utf8))
        }
        #expect(leftOut > 0, "the mirror kept accepting past its budget")
    }

    @Test("a home naming more entries than the budget allows is given no more than that")
    func entryBudgetHolds() throws {
        let budget = RemoteMirror.Budget(allocatedBytes: 1024 * 1024 * 1024, entries: 20)
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)"),
            budget: budget)
        defer { try? mirror.reset() }
        let dirs = (0..<40).map { RemoteDirRecord(path: "/home/u/d\($0)", mtime: 1_792_000_000, created: nil) }
        let warnings = try mirror.apply(snapshot(files: [], dirs: dirs))
        #expect(warnings.count == 1 && warnings[0].contains("/home/u"))
        // "/home" and "/home/u" are entries as well.
        #expect(mirror.usage().entries == budget.entries)
        #expect(exists(try #require(mirror.local("/home/u/d17"))))
        #expect(!exists(try #require(mirror.local("/home/u/d18"))))
    }

    // MARK: What one path may cost

    @Test("a home or an omission of hundreds of thousands of components is refused in bounded time")
    func hugeHomeOrOmissionIsRefused() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let long = String(repeating: "/a", count: 200_000)
        // Checked before apply, so a build without the bound fails here
        // rather than building every prefix of the path.
        try #require(mirror.local("/home/u" + long) == nil)
        let other = "/home/v/.claude/projects/p/s.jsonl"
        let start = ContinuousClock.now
        try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v", "/home/w" + long],
            files: [file(other, size: 3, chunks: [(0, "{}\n")])],
            omitted: [RemoteOmission(path: "/home/u" + long, reason: "synthetic")]))
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
        #expect(!exists(try #require(mirror.local("/home/w"))))
        #expect(!exists(try #require(mirror.local("/home/u/a"))))
    }

    /// Two thousand components fit in the longest path looked at, and a
    /// stack frame for each is more than a background thread has.
    @Test("records and homes of thousands of components are placed without a stack to match")
    func deepRecordsArePlaced() async throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let deep = String(repeating: "/a", count: RemoteMirror.maxRemotePathBytes / 2 - 20)
        let other = "/home/v/.claude/projects/p/s.jsonl"
        let one = snapshot(
            homes: ["/home/u", "/home/v", "/srv" + deep],
            files: [file("/home/u" + deep, size: 1, chunks: [(0, "x")]), file("/srv" + deep + "/b", size: 1, chunks: [(0, "x")]),
                    file(other, size: 3, chunks: [(0, "{}\n")])])
        try #require(one.files.allSatisfy { mirror.local($0.path) != nil })
        // On the pool the monitor applies on.
        let warnings = try await Task.detached { try mirror.apply(one) }.value
        #expect(mirror.sharedHomes(in: one).isEmpty)
        #expect(warnings.count == 3)
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
    }

    @Test("a path deeper than the mirror allows is refused, as a file, dir, omission or home")
    func overDeepPathsAreRefused() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        // "home" and "u" are two levels, so this is exactly maxDepth deep.
        let deepest = "/home/u" + String(repeating: "/d", count: RemoteMirror.maxDepth - 2)
        #expect(mirror.holds(try #require(mirror.local(deepest))))
        let tooDeep = deepest + "/s.jsonl"
        #expect(!mirror.holds(try #require(mirror.local(tooDeep))))

        let other = "/home/v/.claude/projects/p/s.jsonl"
        let deepHome = "/home" + String(repeating: "/h", count: RemoteMirror.maxDepth)
        let warnings = try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v", deepHome],
            files: [file(tooDeep, size: 3, chunks: [(0, "{}\n")]), file(other, size: 3, chunks: [(0, "{}\n")])],
            dirs: [RemoteDirRecord(path: deepest + "/x", mtime: 1_792_000_000, created: nil)],
            omitted: [RemoteOmission(path: deepest + "/o", reason: "synthetic")]))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
        #expect(!exists(try #require(mirror.local(tooDeep))))
        #expect(!exists(try #require(mirror.local(deepest + "/x"))))
        for path in [tooDeep, deepest + "/x", deepest + "/o", deepHome] {
            #expect(warnings.contains { $0.contains(path) }, "no warning for \(path)")
        }
        let index = RemoteStateVouch.index(snapshot(files: [file(tooDeep, size: 3, chunks: [])]), mirror: mirror)
        #expect(index.omitted.contains(tooDeep))
        #expect(!index.listed.contains(tooDeep))
    }

    // MARK: Names Foundation does not give back as they are

    /// Everything on disk in the mirror, whoever put it there, by lists that
    /// give every name as it is.
    private func onDisk(_ mirror: RemoteMirror) -> (entries: Int, bytes: Int) {
        var found = (entries: 0, bytes: 0)
        for case let url as URL in FileManager.default.enumerator(at: mirror.root, includingPropertiesForKeys: nil)! {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            found.entries += 1
            found.bytes += Int(info.st_blocks) * 512
        }
        return found
    }

    /// Foundation lists such a name without its first character, and one that
    /// is nothing else as an empty one. What the host put under the first
    /// kind was neither counted nor ever swept, a new file for every poll,
    /// and a directory of the second kind was entered again from inside
    /// itself until the stack ran out, which ended the app.
    @Test("a name that opens with U+FEFF costs its own record, whatever it is part of", arguments: [
        "\u{FEFF}", "\u{FEFF}x", "\u{FEFF}\u{FEFF}", "\u{FEFF}\u{301}x",
    ])
    func namesOpeningWithAMarkAreRefused(name: String) async throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let other = "/home/v/.claude/projects/p/s.jsonl", kept = "/home/u/.codex/sessions/a\(name)b/rollout-k.jsonl"
        var text = ""
        for poll in 0..<4 {
            let line = "{}\n", grown = file(
                other, size: text.utf8.count + line.utf8.count, reset: poll == 0, chunks: [(text.utf8.count, line)])
            text += line
            let odd = ["/home/u/.codex/sessions/\(name)/rollout-\(poll).jsonl", "/home/u/.codex/sessions/\(name)\(poll)"]
            // What a home over the helper's limits says of itself, with the
            // rest of it left as it was.
            let next = snapshot(
                homes: ["/home/u", "/home/v"],
                files: [grown] + (poll % 2 == 0 ? odd.map { file($0, size: 9_000, chunks: [(0, String(repeating: "x", count: 9_000))]) } : [])
                    + (poll == 0 ? [file(kept, size: 3, chunks: [(0, "{}\n")])] : []),
                dirs: [RemoteDirRecord(path: "/home/u/.codex/sessions/\(name)", mtime: 1_792_000_000, created: nil)],
                omitted: poll == 0 ? [] : [RemoteOmission(path: "/home/u", reason: "synthetic")])
            // On the pool the monitor applies on, whose stack is the small one.
            let warnings = try await Task.detached { try mirror.apply(next) }.value
            #expect(warnings.count { $0.contains(RemoteMirror.unheldReason) } == (poll % 2 == 0 ? 3 : 1))
            #expect(try bytes(try #require(mirror.local(other))) == Data(text.utf8))
            #expect(try bytes(try #require(mirror.local(kept))) == Data("{}\n".utf8), "poll \(poll)")
            let index = RemoteStateVouch.index(next, mirror: mirror)
            #expect(index.listed == (poll == 0 ? [other, kept] : [other]))
            if poll % 2 == 0 { #expect(index.omitted.isSuperset(of: odd)) }
            let usage = mirror.usage(), disk = onDisk(mirror)
            #expect(usage.entries == disk.entries && usage.bytes == disk.bytes, "poll \(poll): \(usage), on disk \(disk)")
            // home, u, .codex, sessions, a..b and its file, v's file and what
            // it is in.
            #expect(disk.entries == 11)
        }
    }

    /// Nothing is written for a home that is called as another is but for a
    /// mark in front, and neither is anything held against the other. Its
    /// owner had only to name a file as one there is named to take that one
    /// out: the names some tools use are the same in every home, or are a
    /// process id that anybody can list.
    @Test("a home that cannot be held here takes no file out of the one it is called after", arguments: [
        "/home/\u{FEFF}v", "/home/\u{FEFF}\u{FEFF}v", "/\u{FEFF}home/v",
    ])
    func aHomeThatIsNotHeldCollidesWithNothing(odd: String) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let names = ["/.grok/active_sessions.json", "/.claude/sessions/70.json", "/.claude/projects/p/s.jsonl"]
        for poll in 0..<2 {
            let next = snapshot(
                homes: [odd, "/home/v"],
                files: names.flatMap { name in
                    [odd, "/home/v"].map { file($0 + name, size: 3, reset: poll == 0, chunks: poll == 0 ? [(0, "[]\n")] : []) }
                },
                // And as a directory, and left out, for two more ways to be named.
                dirs: names.map { RemoteDirRecord(path: odd + $0 + "/d", mtime: 1_792_000_000, created: nil) },
                omitted: names.map { RemoteOmission(path: odd + $0, reason: "synthetic") })
            #expect(mirror.collidingFiles(in: next).isEmpty)
            let warnings = try mirror.apply(next)
            #expect(!warnings.contains { $0.contains(RemoteMirror.collisionReason) }, "\(warnings)")
            for name in names { #expect(try bytes(try #require(mirror.local("/home/v" + name))) == Data("[]\n".utf8)) }
            #expect(RemoteStateVouch.index(next, mirror: mirror).listed == Set(names.map { "/home/v" + $0 }))
            #expect(onDisk(mirror).entries == 10)
        }
        // Two that are held and are one here still cost both.
        let twins = snapshot(files: ["s", "S"].map { file("/home/u/.claude/projects/p/\($0).jsonl", size: 3, chunks: [(0, "[]\n")]) })
        #expect(mirror.collidingFiles(in: twins).count == 2)
    }

    /// The mirror takes none in, and must not depend on it: what stands in
    /// it already, from whatever source, is counted once and swept like
    /// anything else.
    @Test("an entry of any name already in the mirror is counted, and goes when its home is read")
    func anyEntryIsCountedAndSwept() async throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let mine = "/home/u/.codex/sessions/rollout-m.jsonl"
        let first = snapshot(files: [file(mine, size: 3, chunks: [(0, "{}\n")])])
        try mirror.apply(first)
        let sessions = try #require(mirror.local("/home/u/.codex/sessions")).path
        // Two that would lead back to where they are, one inside another, each
        // beside a sibling.
        for directory in ["\u{FEFF}", "\u{FEFF}/\u{FEFF}", "\u{FEFF}/s", "s", "\u{FEFF}s"] {
            #expect(mkdir(sessions + "/" + directory, 0o700) == 0)
        }
        for name in ["\u{FEFF}/\u{FEFF}/f", "\u{FEFF}f", "\u{200B}", "\u{FEFF}s/\u{2060}f"] {
            let descriptor = open(sessions + "/" + name, O_CREAT | O_WRONLY, 0o600)
            #expect(descriptor >= 0)
            close(descriptor)
        }
        let left = snapshot(files: [], omitted: [RemoteOmission(path: "/home/u", reason: "synthetic")])
        _ = try await Task.detached { try mirror.apply(left) }.value
        #expect(mirror.usage().entries == 14)
        #expect(onDisk(mirror).entries == 14)
        _ = try await Task.detached {
            try mirror.apply(self.snapshot(files: [self.file(mine, size: 3, reset: false, chunks: [])]))
        }.value
        #expect(mirror.usage().entries == 5)
        #expect(onDisk(mirror).entries == 5)
        #expect(try bytes(try #require(mirror.local(mine))) == Data("{}\n".utf8))
    }

    /// Whatever runs an apply has half a megabyte of stack or less, and how
    /// deep a tree goes must not decide whether that is enough. This one is
    /// nearly as deep as a path can name, far past what the mirror itself
    /// makes: the last few bytes are left for a temporary directory reached
    /// through a link, as /var is.
    @Test("no tree in the mirror is too deep for a small stack")
    func deepTreesNeedNoStack() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let mine = "/home/u/.codex/sessions/rollout-m.jsonl"
        try mirror.apply(snapshot(files: [file(mine, size: 3, chunks: [(0, "{}\n")])]))
        var directory = try #require(mirror.local("/home/u/.codex/sessions")).path
        var levels = 0
        while directory.utf8.count < Int(PATH_MAX) - 32, mkdir(directory + "/d", 0o700) == 0 {
            directory += "/d"
            levels += 1
        }
        #expect(levels > 300)
        let left = snapshot(files: [], omitted: [RemoteOmission(path: "/home/u", reason: "synthetic")])
        let listed = snapshot(files: [file(mine, size: 3, reset: false, chunks: [])])
        let failure = Mutex<(any Error)?>(nil), counted = Mutex(0), done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do {
                try mirror.apply(left)
                counted.withLock { $0 = mirror.usage().entries }
                try mirror.apply(listed)
            } catch {
                failure.withLock { $0 = error }
            }
            done.signal()
        }
        thread.stackSize = 128 << 10
        thread.start()
        done.wait()
        #expect(failure.withLock { $0 } == nil)
        // Nor is it followed past where the mirror itself writes: so many
        // directories, one in another, and the file.
        #expect(counted.withLock { $0 } == RemoteMirror.maxDepth + 1)
        #expect(onDisk(mirror).entries == 5)
    }

    /// Every kind of character Foundation might drop, fold or respell, alone,
    /// first and last in a name. All 126,167 names there are to make this way
    /// were tried once; this is those that have shown up odd in some list or
    /// could, by what they are.
    @Test("the names in a directory are given as the file system has them")
    func namesAreGivenAsTheyAre() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var made = Set<[UInt8]>()
        for value in UInt32(1)...0x1FFFF {
            guard let scalar = Unicode.Scalar(value), scalar != "/" else { continue }
            let properties = scalar.properties
            let isOdd = properties.isDefaultIgnorableCodePoint || properties.generalCategory == .format
                || properties.generalCategory == .control || properties.isWhitespace || value % 997 == 0
            guard isOdd, properties.generalCategory != .unassigned else { continue }
            for name in ["\(scalar)", "\(scalar)z", "a\(scalar)"] {
                // Only what is new: another spelling of an entry is that entry.
                let descriptor = open(directory.path + "/" + name, O_CREAT | O_EXCL | O_WRONLY, 0o600)
                guard descriptor >= 0 else { continue }
                close(descriptor)
                made.insert(Array(name.utf8))
            }
        }
        #expect(made.count > 700)
        let names = try RemoteMirror.names(in: directory.path)
        #expect(names.count == made.count)
        #expect(Set(names.map { Array($0.utf8) }) == made)
        // Not there is not the same as empty.
        #expect(throws: (any Error).self) { try RemoteMirror.names(in: directory.path + "/none") }
    }

    @Test("the sweep keeps an ancestor spelled precomposed in one snapshot and decomposed in the next")
    func sweepKeepsCanonicallyEqualAncestors() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let composed = "/home/u/.claude/projects/caf\u{E9}/a/s.jsonl"
        let decomposed = "/home/u/.claude/projects/cafe\u{301}/a/s.jsonl"
        try mirror.apply(snapshot(files: [file(composed, size: 3, chunks: [(0, "{}\n")])]))
        let stranger = try #require(mirror.local(composed)).deletingLastPathComponent()
            .appendingPathComponent("stranger")
        try Data("x".utf8).write(to: stranger)
        try mirror.apply(snapshot(files: [file(decomposed, size: 3, reset: false, chunks: [])]))
        #expect(try bytes(try #require(mirror.local(decomposed))) == Data("{}\n".utf8))
        #expect(!exists(stranger))
    }

    // MARK: Records that name the same entry here

    /// Runs one snapshot holding `files` and `dirs` in /home/u beside an
    /// ordinary file in /home/v, then a second on the same stream, and
    /// returns the first's warnings and the vouch index.
    private func applyBesideAnotherHome(
        _ mirror: RemoteMirror, files: [RemoteFileRecord], dirs: [String] = []
    ) throws -> (warnings: [String], index: RemoteStateVouch.Index) {
        let other = "/home/v/.claude/projects/p/s.jsonl"
        let dirRecords = dirs.map { RemoteDirRecord(path: $0, mtime: 1_792_000_000, created: nil) }
        let first = snapshot(
            homes: ["/home/u", "/home/v"],
            files: files + [file(other, size: 3, chunks: [(0, "{}\n")])],
            dirs: dirRecords)
        let warnings = try mirror.apply(first)
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
        // The stream carries on: the next snapshot appends to what landed.
        try mirror.apply(snapshot(homes: ["/home/u", "/home/v"], files: files + [
            file(other, size: 6, reset: false, chunks: [(3, "[]\n")])
        ], dirs: dirRecords))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n[]\n".utf8))
        return (warnings, RemoteStateVouch.index(first, mirror: mirror))
    }

    @Test("a file and a directory that differ only in case cost only the file")
    func fileAndDirDifferingInCase() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let base = "/home/u/.codex/sessions/2026/08/01"
        let clash = base + "/A"
        let child = base + "/a/rollout-x.jsonl"
        let result = try applyBesideAnotherHome(mirror, files: [
            file(clash, size: 3, chunks: [(0, "{}\n")]),
            file(child, size: 3, chunks: [(0, "[]\n")]),
        ], dirs: [base + "/a"])
        #expect(result.warnings.contains { $0.contains(clash) })
        #expect(try bytes(try #require(mirror.local(child))) == Data("[]\n".utf8))
        #expect(result.index.omitted.contains(clash))
        #expect(!result.index.listed.contains(clash))
    }

    @Test("a file and a directory under the same path string cost only the file")
    func fileAndDirWithOnePath() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let clash = "/home/u/.codex/sessions/p"
        let child = clash + "/c.jsonl"
        let result = try applyBesideAnotherHome(mirror, files: [
            file(clash, size: 3, chunks: [(0, "{}\n")]),
            file(child, size: 3, chunks: [(0, "[]\n")]),
        ], dirs: [clash])
        #expect(result.warnings.contains { $0.contains(clash) })
        #expect(try bytes(try #require(mirror.local(child))) == Data("[]\n".utf8))
        #expect(result.index.omitted.contains(clash))
    }

    @Test("two files that differ only in case are both skipped, never written over each other")
    func filesDifferingInCase() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let upper = "/home/u/.codex/sessions/X.jsonl"
        let lower = "/home/u/.codex/sessions/x.jsonl"
        let result = try applyBesideAnotherHome(mirror, files: [
            file(upper, size: 3, chunks: [(0, "{}\n")]),
            file(lower, size: 3, chunks: [(0, "[]\n")]),
        ])
        for path in [upper, lower] {
            #expect(result.warnings.contains { $0.contains(path) })
            #expect(result.index.omitted.contains(path))
            #expect(!result.index.listed.contains(path))
        }
    }

    @Test("a directory the sweep could not empty, standing where a file goes, costs only that file")
    func unemptiedDirectoryAtFilePath() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.codex/sessions/z"
        try mirror.apply(snapshot(files: [file(path + "/c", size: 3, chunks: [(0, "{}\n")])]))
        let directory = try #require(mirror.local(path))
        // Unlistable, so the sweep leaves what is inside it.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let other = "/home/u/.codex/sessions/o.jsonl"
        let warnings = try mirror.apply(snapshot(files: [
            file(path, size: 3, chunks: [(0, "[]\n")]),
            file(other, size: 3, chunks: [(0, "{}\n")]),
        ]))
        #expect(warnings.contains { $0.contains(path) })
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
    }

    // MARK: Homes this Mac cannot keep apart

    /// Two homes that are two directories on the host and one on this Mac,
    /// or one inside the other only here, or one inside what the other's
    /// monitors read.
    static let homesSharingADirectory = [
        ("/home/ann", "/home/Ann"),
        ("/home/caf\u{E9}", "/home/cafe\u{301}"),
        ("/home/stra\u{DF}e", "/home/STRASSE"),
        // A letter APFS folds and Foundation's folding leaves alone.
        ("/home/\u{432}era", "/home/\u{1C80}era"),
        ("/home/ann", "/home/Ann/b"),
        ("/home/Ann/b", "/home/ann"),
        ("/home/caf\u{E9}/b", "/home/cafe\u{301}"),
        ("/home/ann", "/home/ann/.codex/sessions/b"),
        ("/home/ann", "/home//ann"),
    ]

    private func transcript(_ home: String) -> String { home + "/.claude/projects/p/s.jsonl" }

    @Test("homes that would share a directory here are never written, and no other home is held up",
          arguments: homesSharingADirectory)
    func homesSharingADirectoryAreNotWritten(first: String, second: String) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let homes = [first, second, "/home/v"], other = transcript("/home/v")
        let one = snapshot(homes: homes, files: [
            file(transcript(first), size: 6, chunks: [(0, "first\n")]),
            file(transcript(second), size: 7, chunks: [(0, "second\n")]),
            file(other, size: 3, chunks: [(0, "{}\n")]),
        ], dirs: [RemoteDirRecord(path: first + "/.claude", mtime: 1_792_000_000, created: nil)])
        try mirror.apply(one)
        #expect(mirror.sharedHomes(in: one) == [first, second])
        for home in [first, second] {
            #expect(!exists(try #require(mirror.local(transcript(home)))))
            #expect(!exists(try #require(mirror.local(home + "/.claude"))))
            #expect(mirror.home(home) == nil)
            let index = RemoteStateVouch.index(one, mirror: mirror)
            #expect(index.omitted.contains(home) && !index.listed.contains(transcript(home)))
        }
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
        #expect(mirror.home("/home/v") == mirror.local("/home/v"))
        // The stream goes on, for the other home alone.
        let two = snapshot(homes: homes, files: [
            file(transcript(first), size: 6, reset: false, chunks: []),
            file(transcript(second), size: 14, reset: false, chunks: [(7, "second\n")]),
            file(other, size: 6, reset: false, chunks: [(3, "[]\n")]),
        ])
        try mirror.apply(two)
        #expect(!exists(try #require(mirror.local(transcript(first)))))
        #expect(!exists(try #require(mirror.local(transcript(second)))))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n[]\n".utf8))
    }

    @Test("homes that only look alike, or lie apart inside one another, are each kept", arguments: [
        ["/home/ann", "/home/anna", "/home/an", "/home/ann-b", "/home/ann.b"],
        ["/home/ann", "/home/ann/b", "/home/ann/b/c"],
        ["/root", "/home/root", "/home/r"],
    ])
    func separateHomesAreKept(homes: [String]) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let one = snapshot(homes: homes, files: homes.map {
            file(transcript($0), size: $0.utf8.count, chunks: [(0, $0)])
        })
        #expect(mirror.sharedHomes(in: one).isEmpty)
        #expect(try mirror.apply(one).isEmpty)
        try mirror.apply(snapshot(homes: homes, files: homes.map {
            file(transcript($0), size: $0.utf8.count, reset: false, chunks: [])
        }))
        for home in homes {
            #expect(try bytes(try #require(mirror.local(transcript(home)))) == Data(home.utf8))
        }
        // The same home named twice is one home, not two sharing a place,
        // unless it is said to be two accounts'.
        #expect(mirror.sharedHomes(in: snapshot(homes: homes + homes, files: [])).isEmpty)
        let two = [RemoteHome(path: homes[0], user: "u"), RemoteHome(path: homes[0], user: "v")]
        #expect(mirror.sharedHomes(in: RemoteSnapshot(
            ok: true, protocolVersion: 3, stream: "s", hostname: "devbox", system: "Linux", now: 0,
            homes: two, files: [], dirs: [], omitted: [], warnings: [], processes: [],
            processesFailed: false)) == [homes[0]])
    }

    /// A home inside one that is not read lies in a directory that is
    /// neither written nor swept, so it is not read either.
    @Test("a home inside one that shares its directory is not read either")
    func homeInsideASharedOneIsNotRead() {
        let mirror = makeMirror()
        for twins in [["/home/ann", "/home/Ann"], ["/home/Ann", "/home/ann"]] {
            let homes = ["/home/ann/b/c"] + twins + ["/home/v"]
            #expect(mirror.sharedHomes(in: snapshot(homes: homes, files: [])) == Set(homes.dropLast()))
        }
    }

    /// An account whose home appears beside one already mirrored, in a
    /// spelling this Mac folds onto it, must not cost that home its files,
    /// and what either ships meanwhile is not here once they part again.
    @Test("a home's files outlive a twin that comes and goes", arguments: [
        ("/home/ann", "/home/Ann"), ("/home/caf\u{E9}", "/home/cafe\u{301}"),
    ])
    func filesOutliveATwin(mine: String, twin: String) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = transcript(mine), local = try #require(mirror.local(path))
        let quiet = mine + "/.claude/projects/p/quiet.jsonl"
        try mirror.apply(snapshot(homes: [mine], files: [
            file(path, size: 4, chunks: [(0, "one\n")]), file(quiet, size: 6, chunks: [(0, "quiet\n")]),
        ]))
        for poll in 0..<3 {
            try mirror.apply(snapshot(homes: [mine, twin], files: [
                poll == 0 ? file(path, size: 8, reset: false, chunks: [(4, "two\n")])
                    : file(path, size: 8, reset: false, chunks: []),
                file(quiet, size: 6, reset: false, chunks: []),
                file(transcript(twin), size: 5, reset: poll == 0, chunks: poll == 0 ? [(0, "twin\n")] : []),
            ]))
            #expect(try bytes(local) == Data("one\n".utf8))
        }
        // Alone again. The file that moved on meanwhile is waited for, and
        // the one that did not is as good as it was.
        let after = snapshot(homes: [mine], files: [
            file(path, size: 12, reset: false, chunks: [(8, "six\n")]),
            file(quiet, size: 6, reset: false, chunks: []),
        ])
        try mirror.apply(after)
        #expect(mirror.home(mine) != nil)
        #expect(try bytes(local) == Data("one\n".utf8))
        #expect(try bytes(try #require(mirror.local(quiet))) == Data("quiet\n".utf8))
        let index = RemoteStateVouch.index(after, mirror: mirror)
        #expect(index.omitted.contains(path) && index.listed.contains(quiet))
        try mirror.apply(snapshot(homes: [mine], files: [file(path, size: 5, chunks: [(0, "anew\n")])]))
        #expect(try bytes(local) == Data("anew\n".utf8))
    }

    /// The other way round: the home that was mirrored goes, and the one
    /// that shared its place is left. None of the first one's state may
    /// show as the second's, with or without a snapshot listing both.
    @Test("a home never inherits the files of the one whose place it takes", arguments: [
        ("/home/ann", "/home/Ann", true), ("/home/ann", "/home/Ann", false),
        ("/home/caf\u{E9}", "/home/cafe\u{301}", true), ("/home/caf\u{E9}", "/home/cafe\u{301}", false),
    ])
    func homeNeverInheritsItsTwinsFiles(gone: String, left: String, together: Bool) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let mine = file(transcript(left), size: 5, chunks: [(0, "mine\n")])
        try mirror.apply(snapshot(homes: [gone], files: [
            file(transcript(gone), size: 5, chunks: [(0, "gone\n")]),
            file(gone + "/.claude/sessions/1.json", size: 2, chunks: [(0, "{}")]),
        ]))
        if together {
            try mirror.apply(snapshot(homes: [gone, left], files: [
                file(transcript(gone), size: 5, reset: false, chunks: []), mine,
            ]))
        }
        // The helper sent this home's transcript already, if it could, and
        // cannot read its session record this time.
        try mirror.apply(snapshot(
            homes: [left],
            files: [together ? file(transcript(left), size: 5, reset: false, chunks: []) : mine],
            omitted: [RemoteOmission(path: left + "/.claude/sessions/1.json", reason: "unreadable")]))
        let transcript = try #require(mirror.local(transcript(left)))
        if together {
            #expect(!exists(transcript))
        } else {
            #expect(try bytes(transcript) == Data("mine\n".utf8))
        }
        #expect(!exists(try #require(mirror.local(left + "/.claude/sessions/1.json"))))
        #expect(mirror.usage().entries == (together ? 1 : 6))
    }

    /// A gone home's directory goes whole where another takes its name, and
    /// a home that lay inside it goes with it. What the host says is
    /// unchanged there is not here any more.
    @Test("a home inside one that is gone is waited for, not made again as zeros")
    func homeInsideAGoneOneIsWaitedFor() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let inner = "/home/ann/b", path = transcript(inner)
        let unchanged = file(path, size: 4, reset: false, chunks: [])
        try mirror.apply(snapshot(homes: ["/home/ann", inner], files: [file(path, size: 4, chunks: [(0, "one\n")])]))
        try mirror.apply(snapshot(homes: ["/home/Ann", inner], files: [unchanged]))
        let alone = snapshot(homes: [inner], files: [unchanged])
        try mirror.apply(alone)
        #expect(mirror.home(inner) != nil)
        #expect(!exists(try #require(mirror.local(path))))
        #expect(RemoteStateVouch.index(alone, mirror: mirror).omitted == [path])
    }

    /// The helper reads the homes and their files one after the other, so a
    /// home can be missing from the first while its files are listed. They
    /// are still that home's, however like another's name its own is.
    @Test("files of a home not listed are never taken for those of its twin", arguments: [
        ("/home/ann", "/home/Ann"), ("/home/caf\u{E9}", "/home/cafe\u{301}"),
    ])
    func filesOfAnUnlistedHomeAreNotItsTwins(listed: String, missing: String) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let next = snapshot(
            homes: [listed],
            files: [file(transcript(missing), size: 8, chunks: [(0, "missing\n")])],
            dirs: [RemoteDirRecord(path: missing + "/.codex", mtime: 1_792_000_000, created: nil)],
            omitted: [RemoteOmission(path: missing + "/.grok", reason: "synthetic")])
        let warnings = try mirror.apply(next)
        #expect(warnings.count == 1 && warnings[0].contains("not in any home"))
        #expect(mirror.usage().entries == 0)
        #expect(mirror.behind == [transcript(missing)])
    }

    /// Directories fold together too, inside one home (two projects named
    /// alike) or above two (/Srv/a and /srv/b), and hold files that do not.
    /// Swept by spelling, whichever file was listed under the other one's
    /// went on every poll, and came back as zeros.
    @Test("files in directories that fold together are all kept", arguments: [
        ["/home/u/.claude/projects/-home-u-App", "/home/u/.claude/projects/-home-u-app"],
        ["/home/u/.claude/projects/caf\u{C9}", "/home/u/.claude/projects/cafe\u{301}"],
        ["/Srv/a/.claude/projects/p", "/srv/b/.claude/projects/p"],
    ])
    func filesInFoldedDirectoriesAreKept(directories: [String]) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let homes = Array(Set(directories.map { String($0.prefix(upTo: $0.range(of: "/.claude")!.lowerBound)) }))
        let paths = directories.enumerated().map { "\($1)/\($0).jsonl" }
        for poll in 0..<4 {
            // Shipped whole, then only what was appended, then nothing new.
            let next = snapshot(homes: homes, files: paths.map { path in
                switch poll {
                case 0: file(path, size: 4, chunks: [(0, "one\n")])
                case 1: file(path, size: 8, reset: false, chunks: [(4, "two\n")])
                default: file(path, size: 8, reset: false, chunks: [])
                }
            }, dirs: directories.map { RemoteDirRecord(path: $0, mtime: 1_792_000_000, created: nil) })
            #expect(mirror.sharedHomes(in: next).isEmpty)
            #expect(try mirror.apply(next).isEmpty)
            for path in paths {
                #expect(try bytes(try #require(mirror.local(path))) == Data((poll == 0 ? "one\n" : "one\ntwo\n").utf8))
            }
            #expect(RemoteStateVouch.index(next, mirror: mirror).listed == Set(paths))
        }
        // One that is gone from the host still goes.
        try mirror.apply(snapshot(homes: homes, files: [file(paths[0], size: 8, reset: false, chunks: [])]))
        #expect(exists(try #require(mirror.local(paths[0]))))
        #expect(!exists(try #require(mirror.local(paths[1]))))
    }

    /// The rule is only as good as the key it compares by. Every character
    /// that has a case or a decomposition is put on this volume, and any
    /// two the file system holds as one entry must share a key.
    @Test("no two names this volume holds as one have different keys")
    func foldedKeyCoversThisVolume() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mirror-fold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var held: [UInt64: String] = [:], tried = Set<[UInt8]>(), apart: [String] = []
        func put(_ name: String) {
            guard tried.insert(Array(name.utf8)).inserted else { return }
            let descriptor = open(directory.path + "/" + name, O_CREAT | O_RDONLY, 0o600)
            guard descriptor >= 0 else { return }
            var info = stat()
            fstat(descriptor, &info)
            close(descriptor)
            if let twin = held[UInt64(info.st_ino)] {
                if RemoteMirror.foldedKey(twin) != RemoteMirror.foldedKey(name) {
                    apart.append("\(twin.unicodeScalars.map(\.value)) \(name.unicodeScalars.map(\.value))")
                }
            } else {
                held[UInt64(info.st_ino)] = name
            }
        }
        for value in UInt32(0x21)...0x1FFFF {
            guard let scalar = Unicode.Scalar(value), scalar != "/", !(0xAC00...0xD7A3).contains(value) else { continue }
            let properties = scalar.properties, name = String(Character(scalar))
            guard properties.generalCategory != .unassigned, properties.generalCategory != .privateUse,
                  properties.changesWhenCaseFolded || properties.changesWhenLowercased
                    || properties.changesWhenUppercased || properties.isDefaultIgnorableCodePoint
                    || Array(name.decomposedStringWithCanonicalMapping.unicodeScalars) != [scalar]
            else { continue }
            for spelling in [name, properties.lowercaseMapping, properties.uppercaseMapping,
                             properties.titlecaseMapping, name.folding(options: .caseInsensitive, locale: nil)] {
                put("a" + spelling + "z")
            }
        }
        #expect(tried.count > 4_000)
        #expect(apart.isEmpty)
    }

    // MARK: Files the mirror is behind on

    /// The helper counts a file as shipped once it has sent it. When this
    /// Mac left that ship out, the next listing says "unchanged" and the
    /// one after sends only what was appended, neither of which can land on
    /// a file the mirror never had.
    @Test("a ship the mirror left out is waited for, never grown over")
    func aSkippedShipIsNeverGrownOver() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let base = "/home/u/.codex/sessions/2026/08/01/"
        let path = base + "rollout-x.jsonl", twin = base + "rollout-X.jsonl"
        func apply(_ files: [RemoteFileRecord]) throws -> RemoteStateVouch.Index {
            let next = snapshot(files: files)
            try mirror.apply(next)
            return RemoteStateVouch.index(next, mirror: mirror)
        }
        let local = try #require(mirror.local(path))

        // Two names this Mac holds as one, so neither ship is taken.
        var index = try apply([
            file(path, size: 4, chunks: [(0, "one\n")]), file(twin, size: 4, chunks: [(0, "ONE\n")]),
        ])
        #expect(!exists(local))
        #expect(index.omitted.contains(path))

        // The twin goes, and the helper has nothing new to say about the
        // file it believes was taken: no empty file of its size is made.
        index = try apply([file(path, size: 4, reset: false, chunks: [])])
        #expect(!exists(local))
        #expect(index.omitted.contains(path) && !index.listed.contains(path))

        // Nor is what was appended written at its offset over a hole.
        index = try apply([file(path, size: 8, reset: false, chunks: [(4, "two\n")])])
        #expect(!exists(local))
        #expect(index.omitted.contains(path) && !index.listed.contains(path))

        // Shipped whole again, it lands, and grows as any file does.
        index = try apply([file(path, size: 12, chunks: [(0, "one\ntwo\nsix\n")])])
        #expect(try bytes(local) == Data("one\ntwo\nsix\n".utf8))
        #expect(index.listed.contains(path) && !index.omitted.contains(path))
        index = try apply([file(path, size: 16, reset: false, chunks: [(12, "ten\n")])])
        #expect(try bytes(local) == Data("one\ntwo\nsix\nten\n".utf8))
        #expect(index.listed.contains(path))
    }

    /// The same when the mirror does hold an earlier copy: it stays as it
    /// was, whatever its size, until a whole ship replaces it.
    @Test("an earlier copy is kept, unvouched, while the mirror is behind")
    func anEarlierCopyIsKeptWhileBehind() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.codex/sessions/rollout-a.jsonl"
        let twin = "/home/u/.codex/sessions/rollout-A.jsonl"
        try mirror.apply(snapshot(files: [file(path, size: 4, chunks: [(0, "one\n")])]))
        // Rewritten at the same size, and left out: size alone cannot tell
        // the copy held here from the one the helper shipped.
        try mirror.apply(snapshot(files: [
            file(path, size: 4, chunks: [(0, "new\n")]), file(twin, size: 4, chunks: [(0, "ONE\n")]),
        ]))
        for record in [file(path, size: 4, reset: false, chunks: []),
                       file(path, size: 8, reset: false, chunks: [(4, "two\n")])] {
            let next = snapshot(files: [record])
            try mirror.apply(next)
            #expect(try bytes(try #require(mirror.local(path))) == Data("one\n".utf8))
            #expect(RemoteStateVouch.index(next, mirror: mirror).omitted.contains(path))
        }
    }

    @Test("a growth chunk that does not start where the mirror's copy ends is left out")
    func growthOverAGapIsLeftOut() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let absent = "/home/u/.codex/sessions/absent.jsonl"
        let short = "/home/u/.codex/sessions/short.jsonl"
        try mirror.apply(snapshot(files: [file(short, size: 4, chunks: [(0, "one\n")])]))
        let next = snapshot(files: [
            file(absent, size: 8, reset: false, chunks: [(4, "two\n")]),
            file(short, size: 12, reset: false, chunks: [(8, "two\n")]),
        ])
        let warnings = try mirror.apply(next)
        #expect(!exists(try #require(mirror.local(absent))))
        #expect(try bytes(try #require(mirror.local(short))) == Data("one\n".utf8))
        #expect(RemoteStateVouch.index(next, mirror: mirror).omitted == [absent, short])
        #expect(warnings.count == 1 && warnings[0].contains("2 files in /home/u"))
    }

    /// The helper reads the homes and their files one after the other, so
    /// for one snapshot a home can be missing from the first and its files
    /// still be listed, unchanged. What the mirror held of it goes with it.
    @Test("a file swept with its home is waited for when the home comes back")
    func fileSweptWithItsHomeIsWaitedFor() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.codex/sessions/rollout-a.jsonl"
        let unchanged = file(path, size: 4, reset: false, chunks: [])
        try mirror.apply(snapshot(homes: ["/home/u", "/home/v"], files: [file(path, size: 4, chunks: [(0, "one\n")])]))
        try mirror.apply(snapshot(homes: ["/home/v"], files: [unchanged]))
        #expect(!exists(try #require(mirror.local("/home/u"))))
        let back = snapshot(homes: ["/home/u", "/home/v"], files: [unchanged])
        try mirror.apply(back)
        #expect(!exists(try #require(mirror.local(path))))
        #expect(RemoteStateVouch.index(back, mirror: mirror).omitted == [path])
    }

    /// A presence lock is only ever listed, never shipped, so leaving one
    /// listing out leaves nothing to wait for.
    @Test("a file that is only listed lands as soon as nothing stands in its way")
    func onlyListedFileIsNotWaitedFor() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let presence = "/home/u/.gemini/antigravity-cli/presence/"
        let lock = file(presence + "c.lock", size: 0, reset: false, chunks: [])
        try mirror.apply(snapshot(files: [lock, file(presence + "C.lock", size: 0, reset: false, chunks: [])]))
        #expect(!exists(try #require(mirror.local(lock.path))))
        try mirror.apply(snapshot(files: [lock]))
        #expect(exists(try #require(mirror.local(lock.path))))
    }

    @Test("what the mirror is behind on is only what the newest snapshot lists")
    func behindHoldsOnlyWhatIsListed() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        for poll in 0..<5 {
            let clash = (0..<10).flatMap { index in
                ["a", "A"].map { file("/home/u/.codex/\(poll)-\(index)-\($0)", size: 1, chunks: [(0, "x")]) }
            }
            try mirror.apply(snapshot(files: clash))
            #expect(mirror.behind == Set(clash.map(\.path)))
        }
        // The helper forgets a file it no longer lists, so it comes back
        // whole, and is taken.
        let back = "/home/u/.codex/0-0-a"
        try mirror.apply(snapshot(files: [file(back, size: 1, chunks: [(0, "x")])]))
        #expect(mirror.behind.isEmpty)
        #expect(try bytes(try #require(mirror.local(back))) == Data("x".utf8))
        // A new stream ships everything whole, so it starts with nothing.
        try mirror.apply(snapshot(files: [
            file(back, size: 1, chunks: [(0, "x")]), file("/home/u/.codex/0-0-A", size: 1, chunks: [(0, "x")]),
        ]))
        #expect(!mirror.behind.isEmpty)
        try mirror.reset()
        #expect(mirror.behind.isEmpty)
    }

    private func file(
        _ path: String, size: Int, mtime: Double, since: Double, chunks: [(Int, String)] = []
    ) -> RemoteFileRecord {
        var record = file(path, size: size, mtime: mtime, reset: false, chunks: chunks)
        record.since = since
        return record
    }

    /// The helper goes on from what it sent of a file before snapshots that
    /// left the file out. This mirror hears nothing of it meanwhile, so what
    /// it kept is looked at then: its size, and the time it was given.
    @Test("a file that comes back goes on from the copy that was kept, if that is the one", arguments: [
        1_792_000_000, 1_792_000_000.25, 1_791_999_999.999999, 1_600_000_000.1234567, 946_684_800,
    ])
    func aFileThatComesBackGoesOn(time: Double) throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let still = "/home/u/.codex/sessions/still.jsonl", grown = "/home/u/.codex/sessions/grown.jsonl"
        try mirror.apply(snapshot(files: [
            file(still, size: 4, mtime: time, chunks: [(0, "one\n")]), file(grown, size: 4, mtime: time, chunks: [(0, "one\n")]),
        ]))
        for left in ["/home/u", "/home/u/.codex"] {
            try mirror.apply(snapshot(files: [], omitted: [RemoteOmission(path: left, reason: "synthetic")]))
        }
        let back = snapshot(files: [
            file(still, size: 4, mtime: time, since: time),
            file(grown, size: 8, mtime: time + 5, since: time, chunks: [(4, "two\n")]),
        ])
        #expect(try mirror.apply(back).isEmpty)
        #expect(try bytes(try #require(mirror.local(still))) == Data("one\n".utf8))
        #expect(try bytes(try #require(mirror.local(grown))) == Data("one\ntwo\n".utf8))
        #expect(RemoteStateVouch.index(back, mirror: mirror).listed == [still, grown])
    }

    @Test("a file that comes back is waited for when its copy is another one or none")
    func aFileThatComesBackIsWaitedFor() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let base = "/home/u/.codex/sessions/", time = 1_792_000_000.0
        let gone = base + "gone.jsonl", old = base + "old.jsonl", short = base + "short.jsonl"
        try mirror.apply(snapshot(files: [old, short].map { file($0, size: 4, mtime: time, chunks: [(0, "one\n")]) }))
        try mirror.apply(snapshot(files: [], omitted: [RemoteOmission(path: "/home/u", reason: "synthetic")]))
        // Sent since, and never here: one new, one as long as before, and one
        // longer. All of it was left out by this Mac, say.
        let back = snapshot(files: [
            file(gone, size: 4, mtime: time, since: time),
            file(old, size: 4, mtime: time + 5, since: time + 5),
            file(short, size: 12, mtime: time + 9, since: time, chunks: [(8, "two\n")]),
        ])
        let warnings = try mirror.apply(back)
        #expect(warnings.count == 1 && warnings[0].contains("3 files in /home/u"))
        #expect(!exists(try #require(mirror.local(gone))))
        for path in [old, short] {
            #expect(try bytes(try #require(mirror.local(path))) == Data("one\n".utf8))
        }
        #expect(mirror.behind == [gone, old, short])
        #expect(RemoteStateVouch.index(back, mirror: mirror).listed.isEmpty)
        // As plainly as they are listed from then on, until they ship whole.
        let next = snapshot(files: [gone, old].map { file($0, size: 4, mtime: time + 5, reset: false, chunks: []) }
            + [file(short, size: 12, mtime: time + 9, reset: false, chunks: [])])
        try mirror.apply(next)
        #expect(mirror.behind == [gone, old, short])
        try mirror.apply(snapshot(files: [gone, old, short].map { file($0, size: 4, chunks: [(0, "new\n")]) }))
        #expect(mirror.behind.isEmpty)
        #expect(try bytes(try #require(mirror.local(gone))) == Data("new\n".utf8))
    }

    /// What a home has here counts against its share while it is left out,
    /// and its oldest files go when it has to give way.
    @Test("a file let go while its home was left out is waited for when it comes back")
    func aFileLetGoMeanwhileIsWaitedFor() throws {
        let mirror = mirror(RemoteMirror.Budget(allocatedBytes: 600 * 1024, entries: 1000))
        defer { try? mirror.reset() }
        let text = String(repeating: "x", count: 200 * 1024), times = [1_791_000_000.0, 1_792_000_000.0]
        let files = ["old", "new"].map { "/home/u/.codex/sessions/\($0).jsonl" }
        let other = "/home/v/.codex/sessions/v.jsonl"
        try mirror.apply(snapshot(homes: ["/home/u", "/home/v"], files: zip(files, times).map {
            file($0, size: text.utf8.count, mtime: $1, chunks: [(0, text)])
        }))
        try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v"], files: [file(other, size: text.utf8.count, chunks: [(0, text)])],
            omitted: [RemoteOmission(path: "/home/u", reason: "synthetic")]))
        #expect(files.map { exists(mirror.local($0)!) } == [false, true], "the test's budget no longer makes one go")
        let back = snapshot(homes: ["/home/u", "/home/v"], files: zip(files, times).map {
            file($0, size: text.utf8.count, mtime: $1, since: $1)
        } + [file(other, size: text.utf8.count, reset: false, chunks: [])])
        try mirror.apply(back)
        #expect(!exists(try #require(mirror.local(files[0]))))
        let index = RemoteStateVouch.index(back, mirror: mirror)
        #expect(index.omitted == [files[0]] && index.listed == [files[1], other])
    }

    /// A cache cleaner can empty Caches while the app runs. No growth or
    /// "unchanged" listing on the stream can bring the files back, so it
    /// must end, as for a full disk, and not be read as homes gone quiet.
    @Test("a mirror deleted while its stream runs fails the snapshot, so the stream starts over")
    func aDeletedMirrorEndsTheStream() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.kimi-code/session_index.jsonl"
        try mirror.apply(snapshot(files: [file(path, size: 3, chunks: [(0, "{}\n")])]))
        try FileManager.default.removeItem(at: mirror.root)
        let unchanged = snapshot(files: [file(path, size: 3, reset: false, chunks: [])])
        #expect(throws: RemoteMirrorError.self) { try mirror.apply(unchanged) }
        try mirror.reset()
        try mirror.apply(snapshot(files: [file(path, size: 3, chunks: [(0, "{}\n")])]))
        #expect(try bytes(try #require(mirror.local(path))) == Data("{}\n".utf8))
    }

    // MARK: What writing a snapshot may cost

    private static let megabyte = 1024 * 1024

    @Test("a record laid out as no helper ships one is an omission, and nothing is written")
    func unshippedChunkLayoutIsOmitted() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let spread = "/home/u/.codex/sessions/spread.jsonl"
        // Many one-byte chunks across a multi-gigabyte file. The gaps are
        // just past where APFS stops zero-filling, so a build that wrote
        // this record would cost the test no disk; the layout alone is
        // what makes it an omission.
        let stride = 17 * Self.megabyte
        let spreadRecord = file(spread, size: 240 * stride + 1, chunks: (0..<240).map { ($0 * stride, "x") })
        let unanchored = "/home/u/.codex/sessions/unanchored.jsonl"
        let unanchoredRecord = file(unanchored, size: 20, chunks: [(1, "a"), (10, "b")])
        let three = "/home/u/.codex/sessions/three.jsonl"
        let threeRecord = file(three, size: 20, chunks: [(0, "a"), (5, "b"), (10, "c")])
        let warnings = try mirror.apply(snapshot(files: [spreadRecord, unanchoredRecord, threeRecord]))
        for (path, record) in [(spread, spreadRecord), (unanchored, unanchoredRecord), (three, threeRecord)] {
            #expect(!exists(try #require(mirror.local(path))), "\(path) was written")
            #expect(warnings.contains { $0.contains(path) })
            #expect(RemoteMirror.keepsOldCopy(of: record))
            #expect(mirror.betweenSnapshots { $0.omitted.contains(path) && !$0.listed.contains(path) })
        }
        // What the helper does ship still lands: a head and a far tail, or
        // one chunk anywhere.
        let headTail = "/home/u/.codex/sessions/head-tail.jsonl"
        let tailOnly = "/home/u/.claude/projects/p/tail.jsonl"
        try mirror.apply(snapshot(files: [
            file(headTail, size: 40 * Self.megabyte, chunks: [(40 * Self.megabyte - 1, "t"), (0, "h")]),
            file(tailOnly, size: 3 * Self.megabyte, chunks: [(3 * Self.megabyte - 1, "t")]),
        ]))
        #expect(exists(try #require(mirror.local(headTail))))
        #expect(exists(try #require(mirror.local(tailOnly))))
    }

    /// A file that shrinks between the helper's look at it and its read is
    /// shipped with fewer bytes than its size. The rest would be zeros
    /// here, under a size that says they were read.
    @Test("a record whose bytes stop short of its size is an omission until the file ships whole")
    func aShortRecordIsLeftOut() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let grown = "/home/u/.grok/sessions/c/s/events.jsonl", fresh = "/home/u/.codex/sessions/r.jsonl"
        try mirror.apply(snapshot(files: [file(grown, size: 4, chunks: [(0, "one\n")])]))
        let short = snapshot(files: [
            file(grown, size: 12, reset: false, chunks: [(4, "two\n")]),
            file(fresh, size: 200_000, chunks: [(0, "head\n"), (100_000, "\ntail\n")]),
        ])
        let warnings = try mirror.apply(short)
        #expect(warnings.count == 2 && warnings.allSatisfy { $0.contains("short of") })
        #expect(try bytes(try #require(mirror.local(grown))) == Data("one\n".utf8))
        #expect(!exists(try #require(mirror.local(fresh))))
        #expect(RemoteStateVouch.index(short, mirror: mirror).omitted == [grown, fresh])
        #expect(mirror.betweenSnapshots { $0.omitted } == [grown, fresh])
        // The helper sees it is not the file it shipped, and starts over.
        let whole = snapshot(files: [
            file(grown, size: 8, chunks: [(0, "one\ntwo\n")]), file(fresh, size: 0, chunks: [(0, "")]),
        ])
        #expect(try mirror.apply(whole).isEmpty)
        #expect(try bytes(try #require(mirror.local(grown))) == Data("one\ntwo\n".utf8))
        #expect(RemoteStateVouch.index(whole, mirror: mirror).listed == [grown, fresh])
    }

    @Test("a file whose gap the file system would zero-fill past the budget is left out before writing")
    func gapFillPastTheBudgetIsLeftOut() throws {
        let budget = RemoteMirror.Budget(allocatedBytes: 4 * Self.megabyte, entries: 1000)
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)"),
            budget: budget)
        defer { try? mirror.reset() }
        // Each a head and a tail, 3 MB apart: punched once written, so
        // the mirror would end up nearly empty, but filled first.
        let paths = (0..<2).map { "/home/u/.codex/sessions/gap-\($0).jsonl" }
        let records = paths.map { file($0, size: 3 * Self.megabyte + 1, chunks: [(0, "h"), (3 * Self.megabyte, "t")]) }
        let one = snapshot(files: records)
        #expect(try mirror.apply(one).count == 1)
        #expect(exists(try #require(mirror.local(paths[0]))))
        #expect(!exists(try #require(mirror.local(paths[1]))))
        let index = RemoteStateVouch.index(one, mirror: mirror)
        #expect(index.listed == [paths[0]] && index.omitted == [paths[1]])
        // A gap is only filled as its file is written, so the next snapshot
        // has the whole of it again.
        let third = "/home/u/.codex/sessions/gap-2.jsonl"
        try mirror.apply(snapshot(files: records.prefix(1).map {
            file($0.path, size: $0.size, reset: false, chunks: [])
        } + [file(third, size: 3 * Self.megabyte + 1, chunks: [(0, "h"), (3 * Self.megabyte, "t")])]))
        #expect(exists(try #require(mirror.local(third))))
    }

    @Test("on a volume that cannot punch holes, writing stops once the mirror passes its budget")
    func unpunchedWritesStopAtTheBudget() throws {
        let budget = RemoteMirror.Budget(allocatedBytes: 10 * Self.megabyte, entries: 1000)
        let mirror = RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)"),
            budget: budget, punchesHoles: false)
        defer { try? mirror.reset() }
        let held = "/home/u/.local/share/opencode/opencode.db"
        let whole = Data(repeating: 1, count: 5 * Self.megabyte)
        try mirror.apply(snapshot(files: [RemoteFileRecord(
            path: held, size: whole.count, mtime: 1_792_000_000, created: nil, reset: true,
            chunks: [RemoteChunk(offset: 0, data: whole)])]))
        // Four files whose 2 MB gaps fill, 8 MB in all: inside the budget
        // as an estimate of fill alone, past it on top of what is held.
        let paths = (0..<4).map { "/home/u/.codex/sessions/gap-\($0).jsonl" }
        let records = paths.map { file($0, size: 2 * Self.megabyte + 1, chunks: [(0, "h"), (2 * Self.megabyte, "t")]) }
        let unchanged = file(held, size: whole.count, reset: false, chunks: [])
        let other = "/home/v/.kimi-code/session_index.jsonl"
        let warnings = try mirror.apply(snapshot(
            homes: ["/home/u", "/home/v"],
            files: [unchanged] + records + [file(other, size: 3, chunks: [(0, "{}\n")])]))
        #expect(warnings.count == 1 && warnings[0].contains("left out 2 records of /home/u"))
        #expect(!exists(try #require(mirror.local(paths[3]))), "kept writing past the budget")
        #expect(mirror.usage().bytes <= budget.allocatedBytes)
        #expect(mirror.behind == Set(paths[2...]))
        #expect(try bytes(try #require(mirror.local(other))) == Data("{}\n".utf8))
        // Known now not to punch, the volume is charged for a gap up front,
        // and what the home has already is not touched for it.
        try mirror.apply(snapshot(homes: ["/home/u", "/home/v"], files: [
            unchanged, file(paths[0], size: records[0].size, reset: false, chunks: []),
            file(paths[1], size: records[1].size, reset: false, chunks: []), records[2],
        ]))
        #expect(try bytes(try #require(mirror.local(held))) == whole)
        #expect(exists(try #require(mirror.local(paths[1]))) && mirror.behind == [paths[2]])
    }

    // MARK: What one home may cost the others

    private func mirror(_ budget: RemoteMirror.Budget) -> RemoteMirror {
        RemoteMirror(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)"),
            budget: budget)
    }

    /// A head and a tail with a gap between them, which the budget charges
    /// in full. Just past where APFS stops zero-filling, so writing it
    /// costs this Mac no disk.
    private func gapped(_ path: String) -> RemoteFileRecord {
        file(path, size: 17 * Self.megabyte + 2, chunks: [(0, "h\n"), (17 * Self.megabyte, "t\n")])
    }

    /// An ordinary account can make hundreds of sparse transcripts, each a
    /// few kilobytes of its own disk and a gap of 16 MB here. They cost it
    /// its own share, and no other account notices.
    @Test("one home's gaps leave out only its own files, and the stream goes on")
    func oneHomesGapsCostOnlyThatHome() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let homes = ["/home/a", "/home/v"], other = "/home/v/.codex/sessions/rollout-v.jsonl"
        let sparse = (0..<300).map { "/home/a/.claude/projects/p/\($0).jsonl" }
        let one = snapshot(homes: homes, files: sparse.map(gapped) + [file(other, size: 4, chunks: [(0, "one\n")])])
        let warnings = try mirror.apply(one)
        #expect(warnings.count == 1 && warnings[0].contains("/home/a"))
        #expect(try bytes(try #require(mirror.local(other))) == Data("one\n".utf8))

        let index = RemoteStateVouch.index(one, mirror: mirror)
        #expect(index.listed.contains(other))
        let fits = RemoteMirror.Budget.standard.homeBytes / RemoteMirror.zeroFillReach
        #expect(index.listed.intersection(sparse) == Set(sparse.prefix(fits)))
        #expect(index.omitted == Set(sparse.dropFirst(fits)))
        for (place, path) in sparse.enumerated() {
            #expect(exists(try #require(mirror.local(path))) == (place < fits))
        }

        // The next growth chunk on the same stream still applies, and a file
        // left out is not made from an "unchanged" listing or from growth.
        let two = snapshot(homes: homes, files: sparse.enumerated().map { place, path in
            let size = 17 * Self.megabyte + 2
            return place % 2 == 0 ? file(path, size: size, reset: false, chunks: [])
                : file(path, size: size + 2, reset: false, chunks: [(size, "g\n")])
        } + [file(other, size: 8, reset: false, chunks: [(4, "two\n")])])
        try mirror.apply(two)
        #expect(try bytes(try #require(mirror.local(other))) == Data("one\ntwo\n".utf8))
        #expect(!sparse.dropFirst(fits).contains { exists(mirror.local($0)!) })
        #expect(RemoteStateVouch.index(two, mirror: mirror).omitted == Set(sparse.dropFirst(fits)))
        // Shipped whole again, now that there is room, one lands.
        let late = try #require(sparse.last)
        try mirror.apply(snapshot(homes: homes, files: [gapped(late), file(other, size: 8, reset: false, chunks: [])]))
        #expect(exists(try #require(mirror.local(late))))
        #expect(mirror.behind.isEmpty)
    }

    /// A session's transcript grows by a little every poll. APFS gave each
    /// such append an extent of 64 KB or more of its own, kept once the
    /// file's times were set, so 82 KB of one took a megabyte in a minute
    /// or two, and a home reached its share on nothing it had written.
    @Test("a file that grows by a little takes only the blocks it needs")
    func growthTakesOnlyItsBlocks() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.claude/projects/p/s.jsonl"
        let head = "h\n", tail = "\n" + String(repeating: "t", count: 65_000) + "\n", far = 3 * Self.megabyte + 77
        var size = far + tail.utf8.count, grown = ""
        try mirror.apply(snapshot(files: [file(path, size: size, chunks: [(0, head), (far, tail)])]))
        let local = try #require(mirror.local(path))
        for poll in 0..<12 {
            let line = "\(poll)" + String(repeating: "g", count: 700) + "\n"
            try mirror.apply(snapshot(files: [
                file(path, size: size + line.utf8.count, reset: false, chunks: [(size, line)])
            ]))
            size += line.utf8.count
            grown += line
        }
        let data = try bytes(local)
        #expect(data.count == size && data.suffix(tail.utf8.count + grown.utf8.count) == Data((tail + grown).utf8))
        #expect(data.prefix(2) == Data(head.utf8) && data[2..<far].allSatisfy { $0 == 0 })
        // The head's block, and the tail's and what it grew by.
        let needed = 4096 * (1 + (tail.utf8.count + grown.utf8.count) / 4096 + 2)
        #expect(try allocated(local) <= needed)
    }

    /// A reader learns from the size how much of a file is there, so the
    /// size moves only with the bytes. Holds for every look or it is broken,
    /// so nothing here depends on when the reader gets its turn.
    @Test("a file is never seen longer than the bytes written to it")
    func sizeNeverRunsAheadOfTheBytes() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let path = "/home/u/.grok/sessions/c/s/events.jsonl", line = String(repeating: "x", count: 199) + "\n"
        try mirror.apply(snapshot(files: [file(path, size: 200, chunks: [(0, line)])]))
        let descriptor = open(try #require(mirror.local(path)).path, O_RDONLY)
        defer { close(descriptor) }
        let looking = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        let empty = Mutex(0)
        Thread.detachNewThread {
            var info = stat(), last = [UInt8](repeating: 0, count: 200)
            repeat {
                fstat(descriptor, &info)
                if pread(descriptor, &last, 200, info.st_size - 200) != 200 || last.contains(0) { empty.withLock { $0 += 1 } }
                looking.signal()
            } while done.wait(timeout: .now()) == .timedOut
            ended.signal()
        }
        looking.wait()
        for poll in 1...400 {
            try mirror.apply(snapshot(files: [
                file(path, size: 200 * (poll + 1), reset: false, chunks: [(200 * poll, line)])
            ]))
        }
        done.signal()
        ended.wait()
        #expect(empty.withLock { $0 } == 0)
    }

    /// Extending the file to give it the room is what showed a size whose
    /// bytes read as zeros until the write that followed.
    @Test("the room a file grows into is set aside without the file getting longer")
    func roomIsReservedUnseen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reserve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: UInt8(ascii: "x"), count: 5000).write(to: url)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        #expect(try allocated(url) == 2 * 4096)

        RemoteMirror.reserve(handle, from: 5000, to: 105_000)
        #expect(try handle.seekToEnd() == 5000, "the size moved before the bytes")
        #expect(try allocated(url) == 26 * 4096)

        // Many small growths fit the block the file already ends in, and
        // each is given nothing: a block apiece would add up to far more
        // than a session ever writes.
        try handle.truncate(atOffset: 5000)
        let held = try allocated(url)
        for end in stride(from: UInt64(5000), to: 8000, by: 200) {
            RemoteMirror.reserve(handle, from: end, to: end + 200)
        }
        #expect(try allocated(url) == held && handle.seekToEnd() == 5000)
    }

    @Test("a home past its share of bytes leaves out only its own files")
    func oneHomesBytesCostOnlyThatHome() throws {
        let mirror = mirror(.init(
            allocatedBytes: 4 * Self.megabyte, entries: 1000, homeBytes: 1 * Self.megabyte, homeEntries: 1000))
        defer { try? mirror.reset() }
        func big(_ path: String) -> RemoteFileRecord {
            let data = Data(repeating: UInt8(ascii: "x"), count: 300 * 1024)
            return RemoteFileRecord(path: path, size: data.count, mtime: 1_792_000_000, created: nil, reset: true,
                                    chunks: [RemoteChunk(offset: 0, data: data)])
        }
        let greedy = (0..<8).map { "/home/a/.claude/sessions/\($0).json" }
        let others = ["/home/b", "/home/c"].flatMap { home in (0..<2).map { "\(home)/.claude/sessions/\($0).json" } }
        let one = snapshot(homes: ["/home/a", "/home/b", "/home/c"], files: (greedy + others).map(big))
        #expect(try mirror.apply(one).count == 1)
        let index = RemoteStateVouch.index(one, mirror: mirror)
        #expect(index.listed == Set(greedy.prefix(3) + others))
        // Rewriting a file it has costs a home only what the file grows by.
        #expect(try mirror.apply(snapshot(
            homes: ["/home/a", "/home/b", "/home/c"], files: (greedy.prefix(3) + others).map(big))).isEmpty)
        #expect(mirror.behind.isEmpty)
    }

    /// The bug this replaced counted what the mirror held and what the
    /// snapshot listed as if they were different things, so a home at half
    /// its share was over it on the second poll.
    @Test("entries the mirror already has are not counted again")
    func heldEntriesAreNotCountedTwice() throws {
        let mirror = mirror(.init(allocatedBytes: 64 * Self.megabyte, entries: 400, homeBytes: 64 * Self.megabyte, homeEntries: 100))
        defer { try? mirror.reset() }
        let homes = (0..<4).map { "/home/h\($0)" }
        let files = homes.flatMap { home in (0..<60).map { "\(home)/.claude/projects/p\($0 % 30)/\($0).jsonl" } }
        let dirs = homes.flatMap { home in
            [home + "/.claude", home + "/.claude/projects"] + (0..<30).map { "\(home)/.claude/projects/p\($0)" }
        }.map { RemoteDirRecord(path: $0, mtime: 1_792_000_000, created: nil) }
        #expect(try mirror.apply(snapshot(homes: homes, files: files.map { file($0, size: 1, chunks: [(0, "x")]) }, dirs: dirs)).isEmpty)
        for poll in 1..<4 {
            let next = snapshot(homes: homes, files: files.map {
                file($0, size: 1 + poll, reset: false, chunks: [(poll, "x")])
            }, dirs: dirs)
            #expect(try mirror.apply(next).isEmpty)
            #expect(RemoteStateVouch.index(next, mirror: mirror).listed.count == files.count)
        }
        // One of them past its share is the only one told so.
        let extra = (0..<20).map { file("/home/h2/.claude/projects/p0/extra-\($0).jsonl", size: 1, chunks: [(0, "x")]) }
        let warnings = try mirror.apply(snapshot(
            homes: homes, files: files.map { file($0, size: 4, reset: false, chunks: []) } + extra, dirs: dirs))
        #expect(warnings.count == 1 && warnings[0].contains("/home/h2") && warnings[0].contains("13 "))
    }

    /// Directories a file needs that no record lists are entries too, and
    /// the home that needs them pays.
    @Test("directories nobody listed count against the home whose file needs them")
    func unlistedDirectoriesAreCounted() throws {
        let mirror = mirror(.init(allocatedBytes: 64 * Self.megabyte, entries: 1000, homeBytes: 64 * Self.megabyte, homeEntries: 40))
        defer { try? mirror.reset() }
        let deep = (0..<20).map { index in
            file("/home/a/.codex/sessions/\(index)" + String(repeating: "/d", count: 9) + "/rollout.jsonl", size: 1, chunks: [(0, "x")])
        }
        #expect(try mirror.apply(snapshot(homes: ["/home/a"], files: deep)).count == 1)
        #expect(mirror.usage().entries <= 40)
        #expect(mirror.behind.count == 17)
    }

    /// Whatever one snapshot lists, the whole mirror stays inside its
    /// total. The homes using the most give way, to one level, and a small
    /// one never does, in the snapshot that passes it or any later one.
    @Test("past the total, the homes using the most give way and the rest are untouched")
    func largestHomesGiveWayPastTheTotal() throws {
        let budget = RemoteMirror.Budget(
            allocatedBytes: 3 * Self.megabyte, entries: 1000, homeBytes: 2 * Self.megabyte, homeEntries: 1000)
        let mirror = mirror(budget)
        defer { try? mirror.reset() }
        func big(_ path: String, _ place: Int) -> RemoteFileRecord {
            let data = Data(repeating: UInt8(ascii: "x"), count: 100 * 1024)
            return RemoteFileRecord(
                path: path, size: data.count, mtime: 1_792_000_000 + Double(place), created: nil, reset: true,
                chunks: [RemoteChunk(offset: 0, data: data)])
        }
        func files(_ home: String, _ count: Int) -> [RemoteFileRecord] {
            (0..<count).map { big("\(home)/.claude/sessions/\($0).json", $0) }
        }
        func same(_ records: [RemoteFileRecord]) -> [RemoteFileRecord] {
            records.map { RemoteFileRecord(path: $0.path, size: $0.size, mtime: $0.mtime, created: nil, reset: false, chunks: []) }
        }
        let a = files("/home/a", 18), b = files("/home/b", 18), c = files("/home/c", 4), d = files("/home/d", 6)
        // Two homes inside their own shares fill the mirror between them.
        let one = snapshot(homes: ["/home/a", "/home/b", "/home/c"], files: a + b + c)
        #expect(try mirror.apply(one).count == 2)
        #expect(mirror.usage().bytes <= budget.allocatedBytes)
        var listed = RemoteStateVouch.index(one, mirror: mirror).listed
        #expect(Set(c.map(\.path)).isSubset(of: listed))
        let kept = listed.count
        #expect(kept >= 26)
        #expect(listed.filter { $0.hasPrefix("/home/a/") }.count == listed.filter { $0.hasPrefix("/home/b/") }.count)

        // A home that comes later finds it full, and still gets its place:
        // the two using the most lose their oldest files to it.
        let two = snapshot(homes: ["/home/a", "/home/b", "/home/c", "/home/d"], files: same(a) + same(b) + same(c) + d)
        let warnings = try mirror.apply(two)
        #expect(!warnings.isEmpty && warnings.allSatisfy { $0.contains("/home/a") || $0.contains("/home/b") })
        #expect(mirror.usage().bytes <= budget.allocatedBytes)
        listed = RemoteStateVouch.index(two, mirror: mirror).listed
        #expect(Set((c + d).map(\.path)).isSubset(of: listed))
        for record in c + d {
            #expect(try bytes(try #require(mirror.local(record.path))).count == record.size)
        }
        for home in [a, b] {
            let left = home.filter { listed.contains($0.path) }
            // Nothing it lost is made again as a file of zeros, and what it
            // keeps is the newest of what it had.
            #expect(left.count >= 8 && left.count < 13)
            #expect(home.filter { exists(mirror.local($0.path)!) }.map(\.path) == left.map(\.path))
            #expect(!left.contains { $0.path == home[0].path })
        }
        // And it settles: the same snapshot again changes nothing.
        let before = mirror.usage()
        try mirror.apply(snapshot(homes: ["/home/a", "/home/b", "/home/c", "/home/d"], files: same(a + b + c + d)))
        #expect(mirror.usage() == before)
        #expect(RemoteStateVouch.index(two, mirror: mirror).listed == listed)
    }

    /// A home under the level is not planned again when others are cut to
    /// it. Held to the level like them, it could be refused the file that
    /// it took first, and take more in its place than the level was worked
    /// out from, and the mirror passed its total.
    @Test("a home that does not have to give way takes what it would have alone")
    func homeUnderTheLevelIsNotPlannedAgain() throws {
        let unit = 16 * 1024
        let budget = RemoteMirror.Budget(
            allocatedBytes: 495 * unit, entries: 1000, homeBytes: 300 * unit, homeEntries: 1000)
        let mirror = mirror(budget)
        defer { try? mirror.reset() }
        func whole(_ home: String, _ name: String, _ units: Int) -> RemoteFileRecord {
            let data = Data(repeating: UInt8(ascii: "x"), count: units * unit)
            return RemoteFileRecord(
                path: "\(home)/.claude/sessions/\(name).json", size: data.count, mtime: 1_792_000_000,
                created: nil, reset: true, chunks: [RemoteChunk(offset: 0, data: data)])
        }
        let homes = ["/home/a", "/home/b"]
        try mirror.apply(snapshot(homes: homes, files: [whole("/home/b", "2", 100)]))
        // b takes its first file, rewrites the one it has far smaller, and
        // has no room for the other two. a is over what is left for it.
        let next = snapshot(homes: homes, files: [
            whole("/home/a", "1", 290), whole("/home/a", "2", 255),
            whole("/home/b", "1", 192), whole("/home/b", "2", 40), whole("/home/b", "3", 100), whole("/home/b", "4", 113),
        ])
        try mirror.apply(next)
        #expect(mirror.usage().bytes <= budget.allocatedBytes)
        #expect(RemoteStateVouch.index(next, mirror: mirror).listed == [
            "/home/a/.claude/sessions/2.json", "/home/b/.claude/sessions/1.json", "/home/b/.claude/sessions/2.json",
        ])
    }

    @Test("a level lets everyone under it keep what they want")
    func levelCutsOnlyTheLargest() {
        #expect(RemoteMirror.level([], within: 0) == .max)
        #expect(RemoteMirror.level([1, 2, 3], within: 6) == .max)
        #expect(RemoteMirror.level([1, 2, 3], within: 5) == 2)
        #expect(RemoteMirror.level([100, 1, 100, 1], within: 52) == 25)
        #expect(RemoteMirror.level([10, 10, 10], within: 0) == 0)
        #expect(RemoteMirror.level([5], within: -3) == 0)
        for wants in [[7, 7, 7, 9, 40], [1, 1, 1], [0, 0, 90], [33, 34, 35]] {
            for total in 0..<120 {
                let level = RemoteMirror.level(wants, within: total)
                #expect(wants.reduce(0) { $0 + min($1, level) } <= total)
            }
        }
    }

    /// The bundled helper bounds what it ships (swarmbar-helper.py: per
    /// home and in all, 20 and 48 MB of chunks, 4,096 files a home, 16,384
    /// and 131,072 records, 512 and 1,536 MB of gaps as this file counts
    /// them). A file it holds back ships later, and one left out here does
    /// not, so nothing it can send may be over a share here.
    @Test("the most the bundled helper can put in one snapshot is taken whole, twice over")
    func helperWorstCaseIsAccepted() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let homes = (0..<3).map { "/home/h\($0)" }
        let weights = [20, 20, 8]
        var files: [RemoteFileRecord] = [], dirs: [RemoteDirRecord] = []
        for (home, megabytes) in zip(homes, weights) {
            // 512 MB of gaps: 32 files, each charged the most one can be.
            files += (0..<32).map { gapped("\(home)/.claude/projects/p/gap-\($0).jsonl") }
            // The home's bytes, in whole files.
            for part in 0..<4 {
                let data = Data(repeating: 1, count: megabytes * Self.megabyte / 4 - 4096)
                files.append(RemoteFileRecord(
                    path: "\(home)/.claude/sessions/\(part).json", size: data.count, mtime: 1_792_000_000,
                    created: nil, reset: true, chunks: [RemoteChunk(offset: 0, data: data)]))
            }
        }
        // And small files and directories beside them. As many as a home may
        // list is thousands, and only arithmetic: the next test.
        let busy = homes[2], costly = files
        let small = (0..<300).map {
            file("\(busy)/.codex/sessions/\($0).jsonl", size: 4, chunks: [(0, "h\n"), (2, "t\n")])
        }
        files += small
        dirs += (0..<300).map {
            RemoteDirRecord(path: "\(busy)/.grok/sessions/c/s/subagents/\($0)", mtime: 1_792_000_000, created: nil)
        }
        let one = snapshot(homes: homes, files: files, dirs: dirs)
        #expect(try mirror.apply(one).isEmpty)
        #expect(mirror.behind.isEmpty)
        // Files rewritten in place are shipped whole again, gaps and all,
        // beside everything the mirror has already.
        let two = snapshot(homes: homes, files: costly + small.map {
            file($0.path, size: $0.size, reset: false, chunks: [])
        }, dirs: dirs)
        #expect(try mirror.apply(two).isEmpty)
        #expect(mirror.behind.isEmpty)
        #expect(RemoteStateVouch.index(two, mirror: mirror).listed.count == files.count)
    }

    /// The rest of the helper's worst case, a home at its limit of records
    /// and a snapshot of eight such, against what a record can cost.
    @Test("the standard budget holds as many records as a snapshot can list")
    func standardBudgetFitsEverySnapshotsRecords() {
        let budget = RemoteMirror.Budget.standard
        #expect(budget.homeEntries >= 16_384)
        #expect(budget.entries >= 131_072 && budget.entries >= RemoteSnapshot.Limits.standard.records)
        #expect(budget.homeBytes >= 512 * Self.megabyte && budget.allocatedBytes >= 1536 * Self.megabyte)
        // At most three blocks a record: a file of a head and a tail is
        // three records and five blocks, one of a single chunk two and
        // three, and a directory one of each.
        #expect(budget.homeBytes >= 16_384 * 3 * 4096 + 20 * Self.megabyte)
        #expect(budget.allocatedBytes >= 131_072 * 3 * 4096 + 48 * Self.megabyte)
    }

    // MARK: What the newest snapshot read

    /// A host says at most once, if its helper is ours, that it left a home
    /// out. One that says so as often as it likes, after leaving out as many
    /// folders in it, had the two multiplied: two replies of a few megabytes
    /// made gigabytes of paths. Nor may they add up from poll to poll.
    @Test("what was left out of a home is told once, however often and of however much the host says it")
    func whatWasLeftOutIsToldOnce() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let count = 700, kept = file("/home/u/.claude/projects/p/s.jsonl", size: 3, chunks: [(0, "{}\n")])
        func leavingOut(_ paths: [String]) throws -> [String] {
            let next = snapshot(files: [kept], omitted: paths.map { RemoteOmission(path: $0, reason: "synthetic") })
            try mirror.apply(next)
            return mirror.unseen(by: next)["/home/u"] ?? []
        }
        #expect(try leavingOut([]).isEmpty)
        let homes = (0..<count).map { ["/home/u", "/home/u/", "/home//u"][$0 % 3] }
        for poll in 0..<4 {
            let folders = (0..<count).flatMap { ["/home/u/.x\(poll)-\($0)", "/home/u/.claude-\(poll)-\($0)/projects"] }
            #expect(try leavingOut(folders + ["/home/u/.codex/sessions"]).count == count + 1, "poll \(poll)")
            // The parts of it that were not shown, by the tools that keep
            // their state there, and nothing for what is nobody's.
            #expect(try leavingOut(homes).sorted() == ["/home/u/.claude", "/home/u/.codex"], "poll \(poll)")
        }
    }

    /// An answer waits for its turn at the mirror and keeps the next poll
    /// waiting for its own, and what it asks first is which files were read.
    /// Telling that goes through every name every home lists, so it was the
    /// other homes that decided what each press cost.
    @Test("what a snapshot read is worked out once, however many answers ask")
    func whatASnapshotReadIsWorkedOutOnce() throws {
        let mirror = makeMirror()
        defer { try? mirror.reset() }
        let accents = String(repeating: "\u{E9}", count: 60)
        let paths = (0..<200).map { "/home/u/.codex/sessions/\(accents)\($0 % 7)/\(accents)\($0).jsonl" }
        let first = snapshot(files: paths.map { file($0, size: 3, chunks: [(0, "{}\n")]) })
        try mirror.apply(first)
        let next = snapshot(
            files: paths.dropFirst().map { file($0, size: 3, reset: false, chunks: []) },
            omitted: [RemoteOmission(path: paths[0], reason: "synthetic")])
        try mirror.apply(next)

        var worked = RemoteStateVouch.Index(listed: [], omitted: []), told = worked, passed = worked
        let once = processorSeconds { worked = RemoteStateVouch.index(next, mirror: mirror) }
        let presses = processorSeconds { for _ in 0..<40 { told = mirror.betweenSnapshots { $0 } } }
        #expect(presses < once, "forty took \(presses) s, and working it out \(once) s")
        // The pass that draws the rows is told the same, at no more cost.
        let passes = processorSeconds { for _ in 0..<40 { passed = mirror.index(of: next) } }
        #expect(passes < once, "forty took \(passes) s, and working it out \(once) s")
        #expect(worked.listed.count == paths.count - 1 && worked.omitted == [paths[0]])
        for read in [told, passed] {
            #expect(read.listed == worked.listed && read.omitted == worked.omitted)
        }

        // Of any other snapshot it says what that one says, though it be the
        // same but for a word.
        let other = snapshot(files: next.files, omitted: [])
        #expect(mirror.index(of: other).omitted.isEmpty)
        #expect(mirror.betweenSnapshots { $0 }.omitted == [paths[0]])
        // And of none once there is none, or once one was not written whole.
        try mirror.reset()
        #expect(mirror.betweenSnapshots { $0.listed.isEmpty && $0.omitted.isEmpty })
        #expect(mirror.index(of: next).listed.count == paths.count - 1)
        try mirror.apply(first)
        #expect(mirror.betweenSnapshots { $0 }.listed.count == paths.count)
        try FileManager.default.removeItem(at: mirror.root)
        #expect(throws: (any Error).self) { try mirror.apply(next) }
        #expect(mirror.betweenSnapshots { $0.listed.isEmpty && $0.omitted.isEmpty })
    }
}
