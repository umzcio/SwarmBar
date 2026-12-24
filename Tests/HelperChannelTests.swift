import Foundation
import Synchronization
import Testing
@testable import SwarmBar

private let pythonAvailable = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

/// A fresh, empty home per test, so the helper reads nothing real.
private func freshHome() throws -> String {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("swarmbar-helper-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.path
}

/// The bundled helper, run locally. The test host is the app, so
/// `Bundle.main` is the app bundle the real install step reads from.
private func localHelper() throws -> HelperLaunch {
    let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
    return .local(python: "/usr/bin/python3", script: script.path, homes: [try freshHome()])
}

/// A stand-in helper whose timing the test controls. It answers every
/// request after sleeping for the request's `delay`, and pushes one event
/// first when asked to `emit`. It never answers `hang`, exits on `die`, and
/// answers `snapshot` with `ok: false`. `flood` answers and then writes
/// forever with no newline; `bigline` answers with one line padded to `size`.
/// `lines` writes `text` as a line `count` times before it answers, and
/// `strays` answers to `count` requests nobody made. `defer` is answered
/// only by the next `flush`. `junkflood` writes one line that is nothing,
/// then floods without ever answering. `hooks` pushes `count` events from
/// `home`, held or not, and `homes` one from each of `count` homes;
/// `hooksanddie` exits after them. `replies` says what `hook_reply` brought.
/// `dense` answers with `count` numbers. `oddhooks` pushes `count` events
/// each for bodies that python writes as JSON and Swift does not read.
private func scriptedHelper() throws -> HelperLaunch {
    let source = """
    import json, sys, time
    deferred, replies = [], []
    def hook(home, n, held):
        return json.dumps({"event": "hook", "home": home, "rid": "%s-%d" % (home, n), "held": held}) + "\\n"
    for line in sys.stdin:
        request = json.loads(line)
        command = request.get("cmd")
        if command == "defer":
            deferred.append(request["id"])
            continue
        if command == "flush":
            for late in deferred:
                print(json.dumps({"ok": True, "id": late}), flush=True)
        if command == "lines":
            sys.stdout.write((request["text"] + "\\n") * request["count"])
        if command == "strays":
            for n in range(request["count"]):
                print(json.dumps({"ok": True, "id": 900000 + n}))
        if command in ("hooks", "hooksanddie"):
            sys.stdout.write("".join(hook(request["home"], n, request["held"]) for n in range(request["count"])))
        if command == "hooksanddie":
            sys.stdout.flush()
            sys.exit(0)
        if command == "oddhooks":
            for body in ("NaN", "-Infinity", "[" * 600 + "]" * 600, '"' + chr(92) + 'ud83d"'):
                line = hook("/home/a", 0, True).replace('"held"', '"body": {"x": %s}, "held"' % body)
                sys.stdout.write(line * request["count"])
        if command == "homes":
            sys.stdout.write("".join(hook("/home/%d" % n, 0, False) for n in range(request["count"])))
        if command == "hook_reply":
            replies.append({"rid": request["rid"], "body": request["body"]})
        if command == "replies":
            print(json.dumps({"ok": True, "id": request["id"], "replies": replies}), flush=True)
            continue
        if command == "junkflood":
            sys.stdout.write("junk\\n")
            while True:
                sys.stdout.write("x" * 65536)
                sys.stdout.flush()
        if command == "hang":
            continue
        if command == "die":
            sys.stderr.write("an earlier complaint\\nsynthetic last words\\n")
            sys.stderr.flush()
            sys.exit(3)
        if command == "snapshot":
            print(json.dumps({"ok": False, "error": "synthetic", "id": request["id"]}), flush=True)
            continue
        if command == "emit":
            print(json.dumps({"event": "hook", "detail": "synthetic"}), flush=True)
        if command == "eventflood":
            for _ in range(request["count"]):
                print(json.dumps({"event": "hook", "detail": "synthetic"}), flush=True)
        if command == "bigevent":
            print(json.dumps({"event": "hook", "pad": "x" * request["size"]}), flush=True)
        if command == "flood":
            print(json.dumps({"ok": True, "id": request["id"]}), flush=True)
            while True:
                sys.stdout.write("x" * 65536)
                sys.stdout.flush()
        if command == "dense":
            sys.stdout.write('{"ok": true, "id": %d, "x": [%s0]}\\n' % (request["id"], "1," * request["count"]))
            sys.stdout.flush()
            continue
        if command == "bigline":
            print(json.dumps({"ok": True, "id": request["id"], "pad": "x" * request["size"]}), flush=True)
            continue
        time.sleep(request.get("delay", 0))
        print(json.dumps({"ok": True, "id": request["id"], "cmd": request.get("cmd")}), flush=True)
    """
    let path = try freshHome() + "/scripted-helper.py"
    try source.write(toFile: path, atomically: true, encoding: .utf8)
    return .local(python: "/usr/bin/python3", script: path, homes: [])
}

/// What a channel logged, kept from the system log.
private final class LogRecorder: Sendable {
    private let recorded = Mutex<[String]>([])
    var lines: [String] { recorded.withLock { $0 } }
    func log(_ line: String) { recorded.withLock { $0.append(line) } }
}

/// Holds a channel's reader on the first unrouted line it logs, as working
/// through a long backlog would. That blocks a thread the whole test process
/// has only a few of, so one reader is held at a time, never for long, and
/// the tests that do it run one after another (HeldReaderTests).
final class ReaderGate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let logged = Mutex(0)
    /// Unrouted lines the reader has got to.
    var lines: Int { logged.withLock { $0 } }

    func log(_ line: String) {
        guard line.contains("unrouted") else { return }
        if logged.withLock({ $0 += 1; return $0 }) == 1 {
            _ = semaphore.wait(timeout: .now() + 30)
        }
    }

    func open() { semaphore.signal() }
}

