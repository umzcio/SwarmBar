import Foundation
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// What one account on a host can do to the others, seen from the monitor
/// rather than from the mirror: whether the host stays reachable, on the
/// helper it started with, and everybody else's rows stay current.
@MainActor
@Suite("Remote home shares, through the monitor")
struct RemoteHomeShareTests {
    /// A stand-in helper with two homes. /home/a holds 300 transcripts of a
    /// line at each end and a hole between, a few kilobytes of its own disk
    /// each. /home/v holds one ordinary transcript, which grows by a line
    /// on the second poll. It adds a line to `starts` each time it is run.
    private func helper(in base: URL, transcript: String, more: String) throws -> HelperLaunch {
        let digest = try #require(HelperInstaller.bundledDigest)
        try Data(transcript.utf8).write(to: base.appendingPathComponent("transcript"))
        try Data(more.utf8).write(to: base.appendingPathComponent("more"))
        let source = """
        import base64, json, os, sys, time
        here = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(here, "starts"), "a") as handle:
            handle.write("started\\n")
        text = open(os.path.join(here, "transcript"), "rb").read()
        more = open(os.path.join(here, "more"), "rb").read()
        stream, gap, polls = os.urandom(8).hex(), 17 * 1024 * 1024, 0

        def record(path, size, reset, *chunks):
            return {"path": path, "size": size, "mtime": time.time(), "created": None, "reset": reset,
                    "chunks": [[offset, base64.b64encode(data).decode()] for offset, data in chunks]}

        for line in sys.stdin:
            request = json.loads(line)
            reply = {"ok": True, "protocol": 3, "stream": stream}
            if request["cmd"] == "ping":
                reply["sha256"] = "\(digest)"
            elif request["cmd"] == "snapshot":
                polls += 1
                sparse = [(0, b"h\\n"), (gap, b"t\\n")] if polls == 1 else []
                files = [record("/home/a/.claude/projects/p/%d.jsonl" % index, gap + 2, polls == 1, *sparse)
                         for index in range(300)]
                size = len(text) if polls == 1 else len(text) + len(more)
                grown = {1: [(0, text)], 2: [(len(text), more)]}.get(polls, [])
                files.append(record("\(Self.transcript)", size, polls == 1, *grown))
                reply.update({"hostname": "devbox", "system": "Linux", "now": time.time(), "files": files,
                              "homes": [{"path": "/home/a", "user": "a"}, {"path": "/home/v", "user": "v"}],
                              "dirs": [], "omitted": [], "warnings": [], "processes": [],
                              "processes_failed": False})
            else:
                reply = {"ok": False, "error": "unknown command"}
            reply["id"] = request["id"]
            print(json.dumps(reply), flush=True)
        """
        let script = base.appendingPathComponent("helper.py")
        try source.write(to: script, atomically: true, encoding: .utf8)
        return .local(python: "/usr/bin/python3", script: script.path, homes: [])
    }

    private static let session = UUID(uuidString: "6f1c2a44-0b7e-4d0e-9a51-3c2d8e7f9a10")!
    private static let transcript = "/home/v/.claude/projects/-home-v-demo/\(session.uuidString.lowercased()).jsonl"

    @Test("one account's sparse transcripts leave the host reachable and everyone else's rows current",
          .enabled(if: pythonAvailable))
    func oneHomesGapsLeaveTheHostReachable() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // Undated, so neither line is ever too old to say anything, and the
        // second one's question moves the row.
        let before = #"{"type":"user","message":{"role":"user","content":"Run the tests."},"cwd":"/home/v/demo"}"# + "\n"
        let more = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"All pass. Shall I commit?"}]},"cwd":"/home/v/demo"}"# + "\n"
        let connection = RemoteHostConnection(
            host: RemoteHost(alias: "devbox", watchAs: .everyUser),
            channel: SSHChannel(launch: try helper(in: base, transcript: before, more: more)),
            mirror: RemoteMirror(root: base.appendingPathComponent("mirror")))
        let store = SessionStore(defaults: UserDefaults(suiteName: "test-\(UUID())")!)
        let task = Task {
            await RemoteHostMonitor(connection: connection, pollInterval: .milliseconds(50)).start(into: store)
        }
        // Four polls that each reached the store, or time to have made them.
        let deadline = ContinuousClock.now + .seconds(20)
        while connection.syncedThrough(.claudeCode) < 4, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        await task.value

        #expect(connection.syncedThrough(.claudeCode) >= 4)
        #expect(store.remoteReachability["devbox"] == .reachable)
        let starts = try String(contentsOf: base.appendingPathComponent("starts"), encoding: .utf8)
        #expect(starts.split(separator: "\n").count == 1, "the helper was started again")
        // What v's session wrote after the first snapshot is here, and its
        // row says so.
        let local = try #require(connection.mirror.local(Self.transcript))
        #expect(try String(contentsOf: local, encoding: .utf8) == before + more)
        let row = try #require(store.sessions.first { $0.remoteOwner == "v" })
        #expect(row.id == RemoteIdentity.sessionID(
            hostID: connection.host.id, home: "/home/v", localID: Self.session))
        guard case .waitingInput = row.status else {
            Issue.record("the row should be asking, reads \(row.status)")
            return
        }
        // And a's cost it what is over its own share.
        let share = RemoteMirror.Budget.standard.homeBytes / RemoteMirror.zeroFillReach
        #expect(connection.mirror.behind.count == 300 - share)
    }
}