/// Polls for a condition instead of sleeping a fixed time.
private func settle(timeout: Duration = .seconds(10), until condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while await !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private struct PingReply: Decodable {
    let ok: Bool
    let id: Int
    let `protocol`: Int
    let sha256: String
}

@Suite("Helper channel")
struct HelperChannelTests {
    @Test("watching every user runs the root helper through sudo")
    func everyUserLaunchUsesSudo() {
        let launch = HelperLaunch.ssh(alias: "devbox", watchAs: .everyUser)
        #expect(launch.executable == "/usr/bin/ssh")
        #expect(Array(launch.arguments.suffix(3)) == ["sudo", "-n", "/usr/local/lib/swarmbar-helper"])
        #expect(launch.arguments == HelperLaunch.sshOptions
            + ["--", "devbox", "sudo", "-n", "/usr/local/lib/swarmbar-helper"])
        #expect(launch.arguments.contains("BatchMode=yes"))
        #expect(launch.environment == nil)
    }

    @Test("watching the login user runs the helper from its home with no sudo")
    func loginUserLaunchHasNoSudo() {
        let launch = HelperLaunch.ssh(alias: "devbox", watchAs: .loginUser)
        #expect(launch.arguments.last == #"exec python3 -I "$HOME/.swarmbar/swarmbar-helper""#)
        #expect(!launch.arguments.contains { $0.contains("sudo") })
        #expect(launch.arguments == HelperLaunch.sshOptions
            + ["--", "devbox", #"exec python3 -I "$HOME/.swarmbar/swarmbar-helper""#])
    }

    @Test("the install argv ends option parsing before the alias")
    func installArgvHasDoubleDash() {
        let argv = HelperLaunch.installArguments(alias: "devbox", watchAs: .everyUser)
        #expect(argv == HelperLaunch.sshOptions
            + ["--", "devbox", HelperLaunch.installCommand(for: .everyUser)])
    }

    @Test("the login user install stays inside its home")
    func loginInstallStaysInHome() {
        let command = HelperLaunch.installCommand(for: .loginUser)
        #expect(command.contains("$HOME/.swarmbar"))
        #expect(!command.contains("sudo"))
        // BSD install refuses /dev/stdin, so a Darwin host would fail.
        #expect(!command.contains("/dev/stdin"))
    }

    @Test("the login user install command really installs the helper from stdin")
    func loginInstallRunsLocally() throws {
        let home = try freshHome()
        let bytes = Data("#!/usr/bin/env python3\nprint('synthetic helper')\n".utf8)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", HelperLaunch.installCommand(for: .loginUser)]
        task.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        let stdin = Pipe()
        task.standardInput = stdin
        try task.run()
        try stdin.fileHandleForWriting.write(contentsOf: bytes)
        try stdin.fileHandleForWriting.close()
        task.waitUntilExit()
        #expect(task.terminationStatus == 0)

        let installed = home + "/.swarmbar/swarmbar-helper"
        #expect(FileManager.default.contents(atPath: installed) == bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: installed)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(!FileManager.default.fileExists(atPath: installed + ".tmp"))
    }

    @Test("the every user install pushes over the same channel, never scp")
    func everyUserInstallUsesStdin() {
        let command = HelperLaunch.installCommand(for: .everyUser)
        #expect(command == "sudo -n sh -c '\(HelperLaunch.rootInstallScript(directory: "/usr/local/lib", owner: 0))'")
        #expect(command.hasPrefix("sudo -n "))
        #expect(command.contains("/usr/local/lib/swarmbar-helper"))
        #expect(!command.contains("/dev/stdin"))
        #expect(!command.contains("scp"))
        // One single-quoted argument: nothing inside may close it.
        #expect(!HelperLaunch.rootInstallScript(directory: "/usr/local/lib", owner: 0).contains("'"))
    }

    /// Runs the root install script against a scratch directory, owned by
    /// this test's user standing in for root.
    private func runRootInstall(directory: String, bytes: Data) throws -> (status: Int32, stderr: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", HelperLaunch.rootInstallScript(directory: directory, owner: Int(getuid()))]
        task.environment = ["PATH": "/usr/bin:/bin"]
        let stdin = Pipe(), stderr = Pipe()
        task.standardInput = stdin
        task.standardError = stderr
        try task.run()
        try stdin.fileHandleForWriting.write(contentsOf: bytes)
        try stdin.fileHandleForWriting.close()
        task.waitUntilExit()
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (task.terminationStatus, message)
    }

    @Test("the root install makes a missing directory and refuses one others can write")
    func rootInstallChecksItsDirectory() throws {
        let base = try freshHome()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let bytes = Data("#!/usr/bin/env python3\nprint('synthetic helper')\n".utf8)

        // A fresh macOS may have no /usr/local/lib at all.
        let missing = base + "/usr/local/lib"
        let made = try runRootInstall(directory: missing, bytes: bytes)
        #expect(made.status == 0, "\(made.stderr)")
        #expect(FileManager.default.contents(atPath: missing + "/swarmbar-helper") == bytes)
        let mode = try FileManager.default.attributesOfItem(atPath: missing)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o755)
        let parentMode = try FileManager.default.attributesOfItem(atPath: base + "/usr/local")[.posixPermissions] as? NSNumber
        #expect(parentMode?.intValue == 0o755)
        let helperMode = try FileManager.default.attributesOfItem(atPath: missing + "/swarmbar-helper")[.posixPermissions] as? NSNumber
        #expect(helperMode?.intValue == 0o700)

        for loose in [0o775, 0o757, 0o777] {
            let dir = base + "/loose-\(String(loose, radix: 8))"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: loose], ofItemAtPath: dir)
            let refused = try runRootInstall(directory: dir, bytes: bytes)
            #expect(refused.status != 0)
            #expect(refused.stderr.contains("writable by another user"), "\(refused.stderr)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir).isEmpty)
        }

        // Owned by anyone but the owner it must have, it is refused too.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", HelperLaunch.rootInstallScript(directory: missing, owner: Int(getuid()) + 4242)]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        #expect(task.terminationStatus != 0)
    }

    @Test("the helper runs isolated, so a writable directory beside it is never on its path")
    func helperRunsIsolated() throws {
        let script = try #require(Bundle.main.url(forResource: "swarmbar-helper", withExtension: "py"))
        let source = try String(contentsOf: script, encoding: .utf8)
        // By absolute path, never through env: under the narrow sudo rule
        // the caller's PATH can reach root, and would choose the python.
        // The sh prologue picks it, so that on macOS root never runs the
        // python /usr/bin/python3 would launch for the selected Xcode.
        #expect(source.hasPrefix("#!/bin/sh\n\"\"\":\"\n"))
        #expect(source.contains("\nexec /usr/bin/python3 -I \"$0\" \"$@\"\n\":\"\"\"\n"))
        #expect(source.contains(#"p="$f/Versions/Current/bin/python3""#))
        #expect(source.contains(#"set -- "$p" -I "$0" "$@""#))
        // And starts it from an empty environment, so nothing the caller
        // exported reaches what it loads.
        #expect(source.contains(#"exec /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@""#))
        #expect(HelperLaunch.ssh(alias: "devbox", watchAs: .loginUser).arguments.last
            == #"exec python3 -I "$HOME/.swarmbar/swarmbar-helper""#)
    }

    @Test("a local launch runs the script with the homes override")
    func localLaunchSetsHomes() {
        let launch = HelperLaunch.local(python: "/usr/bin/python3", script: "/tmp/h.py", homes: ["/home/u", "/home/v"])
        #expect(launch.executable == "/usr/bin/python3")
        #expect(launch.arguments == ["/tmp/h.py"])
        #expect(launch.environment == ["SWARMBAR_HELPER_HOMES": "/home/u:/home/v"])
    }

    @Test("arguments round-trip through JSON")
    func jsonValueRoundTrips() throws {
        let value = JSONValue.object([
            "s": .string("x"), "i": .int(3), "d": .double(1.5), "b": .bool(true),
            "a": .array([.int(1), .null]),
        ])
        let data = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(JSONValue.self, from: data) == value)
    }

    @Test("a ping round-trips through the real helper", .enabled(if: pythonAvailable))
    func pingRoundTrips() async throws {
        let channel = SSHChannel(launch: try localHelper())
        let data = try await channel.request("ping")
        let reply = try JSONDecoder().decode(PingReply.self, from: data)
        #expect(reply.ok)
        #expect(reply.protocol == 3)
        #expect(reply.sha256.count == 64)
        #expect(await channel.reachability == .reachable)
        await channel.shutdown()
    }

    /// The row says a decision was delivered on this answer, so a request
    /// that is over, or never was, must not get a good one.
    @Test("a decision no held request takes is not reported as delivered", .enabled(if: pythonAvailable))
    func aDecisionNobodyTakesFails() async throws {
        let channel = SSHChannel(launch: try localHelper())
        _ = try await channel.request("ping")
        await #expect {
            try await channel.sendHookReply(rid: "0123456789abcdef", body: .object([:]), to: 1)
        } throws: { error in
            guard case SSHChannelError.badResponse(let said) = error else { return false }
            return said.contains("no request here is waiting for that answer")
        }
        // The helper is well, so nothing is held against the host.
        _ = try await channel.request("ping")
        #expect(await channel.generation == 1)
        #expect(await channel.currentBackoff == 1)
        await channel.shutdown()
    }

    @Test("concurrent requests each resolve to their own caller", .enabled(if: pythonAvailable))
    func concurrentRequestsResolveToTheirOwnIDs() async throws {
        struct EchoReply: Decodable { let id: Int; let value: String }
        let channel = SSHChannel(launch: try localHelper())
        let pairs = try await withThrowingTaskGroup(of: (String, String).self) { group in
            for index in 0..<8 {
                let sent = "caller-\(index)"
                group.addTask {
                    let data = try await channel.request("echo", ["value": .string(sent)])
                    return (sent, try JSONDecoder().decode(EchoReply.self, from: data).value)
                }
            }
            var pairs: [(String, String)] = []
            for try await pair in group { pairs.append(pair) }
            return pairs
        }
        #expect(pairs.count == 8)
        // An answer routed to the wrong caller would still decode; only the
        // echoed value shows whose answer it was.
        for (sent, received) in pairs {
            #expect(sent == received)
        }
        // All answered by one process: concurrency must not spawn a second.
        #expect(await channel.generation == 1)
        await channel.shutdown()
    }

    @Test("shutting down fails a request that is still waiting", .enabled(if: pythonAvailable))
    func killedHelperFailsPendingRequests() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        let pending = Task {
            try await channel.request("slow", ["delay": .double(30)])
        }
        // Long enough for the request to be written and parked.
        try await Task.sleep(for: .milliseconds(500))
        await channel.shutdown()
        await #expect {
            _ = try await pending.value
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
    }

    @Test("a new helper process advances the generation", .enabled(if: pythonAvailable))
    func generationAdvancesOnRestart() async throws {
        let channel = SSHChannel(launch: try localHelper())
        _ = try await channel.request("ping")
        #expect(await channel.generation == 1)
        await channel.shutdown()
        _ = try await channel.request("ping")
        #expect(await channel.generation == 2)
        await channel.shutdown()
    }

    @Test("a request past its timeout throws and the next one gets a fresh helper", .enabled(if: pythonAvailable))
    func timeoutKillsTheHelper() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        await #expect(throws: SSHChannelError.timedOut) {
            _ = try await channel.request("slow", ["delay": .double(5)], timeout: .milliseconds(300))
        }
        guard case .unreachable = await channel.reachability else {
            Issue.record("a timed out helper must leave the host unreachable")
            return
        }
        _ = try await channel.request("quick")
        #expect(await channel.generation == 2)
        #expect(await channel.reachability == .reachable)
        await channel.shutdown()
    }

    @Test("a timeout racing a late response resumes the request exactly once", .enabled(if: pythonAvailable))
    func timeoutRacingResponseDoesNotDoubleResume() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        // The response is due at the same moment the timeout fires, so
        // across these rounds both orders happen. A double resume of the
        // continuation traps, which would crash the test host rather than
        // fail an expectation; reaching the end is the assertion.
        for round in 0..<12 {
            let delay = 0.15
            let timeout = Duration.milliseconds(130 + (round % 5) * 10)
            do {
                _ = try await channel.request("race", ["delay": .double(delay)], timeout: timeout)
            } catch let error as SSHChannelError {
                #expect(error == .timedOut)
            }
        }
        _ = try await channel.request("after")
        await channel.shutdown()
    }

    @Test("a pushed event reaches the events stream", .enabled(if: pythonAvailable))
    func pushedEventIsYielded() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        _ = try await channel.request("emit")
        var events = channel.events.makeAsyncIterator()
        let event = try #require(await events.next())
        #expect(event.name == "hook")
        let object = try JSONSerialization.jsonObject(with: event.payload) as? [String: Any]
        #expect(object?["detail"] as? String == "synthetic")
        await channel.shutdown()
    }

    /// A held request dies with the process that held it, so a reader must
    /// hear about the exit itself rather than wait out a hold window.
    @Test("a torn-down helper says so on the events stream", .enabled(if: pythonAvailable))
    func teardownIsYielded() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        _ = try await channel.request("emit")
        var events = channel.events.makeAsyncIterator()
        let hook = try #require(await events.next())
        #expect(hook.name == "hook")
        #expect(hook.generation == 1)
        await channel.shutdown()
        let exited = try #require(await events.next())
        #expect(exited.name == HelperEvent.helperExited)
        #expect(exited.generation == 1)
    }

    @Test("a helper that keeps answering ok false backs off further each time", .enabled(if: pythonAvailable))
    func refusedSnapshotsGrowTheBackoff() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        var backoffs: [Int] = []
        for _ in 0..<3 {
            await #expect {
                _ = try await channel.snapshot()
            } throws: { error in
                guard case SSHChannelError.badResponse = error else { return false }
                return true
            }
            backoffs.append(await channel.currentBackoff)
        }
        // A reply that merely carries an id must not count as health, or
        // the backoff never grows and the reinstall at the cap never fires.
        #expect(backoffs == [2, 4, 8])
        await channel.shutdown()
    }

    /// What answers a ping may still fail everything that matters, so an
    /// answer says the host can be reached and no more than that.
    @Test("good answers between failures leave the backoff growing, until a whole poll is done",
          .enabled(if: pythonAvailable))
    func goodAnswersDoNotClearTheBackoff() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), log: { _ in })
        var backoffs: [Int] = []
        for _ in 0..<7 {
            _ = try await channel.request("quick")
            #expect(await channel.reachability == .reachable)
            await #expect(throws: SSHChannelError.self) { _ = try await channel.snapshot() }
            backoffs.append(await channel.currentBackoff)
        }
        #expect(backoffs == [2, 4, 8, 16, 32, 60, 60])
        _ = try await channel.request("quick")
        #expect(await channel.currentBackoff == 60)
        await channel.notePollCompleted()
        #expect(await channel.currentBackoff == 1)
        await channel.shutdown()
    }

    @Test("a helper that streams without a newline is torn down with no request waiting",
          .enabled(if: pythonAvailable))
    func endlessLineIsCutOff() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), stdoutLimit: 1024 * 1024)
        _ = try await channel.request("flood")
        // Nothing is pending now, so no request timer can end this: only
        // the stdout ceiling can.
        let deadline = ContinuousClock.now + .seconds(10)
        while await channel.reachability == .reachable && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .unreachable = await channel.reachability else {
            Issue.record("a helper past the stdout ceiling must leave the host unreachable")
            return
        }
        #expect(await channel.currentBackoff == 2)
        await channel.shutdown()
    }

    /// Lines that answer nothing and announce nothing were read, and logged,
    /// without end, so a host sending only those was never cut off.
    @Test("a helper sending blank and one-byte lines is cut off after a few, and so is its log",
          .enabled(if: pythonAvailable), arguments: ["", "x"])
    func unroutableLinesAreCutOff(text: String) async throws {
        let log = LogRecorder()
        let channel = SSHChannel(launch: try scriptedHelper(), log: log.log)
        await #expect {
            _ = try await channel.request(
                "lines", ["text": .string(text), "count": .int(200_000)], timeout: .seconds(20))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        guard case .unreachable = await channel.reachability else {
            Issue.record("a helper sending nothing readable must leave the host unreachable")
            return
        }
        #expect(await channel.currentBackoff == 2)
        #expect(log.lines.count <= SSHChannel.loggedStrayLines + 2, "\(log.lines.count) lines logged")
        await channel.shutdown()
    }

    /// A shell that greets every login prints its greeting before the
    /// helper starts, and that host has always worked.
    @Test("a login banner ahead of the helper's first line is let by", .enabled(if: pythonAvailable))
    func aLoginBannerIsLetBy() async throws {
        let log = LogRecorder()
        let channel = SSHChannel(launch: try scriptedHelper(), log: log.log)
        _ = try await channel.request(
            "lines", ["text": .string("Welcome to example-host"), "count": .int(SSHChannel.maxStrayLines)])
        _ = try await channel.request("quick")
        #expect(await channel.generation == 1)
        #expect(await channel.reachability == .reachable)
        #expect(log.lines.count <= SSHChannel.loggedStrayLines + 1, "\(log.lines.count) lines logged")
        await channel.shutdown()
    }

    /// An answer goes to one request, once. A stream of answers to nothing
    /// routes nowhere just as a stream of blank lines does.
    @Test("a helper answering requests nobody made is cut off", .enabled(if: pythonAvailable))
    func strayAnswersAreCutOff() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), log: { _ in })
        await #expect {
            _ = try await channel.request("strays", ["count": .int(5_000)], timeout: .seconds(20))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        #expect(await channel.currentBackoff == 2)
        await channel.shutdown()
    }

    @Test("late answers to requests that were cancelled are expected, however many",
          .enabled(if: pythonAvailable))
    func lateAnswersAreNotStrays() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), log: { _ in })
        _ = try await channel.request("quick")
        let given = SSHChannel.maxStrayLines + 20
        let asked = (0..<given).map { _ in Task { try await channel.request("defer") } }
        // Written before they are cancelled, or the helper never hears them.
        await settle { await channel.waitingRequests == given }
        for task in asked { task.cancel() }
        for task in asked {
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        }
        _ = try await channel.request("flush")
        #expect(await channel.generation == 1)
        #expect(await channel.reachability == .reachable)
        await channel.shutdown()
    }

    @Test("a reply line over the ceiling fails its request rather than being decoded",
          .enabled(if: pythonAvailable))
    func oversizedReplyFailsTheRequest() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), stdoutLimit: 64 * 1024)
        _ = try await channel.request("bigline", ["size": .int(1024)])
        await #expect {
            _ = try await channel.request("bigline", ["size": .int(256 * 1024)], timeout: .seconds(10))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        guard case .unreachable = await channel.reachability else {
            Issue.record("a helper past the stdout ceiling must leave the host unreachable")
            return
        }
        await channel.shutdown()
    }

    /// Ten megabytes, a small part of what a line may be, and over two
    /// hundred to decode. The host pays for neither.
    @Test("a reply holding more values than a helper sends is refused before it is decoded",
          .enabled(if: pythonAvailable))
    func aDenseReplyIsCutOff() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), log: { _ in })
        _ = try await channel.request("dense", ["count": .int(100_000)])
        await #expect {
            _ = try await channel.request("dense", ["count": .int(5_000_000)], timeout: .seconds(20))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        #expect(await channel.currentBackoff == 2)
        await channel.shutdown()
    }

    /// Nothing reads `events` here, as when the relay is busy: past the
    /// queue's ceiling the helper goes, rather than the Mac holding every
    /// event it cares to push.
    @Test("a helper pushing more events than the queue holds is torn down",
          .enabled(if: pythonAvailable))
    func eventFloodIsCutOff() async throws {
        let limits = EventLimits(lineBytes: 64 * 1024, queuedEvents: 8, queuedBytes: 1024 * 1024)
        let channel = SSHChannel(launch: try scriptedHelper(), eventLimits: limits)
        await #expect {
            _ = try await channel.request("eventflood", ["count": .int(500)], timeout: .seconds(10))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        guard case .unreachable = await channel.reachability else {
            Issue.record("a helper past the event ceiling must leave the host unreachable")
            return
        }
        #expect(channel.eventBudget.held.events <= limits.queuedEvents)
        #expect(await channel.currentBackoff == 2)
        await channel.shutdown()
    }

    @Test("an event line over its ceiling tears the helper down before anything parses it",
          .enabled(if: pythonAvailable))
    func oversizedEventIsCutOff() async throws {
        let limits = EventLimits(lineBytes: 64 * 1024, queuedEvents: 8, queuedBytes: 1024 * 1024)
        let channel = SSHChannel(launch: try scriptedHelper(), eventLimits: limits)
        await #expect {
            _ = try await channel.request("bigevent", ["size": .int(128 * 1024)], timeout: .seconds(10))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        #expect(channel.eventBudget.held == (0, 0))
        await channel.shutdown()
    }

    private struct Replies: Decodable {
        struct Entry: Decodable, Equatable {
            let rid: String
            let body: JSONValue
        }
        let replies: [Entry]
    }

    private func replies(_ channel: SSHChannel) async throws -> [Replies.Entry] {
        try JSONDecoder().decode(Replies.self, from: try await channel.request("replies")).replies
    }

    private func home(of event: HelperEvent?) -> String? {
        event.flatMap { (try? JSONSerialization.jsonObject(with: $0.payload)) as? [String: Any] }?["home"] as? String
    }

    private let oneHomeInEight = EventLimits(
        lineBytes: 64 * 1024, queuedEvents: 400, queuedBytes: 4 * 1024 * 1024,
        homeEvents: 50, homeBytes: 512 * 1024)

    /// One account on a host watched for all of them could end the helper
    /// for everyone by sending events faster than they were handled. Here
    /// none is handled until the flood is over, as slow as a relay can be,
    /// and the helper is one that limits nothing itself.
    @Test("a flood from one home costs that home alone, and another's request is still answered",
          .enabled(if: pythonAvailable), .timeLimit(.minutes(1)))
    func oneHomesFloodCostsItAlone() async throws {
        let log = LogRecorder()
        let channel = SSHChannel(launch: try scriptedHelper(), eventLimits: oneHomeInEight, log: log.log)
        let a = "/home/a", b = "/home/b"
        func push(_ home: String, _ count: Int, held: Bool) async throws {
            _ = try await channel.request(
                "hooks", ["home": .string(home), "count": .int(count), "held": .bool(held)])
        }
        try await push(a, 5_000, held: false)
        try await push(a, 100, held: true)
        try await push(b, 1, held: true)
        #expect(await channel.generation == 1)
        #expect(await channel.reachability == .reachable)
        #expect(await channel.currentBackoff == 1)
        #expect(channel.eventBudget.held.events == 51)

        // Every held request among what was dropped is let go, so that no
        // agent waits out the hold for an answer nobody was asked for.
        await settle { (try? await replies(channel).count) == 100 }
        let letGo = try await replies(channel)
        #expect(Set(letGo.map(\.rid)) == Set((0..<100).map { "\(a)-\($0)" }))
        #expect(letGo.allSatisfy { $0.body == .object([:]) })
        #expect(log.lines.count == 1, "\(log.lines)")

        // The other home's is the relay's second event, not its fifty-first.
        var events = channel.events.makeAsyncIterator()
        #expect(home(of: await events.next()) == a)
        #expect(home(of: await events.next()) == b)
        let answer = JSONValue.object(["decision": .string("allow")])
        try await channel.sendHookReply(rid: "\(b)-0", body: answer, to: 1)
        #expect(try await replies(channel).last == .init(rid: "\(b)-0", body: answer))
        #expect(await channel.generation == 1)
        await channel.shutdown()
    }

    /// Any user on the host can put these in a hook, and an older helper
    /// passes them on. The line is lost, but it is that user's line, and a
    /// host is not broken for what one of its users wrote.
    @Test("events Swift cannot read are left out, a thousand at a time, and cost nobody the helper",
          .enabled(if: pythonAvailable))
    func unreadableEventsAreNotStrayLines() async throws {
        let log = LogRecorder()
        let channel = SSHChannel(launch: try scriptedHelper(), log: log.log)
        _ = try await channel.request("oddhooks", ["count": .int(SSHChannel.maxStrayLines * 3)])
        _ = try await channel.request("quick")
        #expect(await channel.generation == 1)
        #expect(await channel.reachability == .reachable)
        #expect(log.lines.count <= 1, "\(log.lines)")
        await channel.shutdown()
    }

    /// None of these was ever counted, so a host sending only them kept the
    /// Mac reading for as long as it liked. More than any helper could pass
    /// on is the host's own doing.
    @Test("a helper sending events that come to nothing is cut off in the end",
          .enabled(if: pythonAvailable), .timeLimit(.minutes(1)), arguments: [
              #"{"event": "hook", "x": NaN}"#,
              #"{"event": "hook_resolved", "rid": "never-asked", "home": "/home/a"}"#,
              #"{"event": "hook", "home": "/home/a", "held": true}"#,
          ])
    func emptyEventsAreCutOff(text: String) async throws {
        let log = LogRecorder()
        let channel = SSHChannel(launch: try scriptedHelper(), log: log.log)
        await #expect {
            _ = try await channel.request(
                "lines", ["text": .string(text), "count": .int(400_000)], timeout: .seconds(30))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        #expect(await channel.currentBackoff == 2)
        #expect(log.lines.count <= 2, "\(log.lines)")
        await channel.shutdown()
    }

    @Test("an allowance runs out by the amount taken, and comes back with time and no further than full")
    func anAllowanceFillsUpAgain() {
        let start = SuspendingClock.now
        var allowance = Allowance(most: 10, perSecond: 2)
        func take(_ amount: Double, after seconds: Double) -> Bool {
            allowance.take(amount, at: start.advanced(by: .seconds(seconds)))
        }
        #expect(take(6, after: 0))
        #expect(take(4, after: 0))
        #expect(!take(1, after: 0))
        #expect(!take(1, after: 0.4))
        #expect(take(1, after: 0.6))
        // A long quiet time earns no more than it began with.
        #expect(take(10, after: 3600))
        #expect(!take(1, after: 3600))
        // A clock that steps back takes nothing away.
        #expect(!take(1, after: 3599))
        #expect(take(1, after: 3600))
    }

    /// No home is past its share, so nobody can be asked to go without.
    @Test("events from more homes than the queue holds tear the helper down",
          .enabled(if: pythonAvailable), .timeLimit(.minutes(1)))
    func tooManyHomesAreCutOff() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), eventLimits: oneHomeInEight, log: { _ in })
        await #expect {
            _ = try await channel.request("homes", ["count": .int(1_000)], timeout: .seconds(20))
        } throws: { error in
            guard case SSHChannelError.closed = error else { return false }
            return true
        }
        #expect(await channel.currentBackoff == 2)
        // What it had queued went with it, and the relay hears that first.
        #expect(channel.eventBudget.held == (0, 0))
        var events = channel.events.makeAsyncIterator()
        #expect(await events.next()?.name == HelperEvent.helperExited)
        await channel.shutdown()
    }

    /// A request needs a helper and starts one when there is none, which
    /// would never have heard of what is being let go.
    @Test("letting a request go never starts another helper", .enabled(if: pythonAvailable))
    func lettingGoStartsNothing() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), eventLimits: oneHomeInEight, log: { _ in })
        await #expect(throws: SSHChannelError.self) {
            _ = try await channel.request(
                "hooksanddie", ["home": .string("/home/a"), "count": .int(200), "held": .bool(true)],
                timeout: .seconds(20))
        }
        await settle { channel.stdoutAllowance.readers == 0 }
        for _ in 0..<50 { await Task.yield() }
        #expect(await channel.waitingRequests == 0)
        #expect(await channel.generation == 1)
        await channel.shutdown()
    }

    /// Another process has never heard of the request. Asking it anyway
    /// started one where none ran, so a host that asked and went got a new
    /// one each time however often it had failed.
    @Test("an answer goes to the helper process that asked, and starts no other", .enabled(if: pythonAvailable))
    func anAnswerGoesOnlyWhereItWasAsked() async throws {
        let channel = SSHChannel(launch: try scriptedHelper(), log: { _ in })
        _ = try await channel.request(
            "hooks", ["home": .string("/home/a"), "count": .int(1), "held": .bool(true)])
        var events = channel.events.makeAsyncIterator()
        let asked = try #require(await events.next())
        func answer() async throws {
            try await channel.sendHookReply(rid: "/home/a-0", body: .object(["x": .int(1)]), to: asked.generation)
        }
        await #expect(throws: SSHChannelError.self) { _ = try await channel.request("die") }
        #expect(await channel.currentBackoff == 2)

        // Nobody is there to take it, and that is one failure, not two.
        await #expect(throws: SSHChannelError.notRunning) { try await answer() }
        #expect(await channel.generation == 1)
        #expect(await channel.currentBackoff == 2)

        // Somebody else is.
        #expect(try await replies(channel).isEmpty)
        #expect(await channel.generation == 2)
        await #expect(throws: SSHChannelError.notRunning) { try await answer() }
        #expect(try await replies(channel).isEmpty)
        #expect(await channel.generation == 2)
        #expect(await channel.currentBackoff == 2)
        await channel.shutdown()
    }

    /// The count follows each event's own life, so an event the reader has
    /// handled and dropped frees its place without anyone releasing it.
    @Test("the event budget counts each queued event until its last copy is gone")
    func eventBudgetFollowsTheEvent() {
        let budget = EventBudget(limits: EventLimits(lineBytes: 10, queuedEvents: 2, queuedBytes: 15))
        #expect(!budget.admit(11))
        #expect(budget.admit(10))
        var first: HelperEvent? = HelperEvent(
            name: "hook", payload: Data(count: 10), ticket: EventTicket(budget: budget, bytes: 10))
        #expect(budget.held == (1, 10))
        #expect(!budget.admit(6))
        #expect(budget.admit(5))
        let second = HelperEvent(
            name: "hook", payload: Data(count: 5), ticket: EventTicket(budget: budget, bytes: 5))
        withExtendedLifetime(second) {
            #expect(!budget.admit(1))
            first = nil
            #expect(first == nil)
            #expect(budget.held == (1, 5))
            #expect(budget.admit(10))
        }
    }

    @Test("the stdout budget admits up to its limit, frees what lines release, and latches once over")
    func stdoutBudgetLatches() {
        let budget = StdoutBudget(StdoutAllowance(limit: 10))
        #expect(budget.admit(6))
        #expect(budget.admit(4))
        budget.release(5)
        #expect(budget.admit(5))
        #expect(!budget.exceeded)
        #expect(!budget.admit(1))
        #expect(budget.exceeded)
        budget.release(10)
        // Once over, the stream is already cut and stays cut.
        #expect(!budget.admit(1))
    }

    @Test("a helper that exits on its own fails every waiting request once", .enabled(if: pythonAvailable))
    func helperExitFailsPendingRequests() async throws {
        let channel = SSHChannel(launch: try scriptedHelper())
        _ = try await channel.request("warm")
        #expect(await channel.currentBackoff == 1)

        let parked = Task { try await channel.request("hang") }
        try await Task.sleep(for: .milliseconds(200))
        let dying = Task { try await channel.request("die") }

        for task in [parked, dying] {
            await #expect {
                _ = try await task.value
            } throws: { error in
                // The hint is stderr's LAST line, drained as it arrived.
                guard case SSHChannelError.closed(let message) = error else { return false }
                return message.hasSuffix(": synthetic last words")
            }
        }
        // One process went away, so one failure, however many requests
        // were waiting on it.
        #expect(await channel.currentBackoff == 2)
        guard case .unreachable = await channel.reachability else {
            Issue.record("an exited helper must leave the host unreachable")
            return
        }
        await channel.shutdown()
    }
}

/// What becomes of a reader that is in the middle of something when its
/// process is torn down, whatever tore it down.
@Suite("Held helper readers", .serialized, .timeLimit(.minutes(2)))
struct HeldReaderTests {
    /// The reader stands still on its first line here, as it did for minutes
    /// under a backlog of short ones. Every restart must fit in the one
    /// allowance, each process must be reported without waiting for it, and
    /// it must end as soon as it can look up.
    @Test("a flood across restarts stays within one allowance and leaves nothing behind",
          .enabled(if: pythonAvailable))
    func floodsAcrossRestartsShareOneAllowance() async throws {
        let gate = ReaderGate(), limit = 1024 * 1024
        defer { gate.open() }
        let channel = SSHChannel(launch: try scriptedHelper(), stdoutLimit: limit, log: gate.log)
        for round in 1...3 {
            await #expect {
                _ = try await channel.request("junkflood", timeout: .seconds(20))
            } throws: { error in
                guard case SSHChannelError.closed = error else { return false }
                return true
            }
            guard case .unreachable = await channel.reachability else {
                Issue.record("round \(round): a helper past the ceiling must leave the host unreachable")
                return
            }
            // The first process's, still held by its reader, and whatever
            // the later ones could add to it.
            #expect(channel.stdoutAllowance.held > 0)
            #expect(channel.stdoutAllowance.held <= limit)
        }
        #expect(channel.stdoutAllowance.readers >= 1)
        gate.open()
        await settle { channel.stdoutAllowance.readers == 0 }
        #expect(channel.stdoutAllowance.readers == 0)
        #expect(channel.stdoutAllowance.held == 0)
        // With the backlog gone, the host gets its whole allowance again.
        _ = try await channel.request("bigline", ["size": .int(limit / 2)])
        #expect(await channel.reachability == .reachable)
        await channel.shutdown()
        await settle { channel.stdoutAllowance.readers == 0 }
        #expect(channel.stdoutAllowance.held == 0)
    }

    /// The timer, not the ceiling, ends this one, with its reader in the
    /// middle of a backlog.
    @Test("a request timing out under a flood ends the reader with its process",
          .enabled(if: pythonAvailable))
    func timeoutUnderAFloodEndsTheReader() async throws {
        let gate = ReaderGate()
        defer { gate.open() }
        let channel = SSHChannel(launch: try scriptedHelper(), log: gate.log)
        await #expect(throws: SSHChannelError.timedOut) {
            _ = try await channel.request(
                "lines", ["text": .string("x"), "count": .int(50_000)], timeout: .seconds(1))
        }
        #expect(gate.lines == 1)
        #expect(channel.stdoutAllowance.readers == 1)
        gate.open()
        await settle { channel.stdoutAllowance.readers == 0 }
        #expect(channel.stdoutAllowance.readers == 0)
        #expect(channel.stdoutAllowance.held == 0)
        // It ended there, with 49,999 lines still to go.
        #expect(gate.lines == 1)
        await channel.shutdown()
    }
}
